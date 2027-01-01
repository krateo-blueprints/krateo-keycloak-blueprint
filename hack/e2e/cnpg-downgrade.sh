#!/usr/bin/env bash
# Kind measurement: the way BACK of the CloudNativePG operator, 1.31.0 (chart 0.30.0) -> 1.30.1 (chart 0.29.1), with an existing Keycloak
# database that has object-store backups, and then forward again. The way there is measured by cnpg-upgrade.sh.
# Stack: cert-manager, CloudNativePG, plugin-barman-cloud, RustFS, a real Keycloak (the operator chart and this tree's keycloak chart).
#
#   ARM            instances  before the way back                          the chart goes back with
#   naive-one      1          nothing                                      helm upgrade --version, crds.create=false (CRDs stay 1.31.0's)
#   prepared-one   1          operator stopped, ServiceAccounts opened     the same; the CRDs go back in a step of their own
#   naive-two      2          nothing                                      helm upgrade --version (CRDs go back with the chart)
#   prepared-two   2          operator stopped, ServiceAccounts opened     helm rollback
#   charts-one     1          VALUES ONLY, set on 1.30.1 before the update helm upgrade --version, nothing else
#   charts-two     2          the same                                     the same
#   restored-one   1          as charts-one; and a database RESTORED through the chart under 1.31.0 with recovery.serviceAccount
#                             create, which Keycloak then uses; the same way back
#
# The charts-* arms never touch an object or the operator by hand: the way back is the chart version. What they set in the keycloak chart:
#   charts-one/-two  db.cloudnativepg.serviceAccount = existing: the account the database already has, now named in the Cluster
# EXPECTED for restored-one: the chart makes the account before the Cluster (READ: Helm's order), the operator's own RoleBinding of the
#   new Cluster names that account from the start (READ), the restore works and the account stays open; on the way back the restored database is
#   healthy, archives and gets a new backup. CONTROL: a database restored under 1.31.0 WITHOUT a named account gets stuck. Rows b, c, d and g run
#   on the restored database; of row e one restore, from the restored database's own backup.
# EXPECTED there: naming the account restarts nothing (the pod's serviceAccountName is the same, READ) and CNPG accepts it (its rule
#   "self == oldSelf" applies only when the field was set before, READ); 1.31.0 then leaves the account open (validateExistingServiceAccount only
#   reads it, READ) and still mounts its own token; the pods of 1.30.1 get theirs from the open account: one restart on the way back like on the
#   way there, two instances switch over (ASSUMED: seconds).
#
# WHY "prepared". READ in the operator's source: 1.31.0 writes automountServiceAccountToken: false into the ServiceAccount it generates for
# every Cluster and mounts the token through a volume of its own (kube-api-access). 1.30.1 knows neither: it leaves the field as it is
# (UpdateServiceAccount/IsServiceAccountAligned never look at it) and creates pods without that volume. So a pod that 1.30.1 creates for a
# Cluster that 1.31.0 has touched gets NO token, and its instance manager cannot reach the API. Setting the field back to true before
# 1.30.1 replaces the pods is the preparation; the 1.31.0 operator would set it to false again, so it is stopped first.
#
# EXPECTED, written before the first run (READ = operator, plugin or chart source; MEASURED = earlier runs; ASSUMED = neither):
#   a  there: healthy, PostgreSQL 18.6 (MEASURED); one instance not ready about 195 s, 180 of them the smart shutdown (MEASURED/READ)
#   b  the CRDs are chart templates with helm.sh/resource-policy: keep (READ): crds.create=false leaves them as they are, a chart version or a
#      rollback rewrites them in place; no CRD and no object is deleted, every uid stays. One served version, no conversion webhook (READ).
#      Only fields that 1.31.0 introduced disappear (spec.immediateShutdownTimeout), and only once the CRDs go back (READ)
#   c  naive-one: the replaced pod never becomes ready, "serviceaccount/token: no such file", Keycloak stays without a database until
#      the ServiceAccount is opened and the pod is deleted. naive-two: the replica is replaced first and gets stuck the same way, the primary
#      is not touched, Keycloak goes on answering (READ). prepared-one: one restart like the way there. prepared-two: a switchover (ASSUMED: seconds)
#   d  after the way back: markers complete, 18.6, archiving, a new base backup, Keycloak serves and writes (ASSUMED)
#   e  restores under 1.30.1 from backup A (made by 1.30.1) and backup B (made by 1.31.0), each with a target time (ASSUMED: both work,
#      the PostgreSQL version and the plugin are the same)
#   f  a Cluster created under 1.31.0: pinned to 18.6 healthy after the way back; without an image it has 19.0 written into its spec at
#      creation (READ), so 1.30.1 keeps 19.0; whether 1.30.1 runs it is ASSUMED, recorded, not asserted
#   g  forward again: healthy, archiving, backup; 1.31.0 closes the ServiceAccount again (READ)
#   plugin  chart 0.9.0 stays as it is in every direction (it asks for CloudNativePG 1.30 or later: READ)
#
#   ARM=prepared-one hack/e2e/cnpg-downgrade.sh   (repo root; Linux; needs docker, kind, kubectl, helm, jq, curl, python3, openssl)
# Env: OUT (artifact dir, ./out). Credentials are generated or read in-cluster and never printed. Exit status: the number of FAIL lines.
# In the naive arms "stuck for the expected reason" is a PASS: the arm proves the fault and then the repair.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ARM=${ARM:?set ARM, see the table above}
VAL=none; RESTORED=0
case "$ARM" in
  naive-one)    INST=1; PREP=0; BACK=keep;;
  prepared-one) INST=1; PREP=1; BACK=keep;;
  naive-two)    INST=2; PREP=0; BACK=chart;;
  prepared-two) INST=2; PREP=1; BACK=rollback;;
  charts-one)   INST=1; PREP=0; BACK=chart; VAL=before;;
  charts-two)   INST=2; PREP=0; BACK=chart; VAL=before;;
  restored-one) INST=1; PREP=0; BACK=chart; VAL=before; RESTORED=1;;
  *) echo "unknown ARM $ARM"; exit 2;;
