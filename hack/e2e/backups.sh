#!/usr/bin/env bash
# Kind end-to-end of the Keycloak database object-store backups and point-in-time recovery (CNPG barman-cloud plugin).
# Stack: cert-manager, CloudNativePG (OCI chart, 0.29.1 = 1.30.1 and 0.30.0 = 1.31.0 in the CI matrix), plugin-barman-cloud (OCI Helm chart 0.9.0 = v0.16.0), an in-cluster RustFS (S3
# compatible), then THIS working tree's keycloak chart with db.cloudnativepg.backup.objectStore enabled.
#
#   install -> WAL archiving OK -> immediate base backup completed -> row A -> timestamp T -> row B -> WAL switch
#   archived -> recovery Cluster with targetTime T: A present, B ABSENT (the PITR proof)
#   controls: a recovery with no target has A and B; the original cluster still has A and B.
#   then THROUGH VALUES: recovery.* (target T) -> [A] on a second Cluster, main [A,B]; serve recovery / main repoints the Keycloak CR;
#   promotion of the restored Cluster; helm uninstall keeps both Clusters and their PVCs.
#   finally one arm where the object-store credentials come ONLY through an ExternalSecret (ESO, kubernetes provider),
#   then hack/e2e/backups-copy.sh: moving the destination on a live cluster and restoring from a copy in another bucket.
#   and the arm "archiving breaks" (hack/e2e/archiving-alert.sh): the archiving Alerts against the real Alert CRD and a real ClickHouse over
#   the logs of a healthy, a credential-broken and a restored archiving window.
# The Keycloak server itself is not started (only the operator's CRDs are applied): the proof is about the database.
#
#   hack/e2e/backups.sh   (repo root; needs kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out). The test credentials are generated, go straight into a Secret and are never printed.
# Exit status: the number of FAILed lines (non-zero on any setup error).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-backups-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.29.1}          # CloudNativePG 1.30.1 (the workflow matrix also runs 0.30.0 = 1.31.0)
PLUGIN_CHART_VERSION=${PLUGIN_CHART_VERSION:-0.9.0}       # plugin-barman-cloud Helm chart (appVersion v0.16.0)
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.4}
ESO_CHART_VERSION=${ESO_CHART_VERSION:-3.0.0}               # External Secrets Operator v3.0.0 (serves external-secrets.io/v1 only)
RUSTFS_IMAGE=${RUSTFS_IMAGE:-rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620}
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
NS=keycloak-system
DB=keycloak-db
STORE=$DB-objectstore

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get cluster,backup,scheduledbackup,objectstore,externalsecret,secretstore -A -o yaml 2>&1 | grep -v '^\s*\(data\|ACCESS\)' > "$OUT/cnpg-objects.yaml"
    if [ $rc != 0 ] || [ $FAILS != 0 ]; then
      kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -200 > "$OUT/events.txt"
      kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=200 > "$OUT/plugin.log" 2>&1
      kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=300 > "$OUT/cnpg-operator.log" 2>&1
      kc -n "$NS" logs deploy/rustfs --tail=100 > "$OUT/rustfs.log" 2>&1
      kc -n external-secrets logs deploy/external-secrets --tail=150 > "$OUT/eso.log" 2>&1
      for p in $(kc -n "$NS" get pods -o name 2>/dev/null | grep "$DB"); do
        kc -n "$NS" logs "$p" --all-containers --tail=150 > "$OUT/$(basename "$p").log" 2>&1
      done
    fi
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# psql as the postgres superuser on the primary pod of cluster $1, database keycloak
sql() { local c=$1; shift; kc -n "$NS" exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
die() { fail "$*"; exit 1; }

source "$ROOT/hack/e2e/lib.sh"

step "kind cluster"
stack_kind

step "cert-manager $CERT_MANAGER_VERSION"
stack_certmanager

step "CloudNativePG chart $CNPG_CHART_VERSION"
stack_cnpg

step "barman-cloud plugin Helm chart $PLUGIN_CHART_VERSION"
stack_plugin

step "S3-compatible store (RustFS) and test credentials"
stack_rustfs

step "keycloak chart with objectStore enabled"
# Only the Keycloak operator's CRDs (the chart renders a Keycloak CR); no server is started.
rm -rf "$WK/operator"; cp -r "$ROOT/helm/keycloak-operator" "$WK/operator"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$WK/operator/Chart.yaml"; rm -f "$WK/operator/Chart.yaml.bak"
helm template op "$WK/operator" --set watchNamespaces=$NS --show-only templates/crds.yaml > "$WK/crds.yaml" 2> "$WK/crds.err" \
  && kc apply --server-side -f "$WK/crds.yaml" > "$WK/crds.log" 2>&1 || { cat "$WK/crds.err"; tail -5 "$WK/crds.log"; die "keycloak CRDs"; }
rm -rf "$WK/keycloak"; cp -r "$ROOT/helm/keycloak" "$WK/keycloak"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$WK/keycloak/Chart.yaml"; rm -f "$WK/keycloak/Chart.yaml.bak"
P=db.cloudnativepg.backup.objectStore
# The arm's FULL values live in a file; every later upgrade passes the same file(s) plus a delta file (never --reuse-values,
# which would mask chart defaults: hack/check-reuse-values.py).
cat > "$WK/main.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://backups/keycloak
        endpointURL: http://rustfs.$NS.svc:9000
        retentionPolicy: 30d
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
        sidecar:
          checksumsWhenRequired: true
YAML
MV=(-f "$WK/main.yaml")
hm install keycloak "$WK/keycloak" -n "$NS" "${MV[@]}" \
  > "$WK/kc.log" 2>&1 && pass "keycloak chart installed (objectStore enabled)" || { tail -20 "$WK/kc.log"; die "keycloak chart"; }
# the checksum env must reach the plugin sidecar in the instance pod (documented workaround for stores that reject boto3 checksums)
sidecar_env() { kc -n "$NS" get pod $DB-1 -o json | jq -e '[(.spec.containers[],.spec.initContainers[]?)|.env[]?|select(.name=="AWS_REQUEST_CHECKSUM_CALCULATION" and .value=="when_required")]|length>0'; }
for k in objectstore/$STORE scheduledbackup/$STORE; do kc -n "$NS" get "$k" >/dev/null 2>&1 && pass "rendered $k" || fail "missing $k"; done

step "Cluster Ready, WAL archiving OK, base backup"
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "CNPG cluster Ready" || die "CNPG cluster not Ready"
if waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s; then
  pass "ContinuousArchiving condition True"
else
  fail "ContinuousArchiving not True"; kc -n "$NS" get cluster $DB -o jsonpath='{.status.conditions}'; echo
fi
backup_done() { kc -n "$NS" get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 backup_done && pass "immediate base backup completed (method plugin)" || { kc -n "$NS" get backup -o wide; die "no completed base backup"; }

waitfor 12 sidecar_env && pass "AWS_REQUEST_CHECKSUM_CALCULATION=when_required reached the instance pod's sidecar" || { fail "checksum env not in the instance pod"; kc -n "$NS" get pod $DB-1 -o json | jq -c '[(.spec.containers[],.spec.initContainers[]?)|{name,env:[.env[]?.name]}]'; kc -n "$NS" get objectstore $STORE -o jsonpath='{.spec.instanceSidecarConfiguration}'; echo; }

step "marker rows and the recovery point"
sql $DB "create table pitr_marker(id text primary key, at timestamptz default now())" >/dev/null
sql $DB "insert into pitr_marker(id) values ('A')" >/dev/null
sleep 3
T=$(sql $DB "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
sql $DB "insert into pitr_marker(id) values ('B')" >/dev/null
echo "EVIDENCE recovery target T=$T"
echo "EVIDENCE original rows with commit times: $(sql $DB "select string_agg(id||'@'||to_char(at at time zone 'UTC','HH24:MI:SS.US'), ' ' order by id) from pitr_marker")"
W=$(sql $DB "select pg_walfile_name(pg_current_wal_lsn())")
sql $DB "select pg_switch_wal()" >/dev/null
archived() { local last; last=$(sql $DB "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$W" || "$last" == "$W" ]]; }
waitfor 60 archived && pass "WAL segment $W (holding row B) archived" || { sql $DB "select * from pg_stat_archiver"; die "WAL segment not archived"; }

# recovery <name> [targetTime] [object store] [serverName]  (default: the main's store and folder)
recover() {
  local name=$1 target=${2:-} store=${3:-$STORE} server=${4:-$DB}
  cat > "$WK/$name.yaml" <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $name
  namespace: $NS
spec:
  instances: 1
  storage:
    size: 1Gi
  bootstrap:
    recovery:
      source: origin
      database: keycloak
      owner: keycloak
$( [ -n "$target" ] && printf '      recoveryTarget:\n        targetTime: "%s"\n' "$target" )
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: $store
          serverName: $server
YAML
  kc apply -f "$WK/$name.yaml" >/dev/null
}
rows() { sql "$1" "select coalesce(string_agg(id, ',' order by id),'') from pitr_marker"; }

step "recovery to T"
recover keycloak-db-pitr "$T"
waitfor 180 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-pitr --timeout=5s && pass "PITR cluster Ready" || { kc -n "$NS" get cluster,pods; die "PITR cluster not Ready"; }
R=$(rows keycloak-db-pitr); echo "EVIDENCE PITR cluster rows (target $T): [$R]"
[ "$R" = "A" ] && pass "PITR: row A present, row B ABSENT" || fail "PITR rows are [$R], expected [A]"

step "control: recovery to the latest point"
recover keycloak-db-latest
waitfor 180 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-latest --timeout=5s && pass "latest cluster Ready" || { kc -n "$NS" get cluster,pods; die "latest cluster not Ready"; }
R=$(rows keycloak-db-latest); echo "EVIDENCE latest-recovery rows: [$R]"
[ "$R" = "A,B" ] && pass "control: recovery without a target has A and B" || fail "latest rows are [$R], expected [A,B]"

step "control: the original cluster"
R=$(rows $DB); echo "EVIDENCE original rows: [$R]"
[ "$R" = "A,B" ] && pass "control: the original cluster still has A and B" || fail "original rows are [$R], expected [A,B]"

step "restore THROUGH VALUES: recovery.* with target T"
# free the hand-made recovery clusters (memory); the chart-rendered one is what is tested from here
kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db-pitr keycloak-db-latest --wait=true >/dev/null 2>&1
RC=db.cloudnativepg.recovery
# recovery.imageName is required: the SOURCE cluster's image, read live (a physical restore cannot cross a PostgreSQL major)
SRC_IMG=$(kc -n "$NS" get cluster.postgresql.cnpg.io $DB -o jsonpath='{.status.image}')
echo "EVIDENCE recovery.imageName from the main Cluster's status.image: $SRC_IMG"
[ -n "$SRC_IMG" ] && pass "read the source image from status.image" || die "empty status.image"
cat > "$WK/main-rec.yaml" <<YAML
db:
  cloudnativepg:
    recovery:
      enabled: true
      clusterName: keycloak-db-restored
      imageName: "$SRC_IMG"
      target:
        time: "$T"
      archive:
        enabled: true
YAML
MV+=(-f "$WK/main-rec.yaml")
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${MV[@]}" > "$WK/kc-up1.log" 2>&1 \
  && pass "helm upgrade with recovery.enabled and target.time" || { tail -20 "$WK/kc-up1.log"; die "helm upgrade (recovery)"; }
waitfor 180 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "chart-rendered recovery Cluster Ready" || { kc -n "$NS" get cluster,pods; die "recovery Cluster not Ready"; }
[ "$(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.imageName}')" = "$SRC_IMG" ] && pass "the recovery Cluster runs the source's image" || fail "the recovery Cluster's image differs from the source's"
R=$(rows keycloak-db-restored); echo "EVIDENCE values-restored cluster rows (target $T): [$R]"
[ "$R" = "A" ] && pass "values restore: row A present, row B ABSENT" || fail "values-restore rows are [$R], expected [A]"
R=$(rows $DB); echo "EVIDENCE main cluster rows after the restore: [$R]"
[ "$R" = "A,B" ] && pass "values restore: the main Cluster still has A and B" || fail "main rows are [$R], expected [A,B]"
waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s \
  && pass "recovery Cluster archives under its own serverName (ContinuousArchiving True)" || fail "recovery Cluster is not archiving"
kc -n "$NS" get cluster keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters}'; echo
kc_db() { kc -n "$NS" get keycloak keycloak -o json | jq -r '[.spec.db.host,.spec.db.usernameSecret.name,.spec.db.passwordSecret.name]|join(" ")'; }
[ "$(kc_db)" = "$DB-rw $DB-app $DB-app" ] && pass "Keycloak CR serves the main cluster (serve: main)" || fail "Keycloak CR db is [$(kc_db)] with serve main"

step "the restored database's own schedule of full backups (recovery.archive.enabled)"
RSB=keycloak-db-restored-objectstore
kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $RSB >/dev/null 2>&1 && pass "ScheduledBackup $RSB rendered for the restored Cluster" || fail "no ScheduledBackup $RSB"
MSB=$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $STORE -o json | jq -c '.spec|{schedule,immediate,backupOwnerReference,method,plugin:.pluginConfiguration.name}')
RSBS=$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $RSB -o json | jq -c '.spec|{schedule,immediate,backupOwnerReference,method,plugin:.pluginConfiguration.name}')
[ "$MSB" = "$RSBS" ] && pass "the restored Cluster's schedule has the main's settings ($RSBS)" || fail "schedules differ: main $MSB, restored $RSBS"
[ "$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $RSB -o jsonpath='{.spec.cluster.name}')" = keycloak-db-restored ] && pass "it belongs to the restored Cluster" || fail "wrong cluster in the restored Cluster's schedule"
kc -n "$NS" get scheduledbackup.postgresql.cnpg.io -o json | jq -r '.items[]|"\(.metadata.name) -> \(.spec.cluster.name)"' | sed 's/^/EVIDENCE scheduledbackup /'
restored_backups() { kc -n "$NS" get backup -o json | jq -r '[.items[]|select(.spec.cluster.name=="keycloak-db-restored" and .spec.method=="plugin")|"\(.metadata.name)=\(.status.phase // "none")"]|join(" ")'; }
restored_done() { kc -n "$NS" get backup -o json | jq -e '[.items[]|select(.spec.cluster.name=="keycloak-db-restored" and .spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
if waitfor 36 restored_done; then pass "the first full backup of the restored Cluster (made by the schedule, immediate) completed"
else
  fail "the first full backup of the restored Cluster did not complete in 3 min: $(restored_backups)"
  kc -n "$NS" get backup -o json | jq -r '.items[]|select(.spec.cluster.name=="keycloak-db-restored")|"RECORD first backup \(.metadata.name): \(.status.phase) \(.status.error // "")"' | cut -c1-300
  # keep the rest of the arm meaningful: take one by hand, which a person would do
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata:\n  name: keycloak-db-restored-by-hand\n  namespace: %s\nspec:\n  method: plugin\n  cluster:\n    name: keycloak-db-restored\n  pluginConfiguration:\n    name: barman-cloud.cloudnative-pg.io\n' "$NS" | kc apply -f - >/dev/null
  waitfor 36 restored_done && pass "a base backup taken by hand completed" || die "no completed base backup of the restored Cluster"
fi
echo "EVIDENCE restored Cluster backups: $(restored_backups)"
kc -n "$NS" get backup -o json | jq -r '.items[]|select(.spec.cluster.name=="keycloak-db-restored")|"RECORD (d) \(.metadata.name) \(.status.phase) started=\(.status.startedAt // "-") stopped=\(.status.stoppedAt // "-") \(.status.error // "")"' | cut -c1-300
kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o json | jq -r '"RECORD (d) restored Cluster creation=\(.metadata.creationTimestamp); first backup of it created: see the Backup lines above"'

step "point-in-time restore FROM the restored database's own backup"
# rows C and D are written on the restored Cluster; the target lies between them; the base backup it restores from is the restored Cluster's own
sql keycloak-db-restored "insert into pitr_marker(id) values ('C')" >/dev/null
sleep 3
T2=$(sql keycloak-db-restored "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
sql keycloak-db-restored "insert into pitr_marker(id) values ('D')" >/dev/null
echo "EVIDENCE own-backup target T2=$T2; restored Cluster rows: $(rows keycloak-db-restored)"
W2=$(sql keycloak-db-restored "select pg_walfile_name(pg_current_wal_lsn())")
sql keycloak-db-restored "select pg_switch_wal()" >/dev/null
archived2() { local last; last=$(sql keycloak-db-restored "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$W2" || "$last" == "$W2" ]]; }
waitfor 60 archived2 && pass "WAL segment $W2 (holding row D) archived by the restored Cluster" || die "the restored Cluster did not archive $W2"
# its own folder: the second Cluster reads <restored>'s folder through the main's ObjectStore (the one it archives to now)
recover keycloak-db-own "$T2" "$STORE" keycloak-db-restored
waitfor 180 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-own --timeout=5s && pass "the cluster restored from the restored database's own backup is Ready" || { kc -n "$NS" get cluster,pods; die "own-backup restore not Ready"; }
R=$(rows keycloak-db-own); echo "EVIDENCE own-backup restore rows (target $T2): [$R]"
[ "$R" = "A,C" ] && pass "restore from the restored database's own backup: C present, D ABSENT (A from before)" || fail "own-backup restore rows are [$R], expected [A,C]"
kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db-own --wait=true >/dev/null 2>&1

step "serve: recovery, then back to main"
printf 'db:\n  cloudnativepg:\n    serve: recovery\n' > "$WK/main-serve-rec.yaml"
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${MV[@]}" -f "$WK/main-serve-rec.yaml" > "$WK/kc-up2.log" 2>&1 || { tail -20 "$WK/kc-up2.log"; die "helm upgrade (serve recovery)"; }
echo "EVIDENCE Keycloak CR db with serve=recovery: [$(kc_db)]"
[ "$(kc_db)" = "keycloak-db-restored-rw keycloak-db-restored-app keycloak-db-restored-app" ] && pass "serve: recovery points the Keycloak CR at the recovery cluster (host and Secret)" || fail "serve recovery: [$(kc_db)]"
printf 'db:\n  cloudnativepg:\n    serve: main\n' > "$WK/main-serve-main.yaml"
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${MV[@]}" -f "$WK/main-serve-main.yaml" > "$WK/kc-up3.log" 2>&1 || { tail -20 "$WK/kc-up3.log"; die "helm upgrade (serve main)"; }
[ "$(kc_db)" = "$DB-rw $DB-app $DB-app" ] && pass "serve: main points it back" || fail "serve main again: [$(kc_db)]"

step "promote the restored cluster to the main (the documented procedure)"
# One upgrade: the restored Cluster's name becomes db.cloudnativepg.clusterName, recovery.* is switched off. The old main
# drops out of the manifest and is KEPT (not deleted); the restored Cluster becomes the chart's main Cluster.
# BEFORE: what must carry over unchanged. The schedule of the restored Cluster is the SAME object after the promotion (one uid), and
# the plugin parameters of the Cluster change from the main's ObjectStore to its own (to measure: restart? archiving gap?).
SB_UID0=$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $RSB -o jsonpath='{.metadata.uid}')
POD0=$(kc -n "$NS" get pod keycloak-db-restored-1 -o jsonpath='{.metadata.uid}'); PM0=$(sql keycloak-db-restored "select pg_postmaster_start_time()")
RESTART0=$(kc -n "$NS" get pod keycloak-db-restored-1 -o jsonpath='{.status.containerStatuses[?(@.name=="postgres")].restartCount}')
ARCHCNT0=$(sql keycloak-db-restored "select archived_count from pg_stat_archiver")
echo "EVIDENCE before the promotion: schedule uid $SB_UID0; plugin parameters $(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters}'); archived_count $ARCHCNT0"
cat > "$WK/main-promote.yaml" <<YAML
db:
  cloudnativepg:
    clusterName: keycloak-db-restored
    imageName: "$SRC_IMG"
    serve: main
    recovery:
      enabled: false
      archive:
        enabled: false
