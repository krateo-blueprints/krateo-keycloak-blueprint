#!/usr/bin/env bash
# Kind end-to-end of db.cloudnativepg.walStorage: CloudNativePG and the Cluster the keycloak chart renders (templates/cluster-cnpg.yaml, from THIS
# working tree). No Keycloak is needed: the database volume is what is measured.
#
#   A  new      a new Cluster with walStorage: its own PVC <name>-1-wal, pg_wal is a symlink onto that volume (a different filesystem from PGDATA)
#   B  add      a RUNNING Cluster with data gets walStorage added: what CNPG does (accepts or refuses, restarts the instance or not, how long), and
#               that the rows are all still there afterwards (a hard check) and pg_wal is on the new volume
#   C  remove   the key taken away again from that Cluster (a plain kubectl apply, the same three-way merge as a helm upgrade): CNPG's answer is
#               RECORDED (refused with its message, or accepted and ignored), and the Cluster must stay healthy with its data
#   D  settings what the database reports about its WAL retention (wal_keep_size, max_wal_size, min_wal_size) and the size of pg_wal on a young
#               database, so the documentation quotes measured numbers
#   E  grow     the StorageClass's allowVolumeExpansion, and what CNPG does when storage.size is raised on this class (recorded)
#
#   hack/e2e/wal-storage.sh   (from the repo root; needs kind, kubectl, helm, jq)
# Env: OUT (artifact dir, ./out). No credential is read or printed. Exit status: the number of FAILed lines.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-wal-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}   # CloudNativePG 1.29.1, the version docs/usage.md installs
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
die() { fail "$*"; exit 1; }
fact() { echo "FACT  $*"; }
NS=wal-e2e

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ -s "$KCFG" ]; then
    kc -n "$NS" get cluster,pods,pvc -o wide > "$OUT/objects.txt" 2>&1
    kc -n "$NS" get cluster -o yaml > "$OUT/clusters.yaml" 2>&1
    kc -n "$NS" get events --sort-by=.lastTimestamp > "$OUT/events.txt" 2>&1
    kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=300 > "$OUT/cnpg-operator.log" 2>&1
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
stamp() { rm -rf "$2"; cp -r "$1" "$2"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml"; rm -f "$2/Chart.yaml.bak"; }
stamp "$ROOT/helm/keycloak" "$WK/keycloak"
# render <clusterName> [helm args]: the Cluster the chart renders
render() { local n=$1; shift; helm template r "$WK/keycloak" -s templates/cluster-cnpg.yaml --set db.cloudnativepg.clusterName="$n" "$@"; }
sql() { kc -n "$NS" exec "$1-1" -c postgres -- psql -U postgres -d keycloak -tAc "$2" 2>/dev/null; }
cluster_ready() { [ "$(kc -n "$NS" get cluster "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Cluster in healthy state" ]; }
# pg_wal_info <cluster>: "<symlink target> <device of pg_wal> <device of PGDATA>"
pg_wal_info() {
  kc -n "$NS" exec "$1-1" -c postgres -- sh -c 'd=/var/lib/postgresql/data/pgdata; echo "$(readlink $d/pg_wal || echo not-a-symlink) $(df -P $d/pg_wal/. | tail -1 | cut -d" " -f1) $(df -P $d | tail -1 | cut -d" " -f1)"' 2>/dev/null
}

# start_probe <cluster>: a pod that connects to <cluster>-rw once a second (connect_timeout 1) and logs "<epoch> ok" or "<epoch> fail".
# The password comes from the cluster's own -app Secret by reference and is never printed.
start_probe() {
  local img; img=$(kc -n "$NS" get cluster "$1" -o jsonpath='{.status.image}')
  kc -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: probe-$1
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: $img
      env:
        - name: PGCONNECT_TIMEOUT
          value: "1"
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: $1-app
              key: password
      command:
        - bash
        - -c
        - 'while true; do if psql -h $1-rw -U keycloak -d keycloak -tAc "select 1" >/dev/null 2>&1; then echo "\$(date +%s) ok"; else echo "\$(date +%s) fail"; fi; sleep 1; done'
YAML
  kc -n "$NS" wait --for=condition=Ready "pod/probe-$1" --timeout=180s >/dev/null
}
# probe_report <cluster> <since-epoch>: longest stretch in seconds without a successful query since the epoch, and the counts
probe_report() {
  kc -n "$NS" logs "probe-$1" 2>/dev/null | awk -v since="$2" '$1>=since{ if($2=="ok"){ if(last && $1-last>gap) gap=$1-last; last=$1; ok++ } else bad++ } END{ printf "longest gap between two successful queries %d s; %d ok, %d failed attempts", gap, ok, bad }'
}

step "kind cluster and CloudNativePG"
echo "start $(now); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
hm install cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_CHART_VERSION" || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart"; }
fact "CloudNativePG operator image: $(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')"
kc create namespace "$NS" >/dev/null

step "A: a NEW cluster with walStorage"
render wal-new --set db.cloudnativepg.walStorage.size=1Gi | kc -n "$NS" apply -f - >/dev/null && pass "Cluster wal-new applied" || die "apply wal-new"
waitfor 120 cluster_ready wal-new && pass "wal-new healthy" || { kc -n "$NS" get cluster wal-new -o yaml | tail -30; die "wal-new not healthy"; }
kc -n "$NS" get pvc -o custom-columns=NAME:.metadata.name,SIZE:.spec.resources.requests.storage,ROLE:'.metadata.labels.cnpg\.io/pvcRole' | tee "$OUT/pvc-a.txt"
[ "$(kc -n "$NS" get pvc wal-new-1-wal -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null)" = 1Gi ] && pass "A: PVC wal-new-1-wal exists, 1Gi" || fail "A: no PVC wal-new-1-wal of 1Gi"
read -r LINK DWAL DDATA <<< "$(pg_wal_info wal-new)"
fact "A: pg_wal -> $LINK; device of pg_wal $DWAL; device of PGDATA $DDATA"
# (on kind both PVCs are directories of the same node disk, so the device is the same; the mount point and the pod's volume are what is checked)
[ "$LINK" = /var/lib/postgresql/wal/pg_wal ] && kc -n "$NS" get pod wal-new-1 -o json | jq -e '[.spec.volumes[].persistentVolumeClaim.claimName] | index("wal-new-1-wal")' >/dev/null && pass "A: pg_wal is a symlink into /var/lib/postgresql/wal, the mount of the pod's volume wal-new-1-wal" || fail "A: pg_wal is not on its own volume"

step "D: what the database reports about its WAL (young database, chart defaults)"
for p in wal_keep_size max_wal_size min_wal_size archive_mode; do fact "D: $p = $(sql wal-new "show $p")"; done
fact "D: size of pg_wal on the young database = $(kc -n "$NS" exec wal-new-1 -c postgres -- du -sm /var/lib/postgresql/data/pgdata/pg_wal/. 2>/dev/null | cut -f1) MB"
fact "D: WAL files in pg_wal = $(sql wal-new "select count(*) from pg_ls_waldir()")"

step "B: add walStorage to a RUNNING cluster with data"
render wal-run | kc -n "$NS" apply -f - >/dev/null && pass "Cluster wal-run applied (no walStorage)" || die "apply wal-run"
waitfor 120 cluster_ready wal-run && pass "wal-run healthy" || die "wal-run not healthy"
sql wal-run "create table t as select g as id, md5(g::text) as v from generate_series(1,200000) g" >/dev/null
BEFORE=$(sql wal-run "select count(*) from t"); SUM_BEFORE=$(sql wal-run "select md5(string_agg(v, '' order by id)) from t")
start_probe wal-run && pass "B: probe pod running (one query a second through wal-run-rw)" || fail "B: probe pod not running"
sleep 5
UID0=$(kc -n "$NS" get pod wal-run-1 -o jsonpath='{.metadata.uid}')
fact "B: before: $BEFORE rows, pod uid $UID0, wal_keep_size $(sql wal-run 'show wal_keep_size'), pg_wal: $(pg_wal_info wal-run)"
T0=$(date +%s)
OUTB=$(render wal-run --set db.cloudnativepg.walStorage.size=1Gi | kc -n "$NS" apply -f - 2>&1); RCB=$?
echo "$OUTB" | sed 's/^/  | /'
if [ $RCB != 0 ]; then
  fact "B: CNPG REFUSED adding walStorage to a running cluster (rc=$RCB): $(echo "$OUTB" | tr '\n' ' ' | cut -c1-400)"
else
  fact "B: CNPG accepted walStorage on a running cluster"
  for i in $(seq 1 120); do
    U=$(kc -n "$NS" get pod wal-run-1 -o jsonpath='{.metadata.uid}' 2>/dev/null)
    [ -n "$U" ] && [ "$U" != "$UID0" ] && break; sleep 5
  done
  waitfor 180 cluster_ready wal-run && pass "B: wal-run healthy again" || { kc -n "$NS" get cluster wal-run -o yaml | tail -40; fail "B: wal-run not healthy after walStorage"; }
  sleep 10
  fact "B: DOWNTIME while the instance is recreated: $(probe_report wal-run $T0)"
  fact "B: $(( $(date +%s) - T0 )) s until healthy again; pod uid changed: $([ "$(kc -n "$NS" get pod wal-run-1 -o jsonpath='{.metadata.uid}')" != "$UID0" ] && echo yes || echo no); pods: $(kc -n "$NS" get pods -l cnpg.io/cluster=wal-run -o name | tr '\n' ' ')"
  fact "B: PVCs: $(kc -n "$NS" get pvc -l cnpg.io/cluster=wal-run -o name | tr '\n' ' ')"
  AFTER=$(sql wal-run "select count(*) from t"); SUM_AFTER=$(sql wal-run "select md5(string_agg(v, '' order by id)) from t")
  [ "$AFTER" = "$BEFORE" ] && [ "$SUM_AFTER" = "$SUM_BEFORE" ] && pass "B: all $BEFORE rows are there and the data checksum is unchanged" || fail "B: data changed: $AFTER rows (was $BEFORE), checksum equal: $([ "$SUM_AFTER" = "$SUM_BEFORE" ] && echo yes || echo no)"
  read -r LINK DWAL DDATA <<< "$(pg_wal_info wal-run)"
  fact "B: after: pg_wal -> $LINK; device of pg_wal $DWAL; device of PGDATA $DDATA"
  [ "$LINK" = /var/lib/postgresql/wal/pg_wal ] && kc -n "$NS" get pod wal-run-1 -o json | jq -e '[.spec.volumes[].persistentVolumeClaim.claimName] | index("wal-run-1-wal")' >/dev/null && pass "B: pg_wal now lives on the new volume (symlink into the mount of wal-run-1-wal)" || fail "B: pg_wal is not on the new volume"
fi

step "C: walStorage taken away again"
OUTC=$(render wal-run | kc -n "$NS" apply -f - 2>&1); RCC=$?
echo "$OUTC" | sed 's/^/  | /'
if [ $RCC != 0 ]; then fact "C: CNPG REFUSED removing walStorage (rc=$RCC): $(echo "$OUTC" | tr '\n' ' ' | cut -c1-400)"
else fact "C: the apply was accepted (rc=0); walStorage in the Cluster afterwards: $(kc -n "$NS" get cluster wal-run -o jsonpath='{.spec.walStorage}')"; fi
sleep 20
waitfor 60 cluster_ready wal-run && pass "C: wal-run still healthy" || fail "C: wal-run not healthy after the removal attempt"
[ "$(sql wal-run 'select count(*) from t')" = "$BEFORE" ] && pass "C: the rows are still there" || fail "C: rows lost"
fact "C: walStorage in the Cluster spec now: $(kc -n "$NS" get cluster wal-run -o jsonpath='{.spec.walStorage}'); PVCs: $(kc -n "$NS" get pvc -l cnpg.io/cluster=wal-run -o name | tr '\n' ' ')"

step "F: how big event rows are (synthetic rows shaped like Keycloak's event table), and the WAL they write"
BASE=$(sql wal-new "select pg_database_size('keycloak')")
sql wal-new "create table ev (id varchar(36) primary key, client_id varchar(255), details_json varchar(2550), error varchar(255), ip_address varchar(255), realm_id varchar(255), session_id varchar(255), event_time bigint, type varchar(255), user_id varchar(255), details_json_long_value text)" >/dev/null
sql wal-new "create index idx_event_time on ev (realm_id, event_time)" >/dev/null
L0=$(sql wal-new "select pg_current_wal_lsn()")
sql wal-new "insert into ev select gen_random_uuid()::text, 'example-client', '{\"auth_method\":\"openid-connect\",\"auth_type\":\"code\",\"redirect_uri\":\"https://example.com/callback\",\"consent\":\"no_consent_required\",\"code_id\":\"' || gen_random_uuid()::text || '\",\"username\":\"user' || g || '\"}', null, '192.0.2.' || (g % 250), 'example-realm', gen_random_uuid()::text, 1790000000000 + g * 1000, 'LOGIN', gen_random_uuid()::text, null from generate_series(1,200000) g" >/dev/null
WALB=$(sql wal-new "select pg_wal_lsn_diff(pg_current_wal_lsn(), '$L0')")
sql wal-new "checkpoint" >/dev/null
EVB=$(sql wal-new "select pg_total_relation_size('ev')")
fact "F: 200000 synthetic event rows: table plus index $((EVB/1048576)) MB = $((EVB/200000)) bytes a row; the insert wrote $((WALB/1048576)) MB of WAL ($((WALB/200000)) bytes a row)"
fact "F: the database before any event row is $((BASE/1048576)) MB"
for d in 100 1000 10000 100000; do fact "F: $d events a day kept for 730 days = $((EVB/200000*d*730/1048576)) MB (rows and index)"; done

step "E: growing a volume"
fact "E: StorageClasses: $(kc get sc -o json | jq -c '[.items[] | {name: .metadata.name, default: (.metadata.annotations["storageclass.kubernetes.io/is-default-class"] // "false"), allowVolumeExpansion: (.allowVolumeExpansion // false)}]')"
OUTE=$(render wal-new --set db.cloudnativepg.walStorage.size=1Gi --set db.cloudnativepg.storage.size=2Gi | kc -n "$NS" apply -f - 2>&1); RCE=$?
fact "E: raising storage.size 1Gi -> 2Gi on wal-new: rc=$RCE: $(echo "$OUTE" | tr '\n' ' ' | cut -c1-300)"
sleep 20
fact "E: PVC requests afterwards: $(kc -n "$NS" get pvc -l cnpg.io/cluster=wal-new -o json | jq -c '[.items[] | {name: .metadata.name, request: .spec.resources.requests.storage, capacity: .status.capacity.storage}]')"

echo; echo "RESULT fails=$FAILS"
exit $FAILS
