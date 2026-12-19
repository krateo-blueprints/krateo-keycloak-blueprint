#!/usr/bin/env bash
# RECORD-ONLY measurement: how long can an IDLE Keycloak + CloudNativePG install go without archiving a WAL file? It decides the default of
# db.cloudnativepg.backup.objectStore.alerts.absenceWindow (the stopped alert fires when no "Archived WAL file" line is seen in the window).
# PostgreSQL's archive_timeout (CloudNativePG: 5min) switches the segment only if there was WAL activity since the last switch, so a database
# nobody writes to may archive nothing for longer than the window. This script installs the working tree's operator and keycloak charts
# (object store on, RustFS), waits for Keycloak Ready and the first base backup, then leaves everything IDLE (the script writes nothing; Keycloak
# runs with no logins) for IDLE_MINUTES (default 45) while sampling once a minute. It records every "Archived WAL file" timestamp from the
# sidecar log, the gaps between them, the maximum gap, and what advanced the WAL in between (LSN, commits of the keycloak database, timed
# checkpoints). It asserts nothing about the gaps (EVIDENCE lines only); it fails only when the install does not come up.
#   hack/e2e/idle-archiving.sh   (repo root; needs kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out), IDLE_MINUTES (45).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-idle-e2e}
IDLE_MINUTES=${IDLE_MINUTES:-45}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.29.1}
PLUGIN_CHART_VERSION=${PLUGIN_CHART_VERSION:-0.9.0}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.4}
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

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc -n "$NS" logs $DB-1 -c plugin-barman-cloud --timestamps --tail=-1 > "$OUT/idle-sidecar.log" 2>&1
    kc -n "$NS" logs $DB-1 -c postgres --timestamps --tail=-1 > "$OUT/idle-postgres.log" 2>&1
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
sql() { kc -n "$NS" exec $DB-1 -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -F '|' -c "$1"; }
die() { fail "$*"; exit 1; }
stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }
source "$ROOT/hack/e2e/lib.sh"

step "kind cluster"; stack_kind
step "cert-manager $CERT_MANAGER_VERSION"; stack_certmanager
step "CloudNativePG chart $CNPG_CHART_VERSION"; stack_cnpg
step "barman-cloud plugin Helm chart $PLUGIN_CHART_VERSION"; stack_plugin
step "S3-compatible store (RustFS) and test credentials"; stack_rustfs

step "keycloak-operator and keycloak from the working tree"
stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
cat > "$WK/values.yaml" <<YAML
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
        sidecar:
          checksumsWhenRequired: true
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
YAML
cat > "$WK/op-values.yaml" <<YAML
watchNamespaces: $NS
startupProbe:
  failureThreshold: 60
