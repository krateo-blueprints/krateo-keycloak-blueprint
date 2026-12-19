#!/usr/bin/env bash
# Kind measurement: what happens to a keycloak-db Cluster created on CloudNativePG 1.30.1 (chart 0.29.1) when the operator is
# upgraded IN PLACE to 1.31.0 (chart 0.30.0), with existing clusters. 1.31.0's release notes: "The default operand image for new
# clusters that don't set an image is now 19.0-system-trixie. Existing clusters keep their current image." and "Upgrading to 1.31.0
# triggers a one-time rolling update of every cluster". This measures it; nothing is asserted about the image except what is recorded.
#
#   ARM=unpinned  imageName "" (the chart default) throughout.
#   ARM=pinned    after the baseline, db.cloudnativepg.imageName is set to the EXACT image string the 1.30.1 operator used
#                 (read from the Cluster's status.image), BEFORE the operator upgrade.
# Stack: cert-manager, CloudNativePG, plugin-barman-cloud (OCI charts), RustFS, a real Keycloak (operator chart + this tree's keycloak chart
# with objectStore enabled). Records image/version/pgDataImageInfo before and after, every phase change, and any major-upgrade job.
# CHECKs after the upgrade: marker rows, ContinuousArchiving True, a NEW base backup completes, Keycloak still serves (discovery + an
# admin token, which writes a session to the database). A refused or failed major upgrade is a finding, not a harness failure: it is recorded.
#
#   ARM=unpinned hack/e2e/cnpg-upgrade.sh   (repo root; needs kind, kubectl, helm, jq, curl, python3, openssl)
# Env: OUT (artifact dir, ./out). Credentials are generated or read in-cluster and never printed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ARM=${ARM:?set ARM=unpinned or ARM=pinned}
NAME=${CLUSTER_NAME:-kc-cnpg-upgrade-$ARM}
CNPG_FROM=${CNPG_FROM:-0.29.1}
CNPG_TO=${CNPG_TO:-0.30.0}
PLUGIN_CHART_VERSION=${PLUGIN_CHART_VERSION:-0.9.0}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.4}
RUSTFS_IMAGE=${RUSTFS_IMAGE:-rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620}
CNPG_CHART=oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  [$ARM] $*"; }
fail() { echo "FAIL  [$ARM] $*"; FAILS=$((FAILS+1)); }
die() { fail "$*"; exit 1; }
NS=keycloak-system
DB=keycloak-db
STORE=$DB-objectstore
OBS_PID=; PF_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$OBS_PID" ] && kill "$OBS_PID" 2>/dev/null
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get cluster,backup,jobs,pods -n "$NS" -o yaml > "$OUT/cluster-objects.yaml" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -250 > "$OUT/events.txt"
    kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=2000 > "$OUT/cnpg-operator.log" 2>&1
    kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=300 > "$OUT/plugin.log" 2>&1
    for p in $(kc -n "$NS" get pods -o name 2>/dev/null | grep "$DB"); do
      kc -n "$NS" logs "$p" --all-containers --tail=200 > "$OUT/$(basename "$p").log" 2>&1
    done
    kc -n "$NS" logs keycloak-0 --tail=200 > "$OUT/keycloak.log" 2>&1
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
prim() { kc -n "$NS" get pod -l "cnpg.io/cluster=$DB,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
sql() { kc -n "$NS" exec "$(prim)" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }

# one line describing the Cluster and its pods, for the timeline and the before/after records
snap() {
  local c p j
  c=$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o json 2>/dev/null | jq -r '[(.status.phase//"?"), ("image="+(.status.image//"?")), ("pgDataImageInfo="+((.status.pgDataImageInfo.image)//"none")), ("ready="+((.status.readyInstances//0)|tostring))]|join(" | ")')
  p=$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o json 2>/dev/null | jq -r '[.items[]|(.metadata.name+"("+.metadata.uid[0:6]+") "+(.status.phase//"?")+" "+([.status.containerStatuses[]?|select(.name=="postgres")|("ready="+(.ready|tostring)+" "+.image)]|join(",")))]|join("; ")')
  j=$(kc -n "$NS" get jobs -o name 2>/dev/null | sed 's#job.batch/##' | tr '\n' ' ')
  echo "$c || $p || jobs: ${j:-none}"
}
observe() { local last="" cur; while :; do cur=$(snap); [ "$cur" != "$last" ] && { echo "TIMELINE $(date -u +%H:%M:%SZ) $cur"; last=$cur; }; sleep 5; done; }
record() {  # record <label>
  local img pods
  echo "EVIDENCE [$ARM] $1: $(snap)"
  echo "EVIDENCE [$ARM] $1: Cluster spec.imageName='$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o jsonpath='{.spec.imageName}')' status.image='$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o jsonpath='{.status.image}')'"
  echo "EVIDENCE [$ARM] $1: status.pgDataImageInfo=$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o json | jq -c '.status.pgDataImageInfo // "absent"')"
  echo "EVIDENCE [$ARM] $1: instance pod postgres images=$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o json | jq -c '[.items[]|{pod:.metadata.name, image:([.spec.containers[]|select(.name=="postgres")|.image][0])}]')"
  echo "EVIDENCE [$ARM] $1: SELECT version() = $(sql 'select version()')"
  echo "EVIDENCE [$ARM] $1: server_version_num = $(sql 'show server_version_num')"
  echo "EVIDENCE [$ARM] $1: operator image = $(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')"
}