esac
NAME=${CLUSTER_NAME:-kc-cnpg-down}
CNPG_OLD=${CNPG_OLD:-0.29.1}; OLD_APP=${OLD_APP:-1.30.1}
CNPG_NEW=${CNPG_NEW:-0.30.0}; NEW_APP=${NEW_APP:-1.31.0}
# shellcheck disable=SC2034  # read by lib.sh
CNPG_CHART_VERSION=$CNPG_OLD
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
ms() { date +%s%3N; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  [$ARM] $*"; }
fail() { echo "FAIL  [$ARM] $*"; FAILS=$((FAILS+1)); }
ev() { echo "MEASURED [$ARM] $*"; }
die() { fail "$*"; exit 1; }
NS=keycloak-system
DB=keycloak-db
STORE=$DB-objectstore
CL=cluster.postgresql.cnpg.io
PROBE=$ROOT/hack/e2e/cnpg-downgrade-probe.py
BG=()

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${BG[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get "$CL",backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io,objectstores.barmancloud.cnpg.io,jobs,pods,serviceaccounts -n "$NS" -o yaml > "$OUT/objects.yaml" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -400 > "$OUT/events.txt"
    kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=2000 > "$OUT/plugin.log" 2>&1
    oplog end
    for p in $(kc -n "$NS" get pods -o name 2>/dev/null); do kc -n "$NS" logs "$p" --all-containers --tail=400 > "$OUT/$(basename "$p").log" 2>&1; done
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# shellcheck source=hack/e2e/lib.sh
source "$ROOT/hack/e2e/lib.sh"

# ---- small readers ------------------------------------------------------------------------------------------------------
prim() { kc -n "$NS" get pod -l "cnpg.io/cluster=${1:-$DB},cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
sqlc() { local p; p=$(prim "$1"); [ -n "$p" ] || return 1; kc -n "$NS" exec "$p" -c postgres -- psql -U postgres -d "$2" -v ON_ERROR_STOP=1 -At -c "$3"; }
sql() { sqlc "$DB" keycloak "$1"; }
mark() { sql "insert into way_back_marker(id) values ('$1')" >/dev/null && echo "marker $1 written $(now)" || fail "marker $1 not written"; }
stamp_t() { sleep 3; sql "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')"; sleep 3; }
rows() { sqlc "$1" keycloak "select coalesce(string_agg(id, ',' order by id collate \"C\"),'') from way_back_marker" 2>/dev/null; }
# The database lists the ids sorted, the script names them in the order they were written (r1 before c1): both sides are compared in one order.
# Nothing is dropped or merged, so a missing, an extra or a doubled row stays a difference, and an unread answer ("") equals nothing.
in_order() { tr ',' '\n' <<<"$1" | LC_ALL=C sort | paste -s -d, -; }
same_rows() { [ -n "$1" ] && [ -n "$2" ] && [ "$(in_order "$1")" = "$(in_order "$2")" ]; } # <rows found> <rows expected>
same_rows a1,b1,c1,r1 a1,b1,r1,c1 && ! same_rows a1,b1,c1 a1,b1,r1,c1 && ! same_rows a1,b1,c1,r1,x1 a1,b1,r1,c1 && ! same_rows a1,b1,c1,r1,r1 a1,b1,r1,c1 \
  && ! same_rows a1,b1,c1,r2 a1,b1,r1,c1 && ! same_rows "" a1,b1,r1,c1 && ! same_rows "" "" \
  && pass "control: rows are compared whatever their order; a missing, an extra, a doubled or another row, or no answer, is a difference" || die "control: the comparison of rows is wrong"
op_image() { kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}'; }
# pods of cluster $1 whose instance manager comes from operator version $2: "<name> <ready of the postgres container>"
pods_from() { kc -n "$NS" get pods -l "cnpg.io/cluster=$1" -o json 2>/dev/null | jq -r --arg v ":$2" '.items[]|select(.metadata.deletionTimestamp==null)|select([.spec.initContainers[]?|select(.name=="bootstrap-controller")|.image|(endswith($v) or contains($v+"@"))]|any)|select(.metadata.labels["cnpg.io/jobRole"]==null)|"\(.metadata.name) \([.status.containerStatuses[]?|select(.name=="postgres")|.ready][0]//false)"'; }
snap() {
  kc -n "$NS" get "$CL" -o json 2>/dev/null | jq -r '[.items[]|"\(.metadata.name): \(.status.phase//"?") ready=\(.status.readyInstances//0) primary=\(.status.currentPrimary//"?")"]|join(" | ")' | tr '\n' ' '
  kc -n "$NS" get pods -l cnpg.io/cluster -o json 2>/dev/null | jq -r '[.items[]|"\(.metadata.name)(\(.metadata.uid[0:6]))\(if .metadata.deletionTimestamp then " terminating" else "" end) \(.metadata.labels["cnpg.io/instanceRole"]//"-") ready=\([.status.containerStatuses[]?|select(.name=="postgres")|.ready][0]//false) from=\([.spec.initContainers[]?|select(.name=="bootstrap-controller")|.image|split("@")[0]|split(":")|last][0]//"-")"]|join("; ")'
}
observe() { local last="" cur; while :; do cur=$(snap); [ "$cur" != "$last" ] && { echo "TIMELINE $(date -u +%H:%M:%SZ) $cur"; last=$cur; }; sleep 3; done; }
# the write Service of the database has a ready address: one line a second in the probe's format
dbwatch() {
  local t out
  while :; do
    t=$(ms)
    if out=$(kc -n "$NS" get endpointslice -l "kubernetes.io/service-name=$DB-rw" -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[0]}' --request-timeout=5s 2>/dev/null); then
      if [ -n "$out" ]; then echo "$t 200 0"; else echo "$t no-address 0"; fi
    else echo "$t unk 0"; fi
    sleep 1
  done >> "$OUT/dbwatch.log"
}
report() { # <label> <from ms> <to ms>: both probes for one window; sets DB_GAP, KC_GAP (longest, s), KC_FAILED, KC_OPEN
  local d k
  d=$(python3 "$PROBE" gaps "$OUT/dbwatch.log" "$2" "$3"); k=$(python3 "$PROBE" gaps "$OUT/token.log" "$2" "$3")
  ev "WINDOW $1 ($(( ($3 - $2) / 1000 )) s) database without a ready primary: $d"
  ev "WINDOW $1 ($(( ($3 - $2) / 1000 )) s) Keycloak token request: $k"
  DB_GAP=$(sed 's/.*longest_s=\([0-9]*\).*/\1/' <<<"$d"); KC_GAP=$(sed 's/.*longest_s=\([0-9]*\).*/\1/' <<<"$k")
  KC_FAILED=$(sed 's/.* failed=\([0-9]*\).*/\1/' <<<"$k"); KC_OPEN=$(sed 's/.*still_failing=\([a-z]*\).*/\1/' <<<"$k")
}
# the cluster runs <instances> ready instances of operator <version>, is Ready, and stayed so for 60 s
settled() { # <cluster> <version> <instances> <timeout s>
  local t0 ok=0 list; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$4" ]; do
    list=$(pods_from "$1" "$2")
    if [ "$(grep -c ' true$' <<<"$list")" = "$3" ] && [ "$(kc -n "$NS" get "$CL" "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Cluster in healthy state" ]; then ok=$((ok+1)); else ok=0; fi
    [ $ok -ge 12 ] && return 0
    sleep 5
  done
  return 1
}
clusters() { kc -n "$NS" get "$CL" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; }
sa_state() { for c in $(clusters); do echo "$c=$(kc -n "$NS" get sa "$c" -o jsonpath='{.automountServiceAccountToken}' | sed 's/^$/unset/')"; done | tr '\n' ' '; }
open_sa() { for c in $(clusters); do kc -n "$NS" patch sa "$c" --type merge -p '{"automountServiceAccountToken":true}' >/dev/null || fail "ServiceAccount $c not patched"; done; }
# the operator's log since the last call, kept; the instrument is checked: the log must not be empty
OPLOG_SINCE=$(now)
oplog() { kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --since-time="$OPLOG_SINCE" > "$OUT/operator-$1.log" 2>/dev/null; }
oplog_check() { # <label>
  local f=$OUT/operator-$1.log n
  oplog "$1"; n=$(wc -l < "$f")
  [ "$n" -gt 5 ] || { fail "$1: the operator log is empty ($n lines), nothing can be said about errors"; return; }
  ev "$1: operator log lines $n, of them errors $(grep -c '"level":"error"' "$f"); distinct errors:"
  jq -rR 'fromjson?|select(.level=="error")|"\(.controller//"-") | \(.msg) | \((.error//"")|tostring|gsub("[0-9]{4,}";"N"))"' "$f" | cut -c1-330 | sort | uniq -c | sort -rn | head -15 | sed "s/^/OPLOG [$1] /"
  if grep -q -i -E 'unknown field|strict decoding|conversion webhook|no kind .* is registered|no matches for kind' "$f"; then
    fail "$1: the operator reports unknown fields, a conversion or an unknown kind"; grep -i -E 'unknown field|strict decoding|conversion webhook|no kind .* is registered|no matches for kind' "$f" | head -5 | cut -c1-400
  else pass "$1: no unknown-field, conversion or unknown-kind error in the operator's log"; fi
  ev "$1: lines about a webhook that could not be called: $(grep -c -i 'failed calling webhook' "$f")"
}
# field paths of the objects, to see which ones disappear
fields() { # <label>
  local k n
  for k in "$CL" backups.postgresql.cnpg.io scheduledbackups.postgresql.cnpg.io objectstores.barmancloud.cnpg.io; do
    for n in $(kc -n "$NS" get "$k" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
      kc -n "$NS" get "$k" "$n" -o json | jq -r --arg p "${k%%.*}/$n" '{spec,status}|paths(type!="object" and type!="array")|map(if type=="number" then "[]" else tostring end)|join(".")|$p+" "+.'
    done
  done | sort -u > "$OUT/fields-$1.txt"
}
fields_diff() { # <from label> <to label>
  ev "fields $1 -> $2: GONE: $(comm -23 "$OUT/fields-$1.txt" "$OUT/fields-$2.txt" | grep -v ' status.conditions' | awk '{print $1":"$2}' | head -40 | tr '\n' ' ')"
  ev "fields $1 -> $2: NEW:  $(comm -13 "$OUT/fields-$1.txt" "$OUT/fields-$2.txt" | grep -v ' status.conditions' | awk '{print $1":"$2}' | head -40 | tr '\n' ' ')"
}
objects() { kc -n "$NS" get "$CL",backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io,objectstores.barmancloud.cnpg.io,pvc -o json | jq -r '.items[]|"\(.kind)/\(.metadata.name) \(.metadata.uid)"' | sort; }
objects_kept() { # <label>: everything of the last list is still there, with its uid
  local lost
  objects > "$WK/objects.now"; lost=$(comm -23 "$WK/objects.last" "$WK/objects.now")
  [ -s "$WK/objects.last" ] && [ -z "$lost" ] && pass "$1: all $(wc -l < "$WK/objects.last") objects (Cluster, Backup, ScheduledBackup, ObjectStore, volume claims) are still there with their uid" || fail "$1: lost or recreated: $lost"
  cp "$WK/objects.now" "$WK/objects.last"
}
# A restored cluster leaves in two steps: the Cluster goes at once, its pods and volume claims only once the database has stopped. A list taken in
# between holds a claim that is about to go and that objects_kept would rightly call lost. So: wait for the pods, jobs and claims as well.
DROP_TRIES=${DROP_TRIES:-120}
belongs() { kc -n "$NS" get pods,jobs,pvc -l "cnpg.io/cluster=$1" -o json; }
drop() { # <cluster>: delete a cluster this script made and wait until nothing of it is left
  local uid all left='' owned i t0
  t0=$(ms); [ "$1" != "$DB" ] && [ "$1" != "${MAIN:-$DB}" ] || { fail "drop: $1 is not a throwaway cluster"; return 1; }
  uid=$(kc -n "$NS" get "$CL" "$1" -o jsonpath='{.metadata.uid}'); all=$(belongs "$1")
  owned=$(jq --arg u "$uid" '[.items[]|select(.kind=="PersistentVolumeClaim" and any(.metadata.ownerReferences[]?; .kind=="Cluster" and .uid==$u))]|length' <<<"$all")
  [ -n "$uid" ] && [ "${owned:-0}" -gt 0 ] || { fail "$1: no volume claim owned by this cluster found, so its going can't be seen"; return 1; }
  kc -n "$NS" delete "$CL" "$1" --wait=true --timeout=300s >/dev/null 2>&1 || { fail "$1: the Cluster could not be deleted"; return 1; }
  for i in $(seq 1 "$DROP_TRIES"); do
    # an answer that can't be read is not "gone"
    if all=$(belongs "$1") && left=$(jq -er '[.items[]|"\(.kind)/\(.metadata.name) deletion=\(.metadata.deletionTimestamp//"none")"]|join(", ")' <<<"$all"); then
      [ "$i" = 1 ] && ev "$1: right after the Cluster is gone: ${left:-nothing left}"
      [ -z "$left" ] && { pass "$1: the Cluster, its pods, jobs and $owned volume claim(s) are gone after $(( ($(ms) - t0) / 1000 )) s"; return 0; }
    else left="no readable answer"; fi
    sleep 5
  done
  fail "$1: still there after the Cluster was deleted: $left"; return 1
}
crd_uids() { kc get crd -o json | jq -r '.items[]|select(.spec.group|test("cnpg.io$"))|"\(.metadata.name) \(.metadata.uid)"' | sort; }
crd_is_new() { kc get crd clusters.postgresql.cnpg.io -o json | jq -e '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties|has("immediateShutdownTimeout")' >/dev/null; }
# An upgrade WITHOUT any value keeps the values of the release before it (Helm 3, pkg/action/upgrade.go, reuseValues, last branch), so after one
# upgrade with crds.create=false the CRDs stay out of every later one, silently. That is why each upgrade here says --reset-values.
crds_kept() { # <label> <new|old> [without]: no CRD was removed or recreated, the schema is the one of that version, the release has the CRDs (or not)
  local was=old n; crd_is_new && was=new
  n=$(hm -n cnpg-system get manifest cnpg | grep -c '^kind: CustomResourceDefinition')
  crd_uids > "$WK/crds.now"
  ev "$1: CRDs $(wc -l < "$WK/crds.now"), schema of the Cluster CRD: $was; in the release's manifest: $n"
  if [ "${3:-with}" = without ]; then [ "$n" = 0 ] && pass "$1: the release leaves the CRDs out" || fail "$1: the release has $n CRDs, expected none"
  else [ "$n" -gt 0 ] && pass "$1: the release itself has the CRDs ($n)" || fail "$1: the release has no CRDs, so the schema says nothing about this step"; fi
  [ -s "$WK/crds.last" ] && diff "$WK/crds.last" "$WK/crds.now" >/dev/null && pass "$1: every CRD kept its uid (none removed, none recreated)" || fail "$1: the set of CRDs changed: $(diff "$WK/crds.last" "$WK/crds.now")"
  [ "$was" = "$2" ] && pass "$1: the CRDs are the $2 ones, as expected" || fail "$1: the CRDs are the $was ones, expected the $2 ones"
}
plugin_state() { kc -n cnpg-system get deploy plugin-barman-cloud -o json | jq -r '"\(.metadata.uid) generation=\(.metadata.generation) \(.spec.template.spec.containers[0].image) ready=\(.status.readyReplicas//0)"'; }
plugin_same() { local n; n=$(plugin_state); [ "$n" = "$PLUGIN0" ] && pass "$1: the barman plugin is untouched and ready ($n)" || fail "$1: the barman plugin changed: $PLUGIN0 -> $n"; }
backup() { # <name>: a base backup through the plugin; prints nothing but PASS/FAIL, the id is read with backup_id
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  cluster:\n    name: %s\n  method: plugin\n  pluginConfiguration:\n    name: barman-cloud.cloudnative-pg.io\n' "$1" "$NS" "$DB" > "$WK/$1.yaml"
  kc apply -f "$WK/$1.yaml" >/dev/null
  bk_done() { [ "$(kc -n "$NS" get backups.postgresql.cnpg.io "$1" -o jsonpath='{.status.phase}')" = completed ]; }
  if waitfor 120 bk_done "$1"; then pass "base backup $1 completed under operator $(op_image | sed 's/@.*//;s/.*://'), id $(backup_id "$1")"
  else fail "base backup $1 did not complete: $(kc -n "$NS" get backups.postgresql.cnpg.io "$1" -o json | jq -c '{phase:.status.phase,error:.status.error}')"; fi
}
backup_id() { kc -n "$NS" get backups.postgresql.cnpg.io "$1" -o jsonpath='{.status.backupId}'; }
switch_wal() { # <label>: the segment that holds the last row is archived
  local w; w=$(sql "select pg_walfile_name(pg_current_wal_lsn())"); sql "select pg_switch_wal()" >/dev/null
  arch() { local last; last=$(sql "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$w" || "$last" == "$w" ]]; }
  waitfor 60 arch && pass "$1: WAL segment $w archived" || fail "$1: WAL segment $w not archived"
}
archiving() { waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving "$CL/$DB" --timeout=5s && pass "$1: ContinuousArchiving True" || fail "$1: not archiving"; }
markers() { local r; r=$(rows "$DB"); same_rows "$r" "$2" && pass "$1: markers complete [$r]" || fail "$1: markers are [$r], expected [$2]"; }
version_is() { local v; v=$(sql 'show server_version'); case "$v" in 18.6*) pass "$1: PostgreSQL $v";; *) fail "$1: PostgreSQL is '$v', expected 18.6";; esac; }
kc_write() { # <label>: Keycloak answers and writes a user that is then found in the database
  local tok code n u=$1-user
  tok=$(curl -s -m 20 "$KURL/realms/master/protocol/openid-connect/token" -d grant_type=password -d client_id=admin-cli --data-urlencode "username@$WK/un" --data-urlencode "password@$WK/pw" | jq -r '.access_token // empty')
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" | curl -s -m 20 -K - -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "{\"username\":\"$u\"}" "$KURL/admin/realms/master/users"); unset tok
  n=$(sql "select count(*) from user_entity where username='$u'")
  [ "$code" = 201 ] && [ "$n" = 1 ] && pass "$1: Keycloak serves and writes (user created, found in the database)" || fail "$1: Keycloak: create user -> $code, rows in the database: $n"
}

# ---- the stack on the old operator ----------------------------------------------------------------------------------------
echo "ARM $ARM: instances=$INST prepared=$PREP way=$BACK; $OLD_APP (chart $CNPG_OLD) -> $NEW_APP (chart $CNPG_NEW) -> back -> forward"
step "kind, cert-manager, CloudNativePG $OLD_APP, barman plugin, object store"
stack_kind; stack_certmanager; stack_cnpg; stack_plugin; stack_rustfs
crd_uids > "$WK/crds.last"; PLUGIN0=$(plugin_state); ev "barman plugin at the start: $PLUGIN0"
crd_is_new && die "control: the check of the CRD version sees 1.31.0's schema on a fresh $OLD_APP" || pass "control: the check of the CRD version tells the old schema"

step "Keycloak operator and the keycloak chart (objectStore on, $INST database instance(s))"
stamp() { rm -rf "$2"; cp -r "$1" "$2"; sed -i "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml"; }
stamp "$ROOT/helm/keycloak-operator" "$WK/operator"; stamp "$ROOT/helm/keycloak" "$WK/keycloak"
hm install keycloak-operator "$WK/operator" -n "$NS" --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "Keycloak operator not Ready"
cat > "$WK/base.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    instances: $INST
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
hm install keycloak "$WK/keycloak" -n "$NS" -f "$WK/base.yaml" > "$WK/kc.log" 2>&1 || { tail -20 "$WK/kc.log"; die "keycloak chart"; }
settled "$DB" "$OLD_APP" "$INST" 900 && pass "database healthy on $OLD_APP with $INST instance(s)" || { snap; die "database not healthy on $OLD_APP"; }
waitfor 60 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak Ready" || die "Keycloak not Ready"
IMG=$(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.status.image}'); [ -n "$IMG" ] || die "empty status.image"
P0=$(kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}')
printf 'db:\n  cloudnativepg:\n    imageName: "%s"\n' "$IMG" > "$WK/pin.yaml"
hm upgrade keycloak "$WK/keycloak" -n "$NS" -f "$WK/base.yaml" -f "$WK/pin.yaml" > "$WK/kc-pin.log" 2>&1 || { tail -20 "$WK/kc-pin.log"; die "pinning the image"; }
sleep 30; [ "$(kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}')" = "$P0" ] && pass "imageName pinned to $IMG, nothing restarted" || fail "pinning the image restarted the primary"
archiving "a, before"
ev "ServiceAccount token setting on $OLD_APP: $(sa_state)"

SA=$DB
values_only() { # <values file>: the keycloak chart with one more values file
  hm upgrade keycloak "$WK/keycloak" -n "$NS" -f "$WK/base.yaml" -f "$WK/pin.yaml" -f "$1" > "$WK/sa.log" 2>&1 || { tail -20 "$WK/sa.log"; fail "the keycloak chart refused the ServiceAccount values"; }
}
sa_open() { local v; v=$(kc -n "$NS" get sa "$SA" -o jsonpath='{.automountServiceAccountToken}') || return 1; [ "$v" != false ]; }

step "the probes: a token request every second through a NodePort, from outside the cluster's pods"
kc -n "$NS" get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"probe-nodeport",namespace:.metadata.namespace},spec:{type:"NodePort",selector:.spec.selector,ports:[{port:8080,targetPort:8080,nodePort:30080}]}}' | kc apply -f - >/dev/null || die "NodePort"
KURL="http://$(kc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'):30080"
TURL=$KURL/realms/master/protocol/openid-connect/token
( umask 077; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d > "$WK/pw"; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d > "$WK/un"; echo wrong > "$WK/nopw" )
tok_ok() { [ "$(python3 "$PROBE" once "$TURL" "$WK/un" "$WK/pw")" = 200 ]; }
waitfor 24 tok_ok || die "Keycloak gives no token through the NodePort"
# The status alone (400 or 401, by Keycloak's version) could also be a malformed request: the same request must work with the right password and
# be refused with OAuth's own word for wrong credentials.
C1=$(python3 "$PROBE" why "$TURL" "$WK/un" "$WK/pw"); C=$(python3 "$PROBE" why "$TURL" "$WK/un" "$WK/nopw"); C2=$(python3 "$PROBE" why "$TURL" "$WK/un" "$WK/pw")
[ "$C1" = "200 -" ] && [ "$C2" = "200 -" ] && { [ "$C" = "400 invalid_grant" ] || [ "$C" = "401 invalid_grant" ]; } && pass "control: a wrong password is refused for that reason ($C), the same request with the right one before and after: $C1, $C2" || fail "control: right password $C1, wrong password $C, right password $C2"
: > "$OUT/token.log"; : > "$OUT/dbwatch.log"
python3 "$PROBE" loop "$TURL" "$WK/un" "$WK/pw" "$OUT/token.log" & BG+=($!)
dbwatch & WATCH=$!; BG+=("$WATCH")
observe & BG+=($!)
T=$(ms); sleep 60; report "quiet minute" "$T" "$(ms)"
[ "$KC_FAILED" = 0 ] && [ "$DB_GAP" = 0 ] && pass "control: a quiet minute without a failure" || fail "control: failures in a quiet minute"

step "a. markers and base backup A on $OLD_APP"
sql "create table way_back_marker(id text primary key, at timestamptz default now())" >/dev/null
mark a1; backup backup-a; mark a2; T1=$(stamp_t); mark a3; switch_wal "a, after backup A"
kc_write before
fields old-start; objects > "$WK/objects.last"

if [ "$VAL" = before ]; then
  step "values, before the update: serviceAccount: existing"
  printf 'db:\n  cloudnativepg:\n    serviceAccount: existing\n' > "$WK/sa.yaml"
  U0=$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o jsonpath='{.items[*].metadata.uid}'); T=$(ms)
  values_only "$WK/sa.yaml"; sleep 90; report "naming the ServiceAccount" "$T" "$(ms)"
  [ "$(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.spec.serviceAccountName}')" = "$DB" ] && pass "values: the existing Cluster accepted spec.serviceAccountName" || fail "values: spec.serviceAccountName is not set"
  [ "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o jsonpath='{.items[*].metadata.uid}')" = "$U0" ] && [ "$KC_FAILED" = 0 ] && pass "values: no database pod restarted, no failed request" || fail "values: a restart or $KC_FAILED failed requests"
  sa_open && pass "values: the ServiceAccount is open" || fail "values: the ServiceAccount is closed or missing"