YAML
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${MV[@]}" -f "$WK/main-promote.yaml" > "$WK/kc-up4.log" 2>&1 \
  && pass "helm upgrade: clusterName=keycloak-db-restored, recovery off" || { tail -20 "$WK/kc-up4.log"; fail "promotion upgrade"; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "promoted Cluster Ready" || { kc -n "$NS" get cluster,pods; fail "promoted Cluster not Ready"; }
R=$(rows keycloak-db-restored); echo "EVIDENCE promoted cluster rows: [$R]"
[ "$R" = "A,C,D" ] && pass "promoted Cluster holds the restored data and the rows written to it since [A,C,D]" || fail "promoted rows are [$R], expected [A,C,D]"
[ "$(kc_db)" = "keycloak-db-restored-rw keycloak-db-restored-app keycloak-db-restored-app" ] && pass "Keycloak CR serves the promoted cluster as the main" || fail "after promotion the Keycloak CR db is [$(kc_db)]"
kc -n "$NS" get cluster.postgresql.cnpg.io $DB >/dev/null 2>&1 && pass "the old main Cluster was kept" || fail "the old main Cluster was deleted by the promotion"
waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "promoted Cluster archives to the new ObjectStore" || fail "promoted Cluster not archiving"
promoted_backup() { kc -n "$NS" get backup -o json | jq -e '[.items[]|select(.spec.cluster.name=="keycloak-db-restored" and .spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 promoted_backup && pass "promoted Cluster has a completed base backup (the one of the recovery phase: same folder, nothing new needed)" || { kc -n "$NS" get backup -o wide; fail "no completed base backup of the promoted Cluster"; }
# the schedule is taken over, not doubled; the old main drops out of the manifest and loses its schedule (documented)
[ "$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io -o json | jq '[.items[]|select(.spec.cluster.name=="keycloak-db-restored")]|length')" = 1 ] && pass "exactly ONE ScheduledBackup for the promoted Cluster" || fail "ScheduledBackups of the promoted Cluster: $(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io -o json | jq -c '[.items[]|{n:.metadata.name,c:.spec.cluster.name}]')"
[ "$(kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $RSB -o jsonpath='{.metadata.uid}')" = "$SB_UID0" ] && pass "it is the SAME object as before the promotion (same uid, taken over, not recreated)" || fail "the schedule was recreated by the promotion (uid changed)"
kc -n "$NS" get scheduledbackup.postgresql.cnpg.io $STORE >/dev/null 2>&1 && fail "the old main's ScheduledBackup still exists" || pass "the old main's ScheduledBackup is gone (it is not scheduled any more)"
echo "EVIDENCE after the promotion: plugin parameters $(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters}')"
[ "$(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters.barmanObjectName}')" = keycloak-db-restored-objectstore ] && pass "the promoted Cluster archives through its own ObjectStore" || fail "barmanObjectName after the promotion is not keycloak-db-restored-objectstore"
# (c) what the switch of the ObjectStore did to the running archive
echo "RECORD (c) pod uid: $POD0 -> $(kc -n "$NS" get pod keycloak-db-restored-1 -o jsonpath='{.metadata.uid}'); postmaster start: $PM0 -> $(sql keycloak-db-restored "select pg_postmaster_start_time()"); postgres restartCount: $RESTART0 -> $(kc -n "$NS" get pod keycloak-db-restored-1 -o jsonpath='{.status.containerStatuses[?(@.name=="postgres")].restartCount}')"
sql keycloak-db-restored "insert into pitr_marker(id) values ('F')" >/dev/null
sleep 3
T3=$(sql keycloak-db-restored "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
sql keycloak-db-restored "insert into pitr_marker(id) values ('G')" >/dev/null
W3=$(sql keycloak-db-restored "select pg_walfile_name(pg_current_wal_lsn())"); sql keycloak-db-restored "select pg_switch_wal()" >/dev/null
archived3() { local last; last=$(sql keycloak-db-restored "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$W3" || "$last" == "$W3" ]]; }
waitfor 60 archived3 && pass "after the switch of the ObjectStore the WAL holding rows F and G is archived" || fail "WAL $W3 not archived after the promotion"
echo "RECORD (c) archived_count: $ARCHCNT0 -> $(sql keycloak-db-restored "select archived_count from pg_stat_archiver"); failed_count $(sql keycloak-db-restored "select failed_count from pg_stat_archiver"); ContinuousArchiving=$(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o json | jq -r '[.status.conditions[]?|select(.type=="ContinuousArchiving")|.status]|first // "none"')"
# a restore across the switch: base backup and WAL from before it, WAL from after it, all in one folder, read through the NEW ObjectStore
recover keycloak-db-across "$T3" keycloak-db-restored-objectstore keycloak-db-restored
waitfor 180 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-across --timeout=5s && pass "restore across the ObjectStore switch is Ready" || { kc -n "$NS" get cluster,pods; fail "restore across the switch not Ready"; }
R=$(rows keycloak-db-across); echo "EVIDENCE restore across the switch rows (target $T3): [$R]"
[ "$R" = "A,C,D,F" ] && pass "restore across the switch: rows from before (C, D) and after (F) it are there, G ABSENT" || fail "restore across the switch rows are [$R], expected [A,C,D,F]"
kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db-across --wait=true >/dev/null 2>&1

step "keep: helm uninstall must not delete either Cluster or its PVC"
hm uninstall keycloak -n "$NS" > "$WK/kc-un.log" 2>&1 && pass "helm uninstall" || { tail "$WK/kc-un.log"; fail "helm uninstall"; }
sleep 20
kc -n "$NS" get keycloak keycloak >/dev/null 2>&1 && fail "control: the Keycloak CR survived the uninstall (the uninstall did not happen)" || pass "control: the Keycloak CR is gone (the release was really removed)"
for c in $DB keycloak-db-restored; do
  kc -n "$NS" get cluster.postgresql.cnpg.io "$c" >/dev/null 2>&1 && pass "Cluster $c survived helm uninstall" || fail "Cluster $c was deleted by helm uninstall"
  kc -n "$NS" get pvc "$c-1" >/dev/null 2>&1 && pass "PVC $c-1 survived helm uninstall" || fail "PVC $c-1 was deleted by helm uninstall"
done
kc -n "$NS" get objectstore.barmancloud.cnpg.io "$STORE" >/dev/null 2>&1 && pass "ObjectStore survived helm uninstall" || fail "ObjectStore was deleted by helm uninstall"

step "credentials ONLY through an ExternalSecret (External Secrets Operator $ESO_CHART_VERSION)"
# The ESO kubernetes provider reads the seeded Secret store-creds (namespace $NS) through a namespaced SecretStore. Chosen over the fake
# provider because no secret value appears in any manifest, it is a real provider path, and it exercises the key + property mapping.
# The arm runs in its own namespace, where NO Secret with the credentials exists except the one the ExternalSecret produces.
kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db keycloak-db-restored --wait=true --timeout=300s >/dev/null 2>&1   # free memory; the explicit delete the README names
hm repo add eso https://charts.external-secrets.io > "$WK/repo-eso.log" 2>&1 || { cat "$WK/repo-eso.log"; exit 1; }
hm install external-secrets eso/external-secrets --version "$ESO_CHART_VERSION" -n external-secrets --create-namespace --wait --timeout 8m > "$WK/eso.log" 2>&1 \
  && pass "external-secrets chart $ESO_CHART_VERSION" || { tail -20 "$WK/eso.log"; die "external-secrets chart"; }
kc get crd externalsecrets.external-secrets.io >/dev/null 2>&1 && pass "ExternalSecret CRD served (external-secrets.io/v1)" || die "ExternalSecret CRD missing"
EN=kc-eso
kc create namespace $EN >/dev/null
cat > "$WK/eso-store.yaml" <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: store-reader
  namespace: $EN
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: store-reader
  namespace: $NS
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["store-creds"]
    verbs: ["get"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["list", "watch"]
  - apiGroups: ["authorization.k8s.io"]
    resources: ["selfsubjectrulesreviews"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: store-reader
  namespace: $NS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: store-reader
subjects:
  - kind: ServiceAccount
    name: store-reader
    namespace: $EN
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: example-store
  namespace: $EN
spec:
  provider:
    kubernetes:
      remoteNamespace: $NS
      server:
        caProvider:
          type: ConfigMap
          name: kube-root-ca.crt
          key: ca.crt
      auth:
        serviceAccount:
          name: store-reader
YAML
kc apply -f "$WK/eso-store.yaml" >/dev/null && pass "SecretStore (kubernetes provider) applied" || die "SecretStore apply"
waitfor 24 kc -n $EN wait --for=condition=Ready secretstore/example-store --timeout=5s && pass "SecretStore Ready" || { kc -n $EN get secretstore -o yaml | grep -A8 conditions; die "SecretStore not Ready"; }
E=db.cloudnativepg.backup.objectStore.externalSecret
hm install keycloak "$WK/keycloak" -n $EN --set keycloak.ingress.enabled=false \
  --set $P.enabled=true --set $P.destinationPath=s3://backups/keycloak-eso \
  --set $P.endpointURL=http://rustfs.$NS.svc:9000 \
  --set $E.enabled=true --set $E.secretStoreRef.kind=SecretStore --set $E.secretStoreRef.name=example-store \
  --set $E.refreshInterval=10m \
  --set $E.s3.accessKeyId.key=store-creds --set $E.s3.accessKeyId.property=ACCESS_KEY_ID \
  --set $E.s3.secretAccessKey.key=store-creds --set $E.s3.secretAccessKey.property=ACCESS_SECRET_KEY \
  > "$WK/kc-eso.log" 2>&1 && pass "[eso] keycloak chart installed (credentials via ExternalSecret only)" || { tail -20 "$WK/kc-eso.log"; die "[eso] keycloak chart"; }
ES=keycloak-db-objectstore-credentials
waitfor 36 kc -n $EN wait --for=condition=Ready externalsecret/$ES --timeout=5s && pass "[eso] ExternalSecret Ready" \
  || { kc -n $EN get externalsecret $ES -o jsonpath='{.status.conditions}'; echo; die "[eso] ExternalSecret not Ready"; }
KEYS=$(kc -n $EN get secret $ES -o json | jq -r '.data|keys|sort|join(",")')
echo "EVIDENCE [eso] produced Secret key names: $KEYS"
[ "$KEYS" = "ACCESS_KEY_ID,ACCESS_SECRET_KEY" ] && pass "[eso] the produced Secret has the expected key names" || fail "[eso] produced Secret keys are [$KEYS]"
same() { [ "$(kc -n "$NS" get secret store-creds -o jsonpath="{.data.$1}")" = "$(kc -n $EN get secret $ES -o jsonpath="{.data.$2}")" ]; }
same ACCESS_KEY_ID ACCESS_KEY_ID && same ACCESS_SECRET_KEY ACCESS_SECRET_KEY && pass "[eso] the produced values equal the remote ones (compared, not printed)" || fail "[eso] produced values differ from the remote ones"
kc -n $EN get secret store-creds >/dev/null 2>&1 && fail "[eso] control: a hand-made credentials Secret exists in the arm's namespace" || pass "[eso] control: no hand-made credentials Secret in the arm's namespace"
waitfor 120 kc -n $EN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[eso] CNPG cluster Ready" || { kc -n $EN get cluster,pods; die "[eso] CNPG cluster not Ready"; }
waitfor 60 kc -n $EN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[eso] ContinuousArchiving True through the ExternalSecret credentials" || fail "[eso] not archiving"
eso_backup() { kc -n $EN get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 eso_backup && pass "[eso] base backup completed through the ExternalSecret credentials" || { kc -n $EN get backup -o wide; fail "[eso] no completed base backup"; }

step "ENABLE ON AN EXISTING CLUSTER: install with objectStore OFF, enable later, then an on-demand base backup"
# Reproduction of a live finding: the ScheduledBackup's immediate Backup fires when the ScheduledBackup is created, BEFORE the operator has
# recreated the instance pod with the barman-cloud sidecar. What is observed is recorded, not asserted (it is a race).
kc -n "$EN" delete cluster.postgresql.cnpg.io $DB --wait=true --timeout=300s >/dev/null 2>&1   # free memory; the explicit delete the README names
XN=kc-existing
kc create namespace $XN >/dev/null
kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $XN apply -f - >/dev/null \
  && pass "[existing] credential Secret store-creds copied (values not printed)" || die "[existing] copy of store-creds"
xsql() { local c=$1; shift; kc -n $XN exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
xrows() { xsql "$1" "select coalesce(string_agg(id, ',' order by id),'') from pitr_marker"; }
printf 'keycloak:\n  ingress:\n    enabled: false\n' > "$WK/ex-base.yaml"
XV=(-f "$WK/ex-base.yaml")
hm install keycloak "$WK/keycloak" -n $XN "${XV[@]}" > "$WK/kc-ex.log" 2>&1 \
  && pass "[existing] keycloak chart installed with objectStore OFF" || { tail -20 "$WK/kc-ex.log"; die "[existing] keycloak chart"; }
waitfor 120 kc -n $XN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[existing] CNPG cluster Ready (no object store)" || { kc -n $XN get cluster,pods; die "[existing] cluster not Ready"; }
[ "$(kc -n $XN get cluster.postgresql.cnpg.io $DB -o jsonpath='{.spec.plugins}')" = "" ] && pass "[existing] control: the Cluster has no plugins before the upgrade" || fail "[existing] the Cluster already has plugins"
xsql $DB "create table pitr_marker(id text primary key, at timestamptz default now())" >/dev/null
xsql $DB "insert into pitr_marker(id) values ('A'),('B')" >/dev/null
POD0=$(kc -n $XN get pod $DB-1 -o jsonpath='{.metadata.uid}')
cat > "$WK/ex-enable.yaml" <<YAML
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://backups/keycloak-existing
        endpointURL: http://rustfs.$NS.svc:9000
        retentionPolicy: 30d
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
        sidecar:
          checksumsWhenRequired: true
YAML
XV+=(-f "$WK/ex-enable.yaml")
hm upgrade keycloak "$WK/keycloak" -n $XN "${XV[@]}" > "$WK/kc-ex-up.log" 2>&1 \
  && pass "[existing] helm upgrade: objectStore ON (scheduledBackup.immediate left on)" || { tail -20 "$WK/kc-ex-up.log"; die "[existing] enable upgrade"; }
# record what the immediate Backup does until the instance pod is recreated (the operator rolls it to add the sidecar)
SEEN=""; REPRO=no
for i in $(seq 1 120); do
  LINE=$(kc -n $XN get backup -o json | jq -r '[.items[]|"\(.metadata.name) phase=\(.status.phase // "-") error=\(.status.error // "-")"]|sort|join(" | ")')
  [ "$LINE" != "$SEEN" ] && { echo "EVIDENCE [existing] $(date -u +%H:%M:%SZ) Backups: ${LINE:-none}"; SEEN=$LINE; }
  case "$LINE" in *"requested plugin is not available"*) REPRO=yes;; esac
  [ "$(kc -n $XN get pod $DB-1 -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$POD0" ] && [ -n "$(kc -n $XN get pod $DB-1 -o name 2>/dev/null)" ] && break
  sleep 5
done
echo "EVIDENCE [existing] the instance pod was recreated: $([ "$(kc -n $XN get pod $DB-1 -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$POD0" ] && echo yes || echo not-within-10-min)"
waitfor 120 kc -n $XN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s || true
waitfor 120 kc -n $XN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[existing] ContinuousArchiving True after the instance was recreated" || { kc -n $XN get cluster $DB -o jsonpath='{.status.conditions}'; echo; fail "[existing] ContinuousArchiving not True"; }
sleep 15
echo "EVIDENCE [existing] Backups after the recreate: $(kc -n $XN get backup -o json | jq -r '[.items[]|"\(.metadata.name) phase=\(.status.phase // "-") error=\(.status.error // "-")"]|sort|join(" | ")')"
echo "EVIDENCE [existing] Cluster conditions LastBackupSucceeded: $(kc -n $XN get cluster.postgresql.cnpg.io $DB -o json | jq -c '[.status.conditions[]?|select(.type=="LastBackupSucceeded")|{status,reason,message}]')"
echo "EVIDENCE [existing] REPRODUCTION (immediate Backup failing with 'requested plugin is not available'): $REPRO (recorded, not asserted: it is a race)"
echo "EVIDENCE [existing] ObjectStore status before an on-demand backup: $(kc -n $XN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.status}')"

# the fix: an on-demand base backup through values, once archiving is on
printf 'db:\n  cloudnativepg:\n    backup:\n      objectStore:\n        onDemandBackups:\n          - after-enable\n' > "$WK/ex-od.yaml"
XV+=(-f "$WK/ex-od.yaml")
hm upgrade keycloak "$WK/keycloak" -n $XN "${XV[@]}" > "$WK/kc-ex-od.log" 2>&1 \
  && pass "[existing] helm upgrade: onDemandBackups=[after-enable]" || { tail -20 "$WK/kc-ex-od.log"; die "[existing] onDemandBackups upgrade"; }
OD=$DB-after-enable
od_done() { [ "$(kc -n $XN get backup $OD -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitfor 120 od_done && pass "[existing] the on-demand Backup $OD is completed" || { kc -n $XN get backup $OD -o yaml | tail -30; fail "[existing] on-demand Backup not completed"; }
[ "$(kc -n $XN get backup $OD -o jsonpath='{.spec.method}')" = plugin ] && pass "[existing] it is method plugin" || fail "[existing] on-demand Backup method is not plugin"
[ "$(kc -n $XN get backup $OD -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}')" = keep ] && pass "[existing] it carries helm.sh/resource-policy: keep" || fail "[existing] no keep annotation on the on-demand Backup"
rec_window() { kc -n $XN get objectstore.barmancloud.cnpg.io $STORE -o json | jq -e --arg s $DB '.status.serverRecoveryWindow[$s] | (.firstRecoverabilityPoint // "") != "" and (.lastSuccessfulBackupTime // "") != ""'; }
waitfor 60 rec_window && pass "[existing] ObjectStore status: firstRecoverabilityPoint and lastSuccessfulBackupTime are set" || { fail "[existing] ObjectStore status has no recovery window"; }
echo "EVIDENCE [existing] ObjectStore status after the on-demand backup: $(kc -n $XN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.status}')"
echo "EVIDENCE [existing] Cluster LastBackupSucceeded now: $(kc -n $XN get cluster.postgresql.cnpg.io $DB -o json | jq -c '[.status.conditions[]?|select(.type=="LastBackupSucceeded")|{status,reason}]')"

# point-in-time restore from that base backup, through values
xsql $DB "insert into pitr_marker(id) values ('C')" >/dev/null
sleep 3
XT=$(xsql $DB "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
xsql $DB "insert into pitr_marker(id) values ('D')" >/dev/null
XW=$(xsql $DB "select pg_walfile_name(pg_current_wal_lsn())")
xsql $DB "select pg_switch_wal()" >/dev/null
x_archived() { local last; last=$(xsql $DB "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$XW" || "$last" == "$XW" ]]; }
waitfor 60 x_archived && pass "[existing] WAL segment $XW (holding row D) archived" || die "[existing] WAL not archived"
XIMG=$(kc -n $XN get cluster.postgresql.cnpg.io $DB -o jsonpath='{.status.image}')
echo "EVIDENCE [existing] recovery target $XT, recovery.imageName $XIMG"
cat > "$WK/ex-rec.yaml" <<YAML
db:
  cloudnativepg:
    recovery:
      enabled: true
      clusterName: keycloak-db-restored
      imageName: "$XIMG"
      target:
        time: "$XT"
YAML
XV+=(-f "$WK/ex-rec.yaml")
hm upgrade keycloak "$WK/keycloak" -n $XN "${XV[@]}" > "$WK/kc-ex-rec.log" 2>&1 \
  && pass "[existing] helm upgrade: recovery to $XT" || { tail -20 "$WK/kc-ex-rec.log"; die "[existing] recovery upgrade"; }
waitfor 180 kc -n $XN wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "[existing] restored Cluster Ready" || { kc -n $XN get cluster,pods; die "[existing] restored Cluster not Ready"; }
R=$(xrows keycloak-db-restored); echo "EVIDENCE [existing] PITR rows (target $XT): [$R]"
[ "$R" = "A,B,C" ] && pass "[existing] PITR from the on-demand base backup: A,B (before the backup) and C present, D absent" || fail "[existing] PITR rows are [$R], expected [A,B,C]"

# a Backup object is a request, not the data: deleting it must not make the store unrestorable
kc -n $XN delete backup $OD >/dev/null && pass "[existing] deleted the Backup object $OD explicitly"
kc -n $XN delete cluster.postgresql.cnpg.io keycloak-db-restored --wait=true --timeout=300s >/dev/null 2>&1
printf 'db:\n  cloudnativepg:\n    recovery:\n      clusterName: keycloak-db-restored2\n' > "$WK/ex-rec2.yaml"
hm upgrade keycloak "$WK/keycloak" -n $XN "${XV[@]}" -f "$WK/ex-rec2.yaml" > "$WK/kc-ex-rec2.log" 2>&1 \
  && pass "[existing] helm upgrade: recovery again, under a new name, after the Backup object was deleted" || { tail -20 "$WK/kc-ex-rec2.log"; fail "[existing] second recovery upgrade"; }
waitfor 180 kc -n $XN wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored2 --timeout=5s && pass "[existing] second restored Cluster Ready" || { kc -n $XN get cluster,pods; fail "[existing] second restored Cluster not Ready"; }
R=$(xrows keycloak-db-restored2 2>/dev/null); echo "EVIDENCE [existing] rows after the Backup object was deleted: [$R]"
[ "$R" = "A,B,C" ] && pass "[existing] deleting the Backup object did not touch the stored base backup (restore still works)" || fail "[existing] rows after deleting the Backup object are [$R]"

step "OBJECT LOCK: a bucket with a default retention (COMPLIANCE): backups and WAL archiving must not be refused"
# Question: does barman-cloud (3.20.1, in the plugin sidecar) overwrite or delete an object younger than the bucket's retention? It PUTs
# <server>/base/<backup_id>/backup.info twice (STARTED, then DONE). Object Lock needs a versioned bucket, where a PUT to an existing key
# adds a version and is not refused; this arm records the versions and any AccessDenied/403 in the sidecar and plugin logs.
# The S3 API sets a default retention in days (minimum 1), so retention cleanup itself is not exercised here.
kc -n "$XN" delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1   # free memory; explicit deletes
LN=kc-lock
kc create namespace $LN >/dev/null
kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $LN apply -f - >/dev/null \
  && pass "[lock] credential Secret store-creds copied (values not printed)" || die "[lock] copy of store-creds"
python3 -m venv "$WK/venv" >/dev/null 2>&1 && "$WK/venv/bin/pip" install -q boto3==1.43.126 >"$WK/pip.log" 2>&1 && pass "[lock] boto3 1.43.126 (the plugin sidecar's version) installed for the bucket setup" || { tail -5 "$WK/pip.log"; die "[lock] boto3 install"; }
kc -n "$NS" port-forward svc/rustfs 19000:9000 >"$WK/pf.log" 2>&1 &
PF=$!
sleep 5
S3KEY=$(kc -n "$NS" get secret store-creds -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d); S3SEC=$(kc -n "$NS" get secret store-creds -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)
cat > "$WK/lock.py" <<'PY'
import json, os, sys
import boto3
from botocore.config import Config
from botocore.exceptions import ClientError
c = boto3.client("s3", endpoint_url="http://127.0.0.1:19000", aws_access_key_id=os.environ["K"], aws_secret_access_key=os.environ["S"],
                 region_name="us-east-1", config=Config(s3={"addressing_style": "path"}, request_checksum_calculation="when_required", response_checksum_validation="when_required"))
cmd = sys.argv[1]
if cmd == "setup":
    c.create_bucket(Bucket="locked", ObjectLockEnabledForBucket=True)
    c.put_object_lock_configuration(Bucket="locked", ObjectLockConfiguration={"ObjectLockEnabled": "Enabled", "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": 1}}})
    print(json.dumps(c.get_object_lock_configuration(Bucket="locked")["ObjectLockConfiguration"]))
elif cmd == "versions":
    out = {}
    for page in c.get_paginator("list_object_versions").paginate(Bucket="locked"):
        for v in page.get("Versions", []):
            out.setdefault(v["Key"], []).append(v["VersionId"])
    print(json.dumps(out))
elif cmd == "retention":
    key, vid = sys.argv[2], sys.argv[3]
    r = c.get_object_retention(Bucket="locked", Key=key, VersionId=vid)["Retention"]
    print(r["Mode"], r["RetainUntilDate"])
elif cmd == "delete-version":
    key, vid = sys.argv[2], sys.argv[3]
    try:
        c.delete_object(Bucket="locked", Key=key, VersionId=vid)
        print("DELETED")
    except ClientError as e:
        print("REFUSED " + e.response["Error"]["Code"])
PY
lockpy() { K="$S3KEY" S="$S3SEC" "$WK/venv/bin/python" "$WK/lock.py" "$@"; }
LCFG=$(lockpy setup 2>"$WK/lock-setup.err") && pass "[lock] bucket 'locked' created with Object Lock and default retention" || { cat "$WK/lock-setup.err"; kill $PF 2>/dev/null; fail "[lock] RustFS refused the Object Lock bucket setup (see above): the arm cannot run on this store"; LCFG=""; }
if [ -n "$LCFG" ]; then
echo "EVIDENCE [lock] bucket Object Lock configuration: $LCFG"
case "$LCFG" in *COMPLIANCE*) pass "[lock] default retention COMPLIANCE is set";; *) fail "[lock] default retention not as set: $LCFG";; esac
cat > "$WK/lock-base.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://locked/keycloak
        endpointURL: http://rustfs.$NS.svc:9000
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
        sidecar:
          checksumsWhenRequired: true
YAML
LV=(-f "$WK/lock-base.yaml")
hm install keycloak "$WK/keycloak" -n $LN "${LV[@]}" > "$WK/kc-lock.log" 2>&1 \
  && pass "[lock] keycloak chart installed against the locked bucket" || { tail -20 "$WK/kc-lock.log"; die "[lock] keycloak chart"; }
waitfor 120 kc -n $LN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[lock] CNPG cluster Ready" || { kc -n $LN get cluster,pods; die "[lock] cluster not Ready"; }
waitfor 60 kc -n $LN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[lock] ContinuousArchiving True (WAL archiving accepted by the locked bucket)" || { fail "[lock] ContinuousArchiving not True"; kc -n $LN get cluster $DB -o jsonpath='{.status.conditions}'; echo; }
lock_done() { kc -n $LN get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 lock_done && pass "[lock] the immediate base backup completed on the locked bucket" || { kc -n $LN get backup -o wide; fail "[lock] no completed base backup on the locked bucket"; }
printf 'db:\n  cloudnativepg:\n    backup:\n      objectStore:\n        onDemandBackups:\n          - locked-od\n' > "$WK/lock-od.yaml"
hm upgrade keycloak "$WK/keycloak" -n $LN "${LV[@]}" -f "$WK/lock-od.yaml" > "$WK/kc-lock-od.log" 2>&1 \
  && pass "[lock] helm upgrade: onDemandBackups=[locked-od]" || { tail -20 "$WK/kc-lock-od.log"; fail "[lock] onDemandBackups upgrade"; }
od_ok() { [ "$(kc -n $LN get backup $DB-locked-od -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitfor 120 od_ok && pass "[lock] the on-demand Backup completed on the locked bucket" || { kc -n $LN get backup $DB-locked-od -o yaml | tail -20; fail "[lock] on-demand Backup not completed"; }
# WAL archiving after the base backups too: write, switch, wait for the archiver
kc -n $LN exec $DB-1 -c postgres -- psql -U postgres -d keycloak -At -c "create table lock_t(i int); insert into lock_t values (1); select pg_switch_wal()" >/dev/null 2>&1
sleep 20
echo "EVIDENCE [lock] pg_stat_archiver: $(kc -n $LN exec $DB-1 -c postgres -- psql -U postgres -d keycloak -At -c "select archived_count, failed_count, coalesce(last_failed_wal,'-') from pg_stat_archiver" 2>&1)"
echo "EVIDENCE [lock] Backups: $(kc -n $LN get backup -o json | jq -r '[.items[]|"\(.metadata.name) phase=\(.status.phase // "-") error=\(.status.error // "-")"]|sort|join(" | ")')"
echo "EVIDENCE [lock] ObjectStore status: $(kc -n $LN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.status}')"
VERS=$(lockpy versions)
BI=$(echo "$VERS" | jq -r 'to_entries|map(select(.key|endswith("/backup.info")))|map("\(.key|split("/")[-2]) versions=\(.value|length)")|join(" ")')
echo "EVIDENCE [lock] backup.info versions per backup: $BI"
echo "EVIDENCE [lock] objects in the bucket: $(echo "$VERS" | jq 'length'), WAL objects: $(echo "$VERS" | jq '[keys[]|select(contains("/wals/"))]|length')"
echo "$BI" | grep -q 'versions=[2-9]' && echo "EVIDENCE [lock] backup.info was written twice per backup (STARTED, then DONE) and the locked bucket accepted the second PUT" || echo "NOTE [lock] backup.info shows a single version: $BI"
# control: the lock is real: deleting a specific object version is refused
CK=$(echo "$VERS" | jq -r 'keys[]|select(endswith("/backup.info"))' | head -1); CV=$(echo "$VERS" | jq -r --arg k "$CK" '.[$k][0]')
echo "EVIDENCE [lock] retention of $CK: $(lockpy retention "$CK" "$CV" 2>&1)"
DR=$(lockpy delete-version "$CK" "$CV" 2>&1); echo "EVIDENCE [lock] control: delete of a locked object version -> $DR"
case "$DR" in REFUSED*) pass "[lock] control: the bucket really refuses to delete a version inside the retention";; *) fail "[lock] control: a locked object version was deleted ($DR): the lock is not effective, this arm proves nothing";; esac
kill $PF 2>/dev/null
SC="$WK/lock-sidecar.log"; : > "$SC"
kc -n $LN logs $DB-1 --all-containers --prefix --tail=-1 >> "$SC" 2>&1
kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=-1 >> "$SC" 2>&1
cp "$SC" "$OUT/lock-sidecar.log"
BAD=$(grep -c -i -E 'AccessDenied|[( ]403[) ,:]|Forbidden|ObjectLock|Object Lock' "$SC")
echo "EVIDENCE [lock] sidecar and plugin log lines matching AccessDenied|403|Forbidden|Object Lock: $BAD"
[ "$BAD" = 0 ] && pass "[lock] no AccessDenied/403 in the sidecar or plugin logs" || { grep -i -E 'AccessDenied|[( ]403[) ,:]|Forbidden|ObjectLock|Object Lock' "$SC" | head -10 | cut -c1-300 | sed 's/^/LOCKLOG /'; fail "[lock] the sidecar or plugin logged an access error against the locked bucket"; }
fi

# B1 move the destination on a live cluster, B2 restore from a copy in another bucket (recovery.source.store)
. "$ROOT/hack/e2e/backups-copy.sh"
. "$ROOT/hack/e2e/backups-servername.sh"
source "$ROOT/hack/e2e/archiving-alert.sh"
arm_archiving_alert

echo; echo "RESULT fails=$FAILS $(now)"
exit "$FAILS"