step "kind cluster"
echo "start $(now); arm $ARM; kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "cert-manager $CERT_MANAGER_VERSION"
kc apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" > "$WK/cm.log" 2>&1 || { tail "$WK/cm.log"; die "cert-manager apply"; }
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do kc -n cert-manager rollout status deploy/$d --timeout=300s >/dev/null || die "cert-manager $d not Ready"; done
pass "cert-manager $CERT_MANAGER_VERSION Ready"

step "CloudNativePG $CNPG_FROM and plugin chart $PLUGIN_CHART_VERSION (OCI)"
hm install cnpg "$CNPG_CHART" --version "$CNPG_FROM" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_FROM" || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart $CNPG_FROM"; }
hm install plugin-barman-cloud oci://ghcr.io/cloudnative-pg/charts/plugin-barman-cloud --version "$PLUGIN_CHART_VERSION" -n cnpg-system --wait --timeout 8m > "$WK/plugin.log" 2>&1 \
  && pass "plugin-barman-cloud chart $PLUGIN_CHART_VERSION" || { tail -20 "$WK/plugin.log"; die "plugin chart"; }
kc -n cnpg-system wait --for=condition=Available deploy/plugin-barman-cloud --timeout=300s >/dev/null && pass "plugin Deployment Available" || die "plugin not Available"

step "S3-compatible store (RustFS)"
kc create namespace "$NS" >/dev/null
AK=$(openssl rand -hex 8); SK=$(openssl rand -hex 16)
kc -n "$NS" create secret generic store-creds --from-literal=ACCESS_KEY_ID="$AK" --from-literal=ACCESS_SECRET_KEY="$SK" >/dev/null
unset AK SK
cat > "$WK/rustfs.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rustfs
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: rustfs
  template:
    metadata:
      labels:
        app: rustfs
    spec:
      securityContext:
        runAsUser: 0
      containers:
        - name: rustfs
          image: $RUSTFS_IMAGE
          ports:
            - containerPort: 9000
          env:
            - name: RUSTFS_VOLUMES
              value: /data
            - name: RUSTFS_ADDRESS
              value: ":9000"
            - name: RUSTFS_ACCESS_KEY
              valueFrom:
                secretKeyRef:
                  name: store-creds
                  key: ACCESS_KEY_ID
            - name: RUSTFS_SECRET_KEY
              valueFrom:
                secretKeyRef:
                  name: store-creds
                  key: ACCESS_SECRET_KEY
          readinessProbe:
            tcpSocket:
              port: 9000
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: rustfs
  namespace: $NS
spec:
  selector:
    app: rustfs
  ports:
    - port: 9000
      targetPort: 9000
YAML
kc apply -f "$WK/rustfs.yaml" >/dev/null
kc -n "$NS" rollout status deploy/rustfs --timeout=300s >/dev/null && pass "RustFS Ready" || die "RustFS not Ready"