fi

step "a. the way there: $OLD_APP -> $NEW_APP (chart $CNPG_NEW, CRDs with the chart)"
OPLOG_SINCE=$(now); T=$(ms)
hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_NEW" --reset-values -n cnpg-system --wait --timeout 8m > "$WK/up.log" 2>&1 && pass "operator chart $CNPG_NEW" || { tail -20 "$WK/up.log"; die "operator upgrade"; }
settled "$DB" "$NEW_APP" "$INST" 1200 && pass "a: database healthy, every instance from $NEW_APP" || { snap; die "database not healthy on $NEW_APP"; }
report "there $OLD_APP -> $NEW_APP" "$T" "$(ms)"
if [ "$INST" = 1 ]; then [ "$KC_FAILED" -gt 0 ] && [ "$DB_GAP" -ge 5 ] && pass "control: the probes see the restart of a one-instance database (database $DB_GAP s, Keycloak $KC_GAP s)" || fail "control: the probes saw no gap although the only instance was replaced"; fi
crds_kept "a, there" new; objects_kept "a, there"; plugin_same "a, there"; oplog_check there
version_is a; archiving "a, after"
S=$(sa_state); ev "ServiceAccount token setting on $NEW_APP: $S"
if [ "$VAL" = before ]; then sa_open && pass "a: $NEW_APP left the named ServiceAccount open (as READ)" || fail "a: $NEW_APP closed the named ServiceAccount: the reading of the source is wrong"
else [ "$(kc -n "$NS" get sa "$DB" -o jsonpath='{.automountServiceAccountToken}')" = false ] && pass "$NEW_APP wrote automountServiceAccountToken: false (as READ)" || fail "$NEW_APP did not write automountServiceAccountToken: false: the reading of the source is wrong"; fi
mark b1; T2=$(stamp_t); mark b2; backup backup-b; mark b3; T3=$(stamp_t); mark b4; switch_wal "a, after backup B"
ALL=a1,a2,a3,b1,b2,b3,b4; SCHEDULE=$STORE
markers "a, on $NEW_APP" "$ALL"