YAML
hm install keycloak-operator "$WK/operator" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op.log" 2>&1 && pass "keycloak-operator installed" || { tail -20 "$WK/op.log"; die "operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator Ready" || die "operator not Ready"
hm install keycloak "$WK/keycloak" -n "$NS" -f "$WK/values.yaml" > "$WK/kc.log" 2>&1 && pass "keycloak chart installed (objectStore enabled)" || { tail -20 "$WK/kc.log"; die "keycloak chart"; }
cr_ready() { kc -n "$NS" get keycloak keycloak -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1'; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "CNPG cluster Ready" || die "CNPG cluster not Ready"
waitfor 240 cr_ready && pass "Keycloak CR Ready" || { kc -n "$NS" get keycloak,pods; die "Keycloak CR not Ready"; }
bk() { kc -n "$NS" get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 bk && pass "first base backup completed" || die "no base backup"

# settle: Keycloak's first start migrates the schema and writes a lot; the idle period starts after it has gone quiet
step "settle: wait until Keycloak has stopped writing for 3 consecutive minutes (at most 15)"
commits() { sql "select xact_commit from pg_stat_database where datname='keycloak'"; }
quiet=0; prev=$(commits)
for i in $(seq 1 15); do
  sleep 60; cur=$(commits)
  echo "settle $i: keycloak commits +$((cur-prev))"
  [ $((cur-prev)) -lt 120 ] && quiet=$((quiet+1)) || quiet=0
  prev=$cur
  [ $quiet -ge 3 ] && break
done
echo "EVIDENCE settled after $i minute(s) (quiet streak $quiet)"

step "IDLE for $IDLE_MINUTES minutes: nothing is written by this script; sampling once a minute"
T0=$(now)
echo "EVIDENCE idle start $T0"
SAMPLES="$OUT/idle-samples.tsv"
echo "ts	lsn	archived_count	last_archived_wal	last_archived_time	keycloak_commits	checkpoints_timed" > "$SAMPLES"
# checkpoints: pg_stat_checkpointer (PostgreSQL 17+) or pg_stat_bgwriter
CK="select coalesce((select num_timed from pg_stat_checkpointer),0)"
sql "$CK" >/dev/null 2>&1 || CK="select checkpoints_timed from pg_stat_bgwriter"
end=$(( $(date +%s) + IDLE_MINUTES*60 ))
while [ "$(date +%s)" -lt "$end" ]; do
  row=$(sql "select pg_current_wal_lsn(), a.archived_count, coalesce(a.last_archived_wal,'-'), coalesce(to_char(a.last_archived_time at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'),'-'), (select xact_commit from pg_stat_database where datname='keycloak'), ($CK) from pg_stat_archiver a" 2>/dev/null | tr '|' '\t')
  printf '%s\t%s\n' "$(now)" "$row" >> "$SAMPLES"
  sleep 55
done
T1=$(now)
echo "EVIDENCE idle end $T1"

step "RESULT of the measurement"
kc -n "$NS" logs $DB-1 -c plugin-barman-cloud --timestamps --tail=-1 > "$WK/side.log" 2>&1
cp "$WK/side.log" "$OUT/idle-sidecar.log"
grep -F '"msg":"Archived WAL file"' "$WK/side.log" | awk '{print $1}' > "$WK/arch.ts"
echo "EVIDENCE 'Archived WAL file' lines since the pod started: $(wc -l < "$WK/arch.ts")"
python3 - "$WK/arch.ts" "$T0" "$T1" <<'PY'
import sys
from datetime import datetime, timezone
def p(s):
    s = s.rstrip("Z")
    if "." in s:
        a, f = s.split("."); s = a + "." + f[:6]
    return datetime.fromisoformat(s).replace(tzinfo=timezone.utc)
ts = [p(l.strip()) for l in open(sys.argv[1]) if l.strip()]
t0, t1 = p(sys.argv[2]), p(sys.argv[3])
inside = [t for t in ts if t0 <= t <= t1]
print("EVIDENCE archives in the idle window (%s .. %s): %d" % (sys.argv[2], sys.argv[3], len(inside)))
for t in inside:
    print("EVIDENCE   archived at", t.strftime("%H:%M:%S"))
pts = [max([t for t in ts if t < t0] or [t0])] + inside + [t1]
gaps = [(b - a).total_seconds() / 60 for a, b in zip(pts, pts[1:])]
print("EVIDENCE gaps in minutes (last archive before the window, each archive inside it, window end): " + " ".join("%.1f" % g for g in gaps))
print("EVIDENCE MAX GAP %.1f minutes" % max(gaps))
PY
echo "EVIDENCE samples (ts lsn archived_count last_archived_wal last_archived_time keycloak_commits checkpoints_timed):"
sed 's/^/EVIDENCE   /' "$SAMPLES"
echo "EVIDENCE Backups during the run: $(kc -n "$NS" get backup -o json | jq -r '[.items[]|"\(.metadata.name) \(.status.startedAt // "-")"]|join(" | ")')"
echo "EVIDENCE postgres lines that mention archive_timeout or switch in the idle window: $(grep -ciE 'archive_timeout|switch' "$OUT/idle-postgres.log" 2>/dev/null || true)"
[ "$(wc -l < "$WK/arch.ts")" -ge 1 ] && pass "at least one WAL file was archived during the run" || fail "no WAL file was archived during the run"
echo; echo "RESULT fails=$FAILS $(now)"
exit "$FAILS"