step "Keycloak operator and the keycloak chart (objectStore on, imageName empty)"
stamp() { rm -rf "$2"; cp -r "$1" "$2"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml"; rm -f "$2/Chart.yaml.bak"; }
stamp "$ROOT/helm/keycloak-operator" "$WK/operator"; stamp "$ROOT/helm/keycloak" "$WK/keycloak"
hm install keycloak-operator "$WK/operator" -n "$NS" --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 \
  && pass "keycloak-operator chart" || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "Keycloak operator Ready" || die "Keycloak operator not Ready"
P=db.cloudnativepg.backup.objectStore
# The arm's FULL values live in a file; every later upgrade passes it plus a delta file (never --reuse-values, which masks chart
# defaults: hack/check-reuse-values.py).
cat > "$WK/up-base.yaml" <<YAML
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
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
YAML
UV=(-f "$WK/up-base.yaml")
hm install keycloak "$WK/keycloak" -n "$NS" "${UV[@]}" \
  > "$WK/kc.log" 2>&1 && pass "keycloak chart installed (db.cloudnativepg.imageName is the chart default, empty)" || { tail -20 "$WK/kc.log"; die "keycloak chart"; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "CNPG cluster Ready on $CNPG_FROM" || { kc -n "$NS" get cluster,pods; die "CNPG cluster not Ready"; }
waitfor 36 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { kc -n "$NS" get pods,keycloak; die "Keycloak CR not Ready"; }
waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "ContinuousArchiving True (before)" || fail "not archiving before the upgrade"
backup_done() { kc -n "$NS" get backup -o json | jq -e --arg after "${1:-}" '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed" and ((.status.startedAt//"")>=$after))]|length>0'; }
waitfor 120 backup_done && pass "base backup completed (before)" || { kc -n "$NS" get backup -o wide; die "no completed base backup before the upgrade"; }

step "marker rows and the baseline record"
sql "create table upgrade_marker(id text primary key, at timestamptz default now())" >/dev/null
sql "insert into upgrade_marker(id) values ('before-1'),('before-2')" >/dev/null
record "BEFORE (operator $CNPG_FROM)"
BEFORE_IMG=$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o jsonpath='{.status.image}')
BEFORE_UID=$(kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}')
BEFORE_VER=$(sql 'show server_version_num')
echo "EVIDENCE [$ARM] the image the $CNPG_FROM operator used (Cluster status.image): $BEFORE_IMG"
[ -n "$BEFORE_IMG" ] && pass "baseline image recorded" || die "empty status.image"

# Keycloak: serving, and able to write to the database (an admin token creates a session)
kc_serves() {  # kc_serves <label>
  local port=$((19080 + RANDOM % 400)) code tcode pw
  kc -n "$NS" port-forward pod/keycloak-0 "$port":8080 > "$WK/pf.log" 2>&1 & PF_PID=$!
  waitfor 12 curl -s -o /dev/null "http://127.0.0.1:$port/realms/master" || { fail "$1: port-forward did not come up"; kill $PF_PID 2>/dev/null; return 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/realms/master/.well-known/openid-configuration")
  umask 077
  kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d > "$WK/pw"
  kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d > "$WK/un"
  tcode=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$port/realms/master/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=admin-cli --data-urlencode "username@$WK/un" --data-urlencode "password@$WK/pw")
  rm -f "$WK/pw" "$WK/un"
  kill $PF_PID 2>/dev/null; PF_PID=
  echo "EVIDENCE [$ARM] $1: Keycloak discovery -> $code, admin token -> $tcode"
  [ "$code" = 200 ] && [ "$tcode" = 200 ]
}
kc_serves "before" && pass "Keycloak serves before the upgrade (discovery 200, admin token 200)" || fail "Keycloak does not serve before the upgrade"

if [ "$ARM" = pinned ]; then
  step "pinned arm: db.cloudnativepg.imageName = the 1.30.1 operator's image ($BEFORE_IMG, from the Cluster's status.image)"
  PIN_T=$(date +%s)
  printf 'db:\n  cloudnativepg:\n    imageName: "%s"\n' "$BEFORE_IMG" > "$WK/up-pin.yaml"
  UV+=(-f "$WK/up-pin.yaml")
  hm upgrade keycloak "$WK/keycloak" -n "$NS" "${UV[@]}" > "$WK/kc-pin.log" 2>&1 \
    && pass "keycloak chart upgraded with imageName=$BEFORE_IMG" || { tail -20 "$WK/kc-pin.log"; die "pin upgrade"; }
  sleep 45
  waitfor 60 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "Cluster Ready after pinning" || fail "Cluster not Ready after pinning"
  PIN_UID=$(kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}')
  echo "EVIDENCE [$ARM] after pinning (same image string): primary pod uid $BEFORE_UID -> $PIN_UID ($([ "$BEFORE_UID" = "$PIN_UID" ] && echo 'not restarted' || echo 'RESTARTED'))"
  record "AFTER PINNING (operator $CNPG_FROM)"
  BEFORE_UID=$PIN_UID
fi

step "operator upgrade $CNPG_FROM -> $CNPG_TO (in place, CRDs as the chart does)"
observe & OBS_PID=$!
UP_T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_TO" -n cnpg-system --wait --timeout 8m > "$WK/cnpg-up.log" 2>&1 \
  && pass "operator chart upgraded to $CNPG_TO" || { tail -30 "$WK/cnpg-up.log"; fail "operator chart upgrade to $CNPG_TO"; }
echo "EVIDENCE [$ARM] operator image after the upgrade: $(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')"
kc get crd clusters.postgresql.cnpg.io -o jsonpath='{.metadata.annotations.controller-gen\.kubebuilder\.io/version}{"\n"}' 2>/dev/null | sed 's/^/EVIDENCE CRD generator version: /'

# wait for the Cluster to be stable: healthy, every instance Ready, the snapshot unchanged for 60 s; at most 15 minutes
T0=$(date +%s); STABLE=0; LASTSIG=""
while [ $(( $(date +%s) - T0 )) -lt 900 ]; do
  sig=$(snap)
  if [ "$sig" = "$LASTSIG" ] && kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=1s >/dev/null 2>&1 && [ $(( $(date +%s) - T0 )) -ge 90 ]; then STABLE=$((STABLE+1)); else STABLE=0; fi
  LASTSIG=$sig
  [ $STABLE -ge 12 ] && break
  sleep 5
done
echo "EVIDENCE [$ARM] settled after $(( $(date +%s) - T0 )) s of waiting (stable polls: $STABLE of 12)"
[ $STABLE -ge 12 ] && pass "the Cluster settled after the operator upgrade" || { fail "the Cluster did not settle within 15 minutes"; snap; }
kill "$OBS_PID" 2>/dev/null; OBS_PID=
record "AFTER (operator $CNPG_TO)"

step "what the operator did: major-upgrade evidence"
AFTER_IMG=$(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o jsonpath='{.status.image}')
AFTER_VER=$(sql 'show server_version_num' 2>/dev/null)
AFTER_UID=$(kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}' 2>/dev/null)
echo "EVIDENCE [$ARM] status.image: $BEFORE_IMG -> $AFTER_IMG ($([ "$BEFORE_IMG" = "$AFTER_IMG" ] && echo unchanged || echo CHANGED))"
echo "EVIDENCE [$ARM] server_version_num: $BEFORE_VER -> $AFTER_VER ($([ "${BEFORE_VER%????}" = "${AFTER_VER%????}" ] && echo 'same major' || echo 'MAJOR CHANGED'))"
echo "EVIDENCE [$ARM] primary pod restarted by the operator upgrade: $([ "$BEFORE_UID" = "$AFTER_UID" ] && echo no || echo yes)"
echo "EVIDENCE [$ARM] pgDataImageInfo present after: $(kc -n "$NS" get cluster.postgresql.cnpg.io "$DB" -o json | jq -c '.status.pgDataImageInfo // "absent"')"
echo "EVIDENCE [$ARM] jobs in the namespace: $(kc -n "$NS" get jobs -o name | tr '\n' ' ')"
echo "EVIDENCE [$ARM] pods with a jobRole label: $(kc -n "$NS" get pods -l cnpg.io/jobRole -o name | tr '\n' ' ')"
kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --since-time="$UP_T" > "$OUT/cnpg-operator-after-upgrade.log" 2>&1
grep -i -E 'major|pg_upgrade|image|rolling|upgrad' "$OUT/cnpg-operator-after-upgrade.log" | grep -i -E 'keycloak-db|major|pg_upgrade|image' | head -40 | cut -c1-400 | sed 's/^/OPLOG /'
grep -c -i 'major' "$OUT/cnpg-operator-after-upgrade.log" | sed "s/^/EVIDENCE [$ARM] operator log lines mentioning 'major': /"

step "checks after the upgrade"
ROWS=$(sql "select coalesce(string_agg(id, ',' order by id),'') from upgrade_marker" 2>/dev/null)
echo "EVIDENCE [$ARM] marker rows after: [$ROWS]"
[ "$ROWS" = "before-1,before-2" ] && pass "data intact: the marker rows are present" || fail "marker rows are [$ROWS]"
waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "ContinuousArchiving True after the upgrade" || fail "not archiving after the upgrade"
cat > "$WK/backup.yaml" <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: post-upgrade
  namespace: $NS
spec:
  cluster:
    name: $DB
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
YAML
kc apply -f "$WK/backup.yaml" >/dev/null
post_backup() { kc -n "$NS" get backup post-upgrade -o json | jq -e '.status.phase=="completed"'; }
waitfor 120 post_backup && pass "a NEW base backup completed after the upgrade" || { kc -n "$NS" get backup post-upgrade -o yaml | grep -A12 'status:'; fail "no new base backup after the upgrade"; }
waitfor 60 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready after the upgrade" || fail "Keycloak CR not Ready after the upgrade"
kc_serves "after" && pass "Keycloak serves after the upgrade (discovery 200, admin token 200: a database write)" || fail "Keycloak does not serve after the upgrade"

if [ "$ARM" = unpinned ]; then
step "recovery on the upgraded operator ($CNPG_TO): CONTROL without an image, then the chart with the source's image"
sqlc() { kc -n "$NS" exec "$1-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$2"; }
RC=db.cloudnativepg.recovery
# the chart refuses a recovery without recovery.imageName
printf 'db:\n  cloudnativepg:\n    recovery:\n      enabled: true\n      clusterName: keycloak-db-restored\n' > "$WK/up-noimg.yaml"
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${UV[@]}" -f "$WK/up-noimg.yaml" --dry-run > "$WK/noimg.log" 2>&1
if grep -q 'recovery.imageName is required' "$WK/noimg.log"; then pass "the chart refuses a recovery without recovery.imageName"; else fail "the chart did not refuse a recovery without recovery.imageName"; tail -5 "$WK/noimg.log"; fi

# (a) CONTROL: a raw CNPG manifest, NOT the chart, with NO imageName, created on the 1.31 operator
cat > "$WK/ctl.yaml" <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: keycloak-db-ctl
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
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: $STORE
          serverName: $DB
YAML
kc apply -f "$WK/ctl.yaml" >/dev/null && pass "CONTROL: raw recovery Cluster applied with no imageName (source: the PostgreSQL $BEFORE_VER backup)" || die "control apply"
CT0=$(date +%s)
ctl_cluster() { kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-ctl -o json; }
ctl_bad() { kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db-ctl -o json | jq -e '[.items[]|(.status.initContainerStatuses[]?,.status.containerStatuses[]?)|select((.state.waiting.reason//"")|test("CrashLoopBackOff|Error")) or ((.state.terminated.exitCode//0)!=0) or (.restartCount>0)]|length>0' >/dev/null; }
while [ $(( $(date +%s) - CT0 )) -lt 480 ]; do
  ph=$(ctl_cluster | jq -r '.status.phase // "?"')
  [ "$ph" = "Cluster in healthy state" ] && break
  if ctl_bad && [ $(( $(date +%s) - CT0 )) -ge 90 ]; then break; fi
  sleep 10
done
echo "EVIDENCE [$ARM] CONTROL after $(( $(date +%s) - CT0 )) s: $(ctl_cluster | jq -c '{specImageName:.spec.imageName, statusImage:.status.image, phase:.status.phase, phaseReason:.status.phaseReason, readyInstances:.status.readyInstances, conditions:[.status.conditions[]?|{type,status,reason,message}]}' | cut -c1-900)"
echo "EVIDENCE [$ARM] CONTROL pods: $(kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db-ctl -o json | jq -c '[.items[]|{name:.metadata.name,phase:.status.phase,init:[.status.initContainerStatuses[]?|{n:.name,ready,restarts:.restartCount,state:(.state|keys[0]),reason:(.state[]?.reason),exit:(.state.terminated.exitCode)}],main:[.status.containerStatuses[]?|{n:.name,ready,restarts:.restartCount,state:(.state|keys[0]),reason:(.state[]?.reason)}]}]' | cut -c1-1200)"
echo "EVIDENCE [$ARM] CONTROL jobs: $(kc -n "$NS" get jobs -o name | tr '\n' ' ')"
for p in $(kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db-ctl -o name); do
  kc -n "$NS" logs "$p" --all-containers --prefix --tail=60 > "$OUT/control-$(basename "$p").log" 2>&1
  grep -i -E 'error|fatal|incompatible|not compatible|version|image|major|failed|panic' "$OUT/control-$(basename "$p").log" | tail -25 | cut -c1-400 | sed 's/^/CTLLOG /'
  kc -n "$NS" get "$p" -o jsonpath='{range .status.initContainerStatuses[*]}{.name}{" last="}{.lastState.terminated.reason}{" msg="}{.lastState.terminated.message}{"\n"}{end}' 2>/dev/null | cut -c1-400 | sed 's/^/CTLSTATE /'
done
kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --since=15m 2>/dev/null | grep 'keycloak-db-ctl' | grep -i -E 'error|fail|image|version|recover' | tail -15 | cut -c1-400 | sed 's/^/CTLOP /'
CTL_IMG=$(ctl_cluster | jq -r '.spec.imageName // ""')
case "$CTL_IMG" in *:19*) echo "EVIDENCE [$ARM] CONTROL: the 1.31 operator defaulted the new cluster to PostgreSQL 19 ($CTL_IMG)";; *) echo "NOTE [$ARM] CONTROL: the new cluster's image is '$CTL_IMG'";; esac
CTL_PH=$(ctl_cluster | jq -r '.status.phase // "?"')
echo "EVIDENCE [$ARM] CONTROL outcome: phase '$CTL_PH', image '$CTL_IMG'"
kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db-ctl --wait=true --timeout=300s >/dev/null 2>&1 && pass "CONTROL cluster deleted explicitly" || fail "control cluster not deleted"