FCL=""
if [ "$INST" = 1 ] && [ "$VAL" = none ]; then
  step "f. two databases created under $NEW_APP: pinned to 18.6, and without an image"
  for c in born-pinned born-default; do
    { printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  instances: 1\n' "$c" "$NS"
      [ $c = born-pinned ] && printf '  imageName: "%s"\n' "$IMG"
      printf '  storage:\n    size: 1Gi\n'; } > "$WK/$c.yaml"
    kc apply -f "$WK/$c.yaml" >/dev/null || fail "f: $c not accepted"
    settled "$c" "$NEW_APP" 1 600 && pass "f: $c healthy on $NEW_APP" || fail "f: $c not healthy on $NEW_APP"
    sqlc $c app "create table born_marker(id text); insert into born_marker values ('x')" >/dev/null
    ev "f: $c on $NEW_APP: spec.imageName=$(kc -n "$NS" get "$CL" $c -o jsonpath='{.spec.imageName}') version=$(sqlc $c postgres 'show server_version') smartShutdownTimeout=$(kc -n "$NS" get "$CL" $c -o jsonpath='{.spec.smartShutdownTimeout}')"
  done
  FCL="born-pinned born-default"
fi
if [ "$RESTORED" = 1 ]; then
  step "restored: a database restored under $NEW_APP through the chart, with its own ServiceAccount; and one without (control)"
  SA=$DB-restored
  cat > "$WK/sa.yaml" <<YAML
db:
  cloudnativepg:
    serviceAccount: existing
    serve: recovery
    recovery:
      enabled: true
      clusterName: $DB-restored
      imageName: "$IMG"
      archive:
        enabled: true
      serviceAccount: create
YAML
  values_only "$WK/sa.yaml"
  cat > "$WK/plain.yaml" <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: restored-plain
  namespace: $NS
spec:
  instances: 1
  imageName: "$IMG"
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
  kc apply -f "$WK/plain.yaml" >/dev/null || fail "restored: the control is not accepted"
  settled "$DB-restored" "$NEW_APP" 1 900 && pass "restored: healthy on $NEW_APP with an account the chart made in the same release" || { snap; die "restored: not healthy on $NEW_APP"; }
  settled restored-plain "$NEW_APP" 1 600 && pass "restored: the control without a named account is healthy on $NEW_APP" || fail "restored: the control is not healthy on $NEW_APP"
  MAIN=$DB; DB=$DB-restored; SCHEDULE=$DB-objectstore
  markers restored "$ALL"
  S=$(kc -n "$NS" get rolebinding "$DB" -o jsonpath='{.subjects[*].name}'); P=$(kc -n "$NS" get rolebinding "$DB-barman-cloud" -o jsonpath='{.subjects[*].name}')
  [ "$S" = "$SA" ] && [ "$P" = "$SA" ] && pass "restored: the operator's and the plugin's RoleBinding name $SA" || fail "restored: RoleBinding subjects: operator '$S', plugin '$P'"
  sa_open && pass "restored: $NEW_APP leaves $SA open" || fail "restored: $SA is closed or missing"
  [ "$(kc -n "$NS" get sa restored-plain -o jsonpath='{.automountServiceAccountToken}')" = false ] && pass "restored: control: the generated account is closed" || fail "restored: control: the generated account is open"
  archiving restored
  own_first() { [ "$(kc -n "$NS" get backups.postgresql.cnpg.io -o json | jq --arg c "$DB" '[.items[]|select(.spec.cluster.name==$c and .status.phase=="completed")]|length')" -gt 0 ]; }
  waitfor 60 own_first && pass "restored: its first full backup completed" || ev "restored: no first full backup from the schedule after 5 minutes"
  waitfor 120 tok_ok; waitfor 36 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s; kc_write restored
  kill "$WATCH" 2>/dev/null; : > "$OUT/dbwatch.log"; dbwatch & WATCH=$!; BG+=("$WATCH")
  T=$(ms); sleep 60; report "quiet minute on the restored database" "$T" "$(ms)"
  [ "$KC_FAILED" = 0 ] && [ "$DB_GAP" = 0 ] && pass "control: a quiet minute on the restored database" || fail "control: failures in a quiet minute on the restored database"
  mark r1; ALL=$ALL,r1