# (b) the chart's recovery with recovery.imageName = the source's (18) image
cat > "$WK/up-rec.yaml" <<YAML
db:
  cloudnativepg:
    recovery:
      enabled: true
      clusterName: keycloak-db-restored
      imageName: "$BEFORE_IMG"
YAML
hm upgrade keycloak "$WK/keycloak" -n "$NS" "${UV[@]}" -f "$WK/up-rec.yaml" > "$WK/rec.log" 2>&1 \
  && pass "chart recovery with recovery.imageName=$BEFORE_IMG applied" || { tail -20 "$WK/rec.log"; fail "chart recovery upgrade"; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "the chart's recovery Cluster is Ready on $CNPG_TO" || { kc -n "$NS" get cluster,pods; fail "chart recovery Cluster not Ready"; }
RR=$(sqlc keycloak-db-restored "select coalesce(string_agg(id, ',' order by id),'') from upgrade_marker" 2>/dev/null)
RV=$(sqlc keycloak-db-restored 'show server_version_num' 2>/dev/null)
RI=$(kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.status.image}')
echo "EVIDENCE [$ARM] chart recovery: status.image=$RI server_version_num=$RV rows=[$RR]"
[ "$RI" = "$BEFORE_IMG" ] && [ "$RV" = "$BEFORE_VER" ] && pass "the restored cluster runs the source's image and PostgreSQL version" || fail "restored image/version differ: $RI $RV"
[ "$RR" = "before-1,before-2" ] && pass "restored: the row set is correct" || fail "restored rows are [$RR]"
fi

echo; echo "RESULT arm=$ARM fails=$FAILS $(now)"
exit "$FAILS"