fi
fields new; objects > "$WK/objects.last"
ev "smartShutdownTimeout stored in the main database's spec: $(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.spec.smartShutdownTimeout}')"

# ---- the way back ---------------------------------------------------------------------------------------------------------
back() {
  case "$BACK" in
    keep)     hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_OLD" --set crds.create=false -n cnpg-system --wait --timeout 8m;;
    chart)    hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_OLD" --reset-values -n cnpg-system --wait --timeout 8m;;
    rollback) hm rollback cnpg 1 -n cnpg-system --wait --timeout 8m;;
  esac
}
step "b/c. the way back: $NEW_APP -> $OLD_APP ($BACK, prepared=$PREP)"
OPLOG_SINCE=$(now); T=$(ms)
if [ "$PREP" = 1 ]; then
  kc -n cnpg-system scale deploy/cnpg-cloudnative-pg --replicas=0 >/dev/null
  op_gone() { [ -z "$(kc -n cnpg-system get pods -l app.kubernetes.io/name=cloudnative-pg -o name)" ]; }
  waitfor 24 op_gone && pass "preparation: the $NEW_APP operator is stopped" || die "the operator did not stop"
  open_sa; ev "preparation: ServiceAccounts now: $(sa_state)"
fi
back > "$WK/back.log" 2>&1 && pass "the operator chart went back ($BACK)" || { tail -20 "$WK/back.log"; fail "the operator chart did not go back ($BACK)"; }
case "$(op_image)" in *":$OLD_APP"*) pass "the operator is $OLD_APP again";; *) die "the operator is $(op_image)";; esac
[ "$(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.status.readyReplicas}')" = 1 ] && pass "one ready operator pod" || die "no ready operator pod after the way back"
if [ "$BACK" = keep ]; then crds_kept "b, chart back with crds.create=false" new without; else crds_kept "b, chart back ($BACK)" old; fi
objects_kept "b, chart back"

# stuck: a pod made by the old operator that is not ready and says it has no token
NOTOKEN='serviceaccount/token: no such file|unable to load in-cluster config|no configuration has been provided'
stuck_pods() { # <cluster>
  local p ct
  pods_from "$1" "$OLD_APP" | awk '$2=="false"{print $1}' | while read -r p; do
    for ct in $(kc -n "$NS" get pod "$p" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}'); do
      kc -n "$NS" logs "$p" -c "$ct" --prefix --tail=100; kc -n "$NS" logs "$p" -c "$ct" --prefix --previous --tail=100
    done > "$OUT/stuck-$p.log" 2>/dev/null
    grep -q -E "$NOTOKEN" "$OUT/stuck-$p.log" && echo "$p"
  done
}
OUTCOME=timeout; T0=$(date +%s)
while [ $(( $(date +%s) - T0 )) -lt 1200 ]; do
  [ -n "$(stuck_pods "$DB")" ] && { OUTCOME=stuck; break; }
  [ "$(pods_from "$DB" "$OLD_APP" | grep -c ' true$')" = "$INST" ] && settled "$DB" "$OLD_APP" "$INST" 90 && { OUTCOME=healthy; break; }
  sleep 5
done
ev "outcome of the way back after $(( $(date +%s) - T0 )) s: $OUTCOME"
if [ "$PREP" = 1 ] || [ "$VAL" != none ]; then
  [ $OUTCOME = healthy ] && pass "b: with the preparation the database is healthy on $OLD_APP" || { snap; fail "b: with the preparation the database is $OUTCOME"; }
  report "back $NEW_APP -> $OLD_APP, prepared" "$T" "$(ms)"
  if [ "$VAL" != none ]; then
    [ "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o json | jq --arg s "$SA" '[.items[]|select(.spec.serviceAccountName==$s and ([.spec.volumes[]|select(.name|startswith("kube-api-access-"))]|length)==1)]|length')" = "$INST" ] && pass "b: every pod of $OLD_APP got its token from the open ServiceAccount $SA; nothing but the chart version was changed" || fail "b: not every pod has the token volume of the open ServiceAccount $SA"
  fi
  [ "$KC_OPEN" = no ] && pass "c: Keycloak answers again (longest gap $KC_GAP s, database $DB_GAP s)" || fail "c: Keycloak still fails after the way back"
else
  if [ $OUTCOME = stuck ]; then
    SP=$(stuck_pods "$DB" | head -1)
    pass "b: WITHOUT the preparation the pod $SP that $OLD_APP created is stuck, for the expected reason: $(grep -m1 -E "$NOTOKEN" "$OUT/stuck-$SP.log" | cut -c1-420)"
    [ "$(kc -n "$NS" get sa "$DB" -o jsonpath='{.automountServiceAccountToken}')" = false ] && [ "$(kc -n "$NS" get pod "$SP" -o json | jq '[.spec.volumes[]|select(.name|startswith("kube-api-access"))]|length')" = 0 ] && pass "b: the cause: the ServiceAccount is still closed and the pod has no token volume" || fail "b: the ServiceAccount is open or the pod has a token volume: another cause"
    ev "ServiceAccounts: $(sa_state); the pod's own setting: '$(kc -n "$NS" get pod "$SP" -o jsonpath='{.spec.automountServiceAccountToken}')', token volumes: $(kc -n "$NS" get pod "$SP" -o json | jq '[.spec.volumes[]|select(.name|startswith("kube-api-access"))]|length')"
    sleep 180
    [ -n "$(pods_from "$DB" "$OLD_APP" | grep ' false$')" ] && pass "b: it does not recover by itself (180 s later still not ready)" || fail "b: the pod recovered by itself"
    report "back $NEW_APP -> $OLD_APP, not prepared, before the repair" "$T" "$(ms)"
    if [ "$INST" = 1 ]; then [ "$KC_OPEN" = yes ] && pass "c: one instance: Keycloak is without a database and does not answer" || fail "c: Keycloak answers although the only instance is stuck"
    else [ "$KC_OPEN" = no ] && pass "c: two instances: the old primary goes on, Keycloak answers (failed requests so far: $KC_FAILED)" || fail "c: Keycloak does not answer although the primary was not replaced"; fi
  else snap; fail "b: expected a pod without a token, the outcome is $OUTCOME: the reading of the source is wrong"; fi
  step "c. the repair: open the ServiceAccounts, delete the stuck pods"
  TR=$(ms); open_sa
  for c in $DB $FCL; do for p in $(pods_from "$c" "$OLD_APP" | awk '$2=="false"{print $1}'); do echo "deleting $p"; kc -n "$NS" delete pod "$p" --wait=false >/dev/null; done; done
  settled "$DB" "$OLD_APP" "$INST" 1500 && pass "c: after the repair the database is healthy on $OLD_APP" || { snap; fail "c: the repair did not bring the database back"; }
  report "the repair" "$TR" "$(ms)"; report "back $NEW_APP -> $OLD_APP, not prepared, with the repair" "$T" "$(ms)"
  [ "$KC_OPEN" = no ] && pass "c: Keycloak answers again after the repair" || fail "c: Keycloak still fails after the repair"
fi
oplog_check back; plugin_same "b, back"; fields back

if [ "$RESTORED" = 1 ]; then
  settled "$MAIN" "$OLD_APP" 1 900 && pass "restored: the main database is healthy on $OLD_APP too" || { snap; fail "restored: the main database is not healthy on $OLD_APP"; }
  plain_stuck() { [ -n "$(stuck_pods restored-plain)" ]; }
  waitfor 120 plain_stuck && pass "restored: control: without a named account the restored database is stuck on $OLD_APP, no token" || { snap; fail "restored: control: the database without a named account is not stuck"; }
  drop restored-plain
fi

step "b. does $OLD_APP reconcile? Cluster, ScheduledBackup, Backup, ObjectStore"
# The value is read BEFORE the change: a reload takes a second, so a look after the change proves nothing about before.
V0=$(sql 'show log_autovacuum_min_duration'); [ -n "$V0" ] && [ "$V0" != 4321ms ] && pass "control: before the change the database has another value ($V0)" || fail "control: before the change the parameter is [$V0]"
TP=$(ms)
kc -n "$NS" patch "$CL" "$DB" --type merge -p '{"spec":{"postgresql":{"parameters":{"log_autovacuum_min_duration":"4321ms"}}}}' >/dev/null || fail "b: a change of the Cluster is refused"
V1=$V0; until [ "$V1" = 4321ms ] || [ $(( $(ms) - TP )) -gt 180000 ]; do sleep 1; V1=$(sql 'show log_autovacuum_min_duration'); done
ev "b: Cluster: log_autovacuum_min_duration $V0 before, ${V1:-unread} $(( ($(ms) - TP) / 1000 )) s after the change"
[ -n "$V0" ] && [ "$V0" != 4321ms ] && [ "$V1" = 4321ms ] && pass "b: Cluster: a changed parameter reached the database" || fail "b: Cluster: a changed parameter did not reach the database, or was there before"
SB=scheduledbackups.postgresql.cnpg.io
SCHED=$(kc -n "$NS" get $SB "$SCHEDULE" -o jsonpath='{.spec.schedule}'); N0=$(kc -n "$NS" get backups.postgresql.cnpg.io -o name | grep -c "/$SCHEDULE-")
kc -n "$NS" patch $SB "$SCHEDULE" --type merge -p '{"spec":{"schedule":"0 * * * * *"}}' >/dev/null || fail "b: a change of the ScheduledBackup is refused"
sb_new() { [ "$(kc -n "$NS" get backups.postgresql.cnpg.io -o json | jq --arg s "$SCHEDULE-" '[.items[]|select((.metadata.name|startswith($s)) and .status.phase=="completed")]|length')" -gt "$N0" ]; }
waitfor 72 sb_new && pass "b: ScheduledBackup: the existing schedule made a new backup that completed" || fail "b: ScheduledBackup: no new backup from the existing schedule"
kc -n "$NS" patch $SB "$SCHEDULE" --type merge -p "{\"spec\":{\"schedule\":\"$SCHED\"}}" >/dev/null
if [ "$BACK" = keep ]; then
  step "b. the CRDs go back in a step of their own"
  crd_is_new || fail "the CRDs were not 1.31.0's any more before this step"
  U0=$(kc -n "$NS" get pods -l "cnpg.io/cluster" -o jsonpath='{.items[*].metadata.uid}'); T=$(ms); objects > "$WK/objects.last"
  dry() { hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_OLD" -n cnpg-system --dry-run "$@" 2>/dev/null | grep -c '^kind: CustomResourceDefinition'; }
  N1=$(dry); N2=$(dry --reset-values); ev "b, CRDs back: CRDs the next upgrade would bring: $N1 without values, $N2 with --reset-values"
  [ "$N1" = 0 ] && [ "$N2" -gt 0 ] && pass "control: without values the upgrade keeps crds.create=false of the one before, with --reset-values it does not" || fail "control: the values carried over are not what kept the CRDs out ($N1, $N2)"
  hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_OLD" --reset-values -n cnpg-system --wait --timeout 8m > "$WK/crdback.log" 2>&1 && pass "chart $CNPG_OLD with its CRDs" || { tail -20 "$WK/crdback.log"; fail "the CRDs did not go back"; }
  sleep 90
  crds_kept "b, CRDs back" old; objects_kept "b, CRDs back"; report "the CRDs back" "$T" "$(ms)"
  [ "$(kc -n "$NS" get pods -l "cnpg.io/cluster" -o jsonpath='{.items[*].metadata.uid}')" = "$U0" ] && [ "$KC_FAILED" = 0 ] && pass "b: the CRDs back: no database pod restarted, no failed request" || fail "b: the CRDs back restarted a pod or cost requests ($KC_FAILED)"
fi
fields back-oldcrd; fields_diff new back; fields_diff back back-oldcrd; fields_diff old-start back-oldcrd
grep -q "^clusters\?/$DB spec.immediateShutdownTimeout\$" "$OUT/fields-new.txt" && pass "control: the list of fields sees spec.immediateShutdownTimeout under $NEW_APP" || fail "control: the list of fields does not see spec.immediateShutdownTimeout under $NEW_APP"
grep -q "^clusters\?/$DB spec.immediateShutdownTimeout\$" "$OUT/fields-back-oldcrd.txt" && fail "b: spec.immediateShutdownTimeout is still served with the old CRDs" || pass "b: with the old CRDs spec.immediateShutdownTimeout is gone"

step "d. after the way back"
markers d "$ALL"; version_is d; archiving d; kc_write back
mark c1; backup backup-c; mark c2; switch_wal "d, after backup C"; ALL=$ALL,c1,c2; markers d "$ALL"

step "f. the databases created under $NEW_APP, now on $OLD_APP"
for c in $FCL; do
  settled "$c" "$OLD_APP" 1 420 && R=healthy || R=NOT-healthy
  p=$(pods_from "$c" "$OLD_APP" | awk '{print $1}' | head -1)
  ev "f: $c on $OLD_APP: $R; $(kc -n "$NS" get "$CL" "$c" -o json | jq -c '{image:.spec.imageName,phase:.status.phase,reason:.status.phaseReason,ready:.status.readyInstances}'); version=$(sqlc "$c" postgres 'show server_version' 2>/dev/null); marker=$(sqlc "$c" app 'select count(*) from born_marker' 2>/dev/null)"
  if [ $R = healthy ]; then
    [ "$(sqlc "$c" app 'select count(*) from born_marker')" = 1 ] && pass "f: $c is healthy on $OLD_APP and has its row" || fail "f: $c lost its row"
  else
    kc -n "$NS" logs "${p:-none}" --all-containers --tail=60 2>/dev/null | grep -i -E 'error|fatal|panic' | tail -8 | cut -c1-350 | sed "s/^/FLOG $c /"
    [ "$c" = born-pinned ] && fail "f: $c is not healthy on $OLD_APP" || echo "FINDING [$ARM] f: $c (PostgreSQL 19, created without an image) is not healthy on $OLD_APP"
  fi
done

# ---- restores ---------------------------------------------------------------------------------------------------------------
restore() { # <name> <expected rows> <expected backup id> <target time or ""> [<backup id to ask for>]
  local n=$1 want=$2 id=$3 t=$4 ask=${5:-} got used pid
  { cat <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $n
  namespace: $NS
spec:
  instances: 1
  imageName: "$IMG"
  storage:
    size: 1Gi
  bootstrap:
    recovery:
      source: origin
      database: keycloak
      owner: keycloak
YAML
    [ -n "$t$ask" ] && printf '      recoveryTarget:\n'
    [ -n "$t" ] && printf '        targetTime: "%s"\n' "$t"
    [ -n "$ask" ] && printf '        backupID: "%s"\n' "$ask"
    cat <<YAML
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: $STORE
          serverName: $DB
YAML
  } > "$WK/$n.yaml"
  kc apply -f "$WK/$n.yaml" >/dev/null || { fail "e: $n not accepted"; return; }
  ( while :; do kc -n "$NS" logs -l "cnpg.io/cluster=$n" --all-containers --tail=-1 --max-log-requests=20 > "$WK/$n.log" 2>/dev/null; grep -q 'Starting barman-cloud-restore' "$WK/$n.log" && cp "$WK/$n.log" "$OUT/restore-$n.log"; sleep 2; done ) & pid=$!
  settled "$n" "$OLD_APP" 1 900 && pass "e: $n is healthy" || { snap; fail "e: $n is not healthy"; }
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  got=$(rows "$n"); used=$(grep -h 'Starting barman-cloud-restore' "$OUT/restore-$n.log" 2>/dev/null | grep -o -E '[0-9]{8}T[0-9]{6}' | head -1)
  ev "e: $n: target=${t:-latest} rows=[$got] base backup used=${used:-not seen} (expected $id) version=$(sqlc "$n" postgres 'show server_version')"
  same_rows "$got" "$want" && pass "e: $n has exactly [$want]" || fail "e: $n has [$got], expected [$want]"
  [ "$used" = "$id" ] && pass "e: $n was restored from the backup $id" || fail "e: $n was restored from '${used:-not seen}', expected $id"
  LAST_ROWS=$got
  drop "$n"
}
step "e. restores under $OLD_APP"
if [ "$RESTORED" = 1 ]; then
  IC=$(backup_id backup-c); [ -n "$IC" ] || fail "e: backup C has no id"
  restore from-restored "$ALL" "$IC" "" "$IC"
else
IA=$(backup_id backup-a); IB=$(backup_id backup-b); ev "backup A $IA, backup B $IB, backup C $(backup_id backup-c); T1=$T1 T2=$T2 T3=$T3"
[ -n "$IA" ] && [ -n "$IB" ] && [ "$IA" != "$IB" ] || fail "e: the backup ids are not two different ones"
restore from-a a1,a2 "$IA" "$T1"
restore from-b a1,a2,a3,b1,b2,b3 "$IB" "$T3"
restore before-b a1,a2,a3,b1 "$IA" "$T2"
[ "$LAST_ROWS" != a1,a2,a3,b1,b2,b3 ] && ! grep -q b2 <<<"$LAST_ROWS" && [ -n "$LAST_ROWS" ] && pass "e: negative control: a target before backup B lacks the rows written around it (b2, b3)" || fail "e: negative control: [$LAST_ROWS]"
restore across-from-b "$ALL" "$IB" "" "$IB"
fi
R=$(rows "$DB"); same_rows "$R" "$ALL" && pass "e: the original database still has every row" || fail "e: the original database changed: [$R], expected [$ALL]"

step "g. forward again: $OLD_APP -> $NEW_APP"
if [ "$ARM" = prepared-one ]; then
  kc -n "$NS" patch "$CL" "$DB" --type merge -p '{"spec":{"smartShutdownTimeout":0}}' >/dev/null && ev "g: in this arm spec.smartShutdownTimeout is 0 before the update (stored before: 180), to see what the smart shutdown costs"; sleep 20
fi
F=$(kc get crd clusters.postgresql.cnpg.io -o json | jq '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties|has("immediateShutdownTimeout")')
[ "$F" = false ] && pass "g: control: the CRDs are the old ones before the update" || fail "g: control: the CRDs are not the old ones before the update (has the new field: [$F]), so it can't show that it brings them"
GOING=$(kc -n "$NS" get "$CL",backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io,objectstores.barmancloud.cnpg.io,pvc -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp)|"\(.kind)/\(.metadata.name)"]|"going=\(join(","))"')
[ "$GOING" = "going=" ] && pass "g: control: nothing is being deleted when the list of objects is taken" || fail "g: control: the list of objects is taken while something is being deleted: [$GOING]"
OPLOG_SINCE=$(now); T=$(ms); objects > "$WK/objects.last"
hm upgrade cnpg "$CNPG_CHART" --version "$CNPG_NEW" --reset-values -n cnpg-system --wait --timeout 8m > "$WK/again.log" 2>&1 && pass "operator chart $CNPG_NEW again" || { tail -20 "$WK/again.log"; fail "operator upgrade, second time"; }
settled "$DB" "$NEW_APP" "$INST" 1200 && pass "g: database healthy, every instance from $NEW_APP" || { snap; fail "g: database not healthy on $NEW_APP"; }
report "there again $OLD_APP -> $NEW_APP" "$T" "$(ms)"
crds_kept g new; objects_kept g; plugin_same g; oplog_check again
if [ "$VAL" != none ]; then sa_open && pass "g: $NEW_APP leaves the ServiceAccount $SA open again: the way back stays prepared" || fail "g: the ServiceAccount $SA is closed"
else [ "$(kc -n "$NS" get sa "$DB" -o jsonpath='{.automountServiceAccountToken}')" = false ] && pass "g: $NEW_APP closed the ServiceAccount again" || fail "g: the ServiceAccount is still open"; fi
version_is g; archiving g; mark d1; backup backup-d; switch_wal "g, after backup D"; ALL=$ALL,d1; markers g "$ALL"; kc_write again
for c in $FCL; do settled "$c" "$NEW_APP" 1 300 && ev "g: $c healthy on $NEW_APP" || ev "g: $c NOT healthy on $NEW_APP"; done

echo; echo "RESULT arm=$ARM fails=$FAILS $(now)"
exit "$FAILS"
