#!/usr/bin/env bash
# Kind measurement: a database with two instances that survives the loss of a machine (db.cloudnativepg.affinity and .synchronous), with a real
# Keycloak of two copies, a sign-in tried every second and about 60 database writes a second, each logged only once the database confirmed it.
# NOT run by CI (about two hours, five worker nodes): run it on a disposable Linux machine.
#
#   a  a one-instance database with data, made by the chart BEFORE -> two instances and both keys in ONE ordinary upgrade
#   b  two small databases on a cluster where only one machine takes new pods: without the key both instances go there (control), with it
#      the second one waits, and goes to another machine once there is one
#   c  the primary's machine is drained
#   d  the primary's machine is stopped hard (docker kill). d1 synchronous; d2 synchronous with a slow line to the standby; d3 asynchronous with the
#      same slow line (control: this is where confirmed writes are lost); d4 asynchronous
#   e  the standby's machine is stopped hard. e1 asynchronous, e2 synchronous: do writes go on, and after how long
#   g  as d1, with the database operator on the same machine: its only pod (control for g2)
#   g2 the same with two operator pods on different machines; the one that leads is on the primary's machine. Needs g before it in ROWS
#   f  back to the chart BEFORE with the same values, and forward again
# A second list, ROWS="i1 j h i2", starts from the same one-instance database and compares the ways to change a database in use (each step: seconds
# without a confirmed write, failed sign-ins, was the primary's pod replaced, did the primary move):
#   i1 one instance -> two, with switchover, affinity and synchronous in ONE upgrade (row a is the same without switchover)
#   j  the way back in two steps: affinity emptied under switchover, then the chart BEFORE
#   h  two instances: affinity set with restart (control), emptied and set again with switchover
#   i2 back to one instance, then two steps: instances, switchover and synchronous first, affinity afterwards
#
# EXPECTED, written before the first run (READ = CloudNativePG's source 1.30.0 and 1.31.0, ASSUMED = not read anywhere):
#   a  the affinity is part of the pod, so every pod is replaced; primaryUpdateMethod is not set, so the primary is deleted and made again in place,
#      without a switchover (READ). Up to 180 s of smart shutdown where 1.30 stored that value, in which new connections fail (READ)
#   c  the operator makes the other instance the primary as soon as the node is unschedulable; the primary's disruption budget allows 0 before and
#      after; the drain finishes (READ)
#   d  the operator waits until Kubernetes reports the pod as not ready, about 50 s, then promotes (READ). Synchronous: nothing confirmed is missing
#   e  the standby leaves synchronous_standby_names only when its pod is not ready (READ), so synchronous writes wait about 50 s and then go on;
#      asynchronous ones never stop
#   g  nobody promotes until the operator's own pod is made elsewhere: 50 s plus the 300 s Kubernetes tolerates a lost node (ASSUMED: about 6 minutes)
#   g2 the other pod leads once the lease has run out (15 s, READ), before Kubernetes reports the database pod as not ready, so as d1 (ASSUMED)
#   i1 the operator makes the missing instance and waits for it before it replaces anything (READ), so one upgrade is one switchover, seconds long
#   i2 the second step replaces the standby too, so the database has one instance for that time; no gain over i1 (ASSUMED)
#   h  restart: the smart shutdown, up to 180 s; switchover: a fast shutdown, seconds (READ)
#   j  the first step is a switchover, the second replaces nothing, because primaryUpdateMethod is not part of the pod (READ)
#   f  the old chart takes the keys off the Cluster; the operator puts its own rule back (preferred), so every pod is replaced once more (READ)
#
# The volumes lie in a folder that every node shares, so a pod can move with its volume as with network storage. NOT shown by that: how long a storage
# system takes to detach a volume from a lost machine.
#
#   BEFORE=<chart folder of the version before> CNPG_CHART_VERSION=0.29.0 hack/e2e/db-instances.sh   (repo root; Linux; docker, kind, kubectl, helm,
#   jq, python3, openssl, and sudo for tc). With CNPG_FIRST_VERSION the database is made by that operator chart, which is then updated, so the
#   Cluster has what the older operator stored in it. Env: OUT (artifact dir, ./out), ROWS ("a b c d1 d2 d3 d4 e1 e2 g f"). Credentials are never printed.
# Exit status: the number of FAIL lines. A row that leaves the database unhealthy ends the run.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BEFORE=${BEFORE:?set BEFORE to the chart folder of the version before}
ROWS=${ROWS:-a b c d1 d2 d3 d4 e1 e2 g f}
NAME=${CLUSTER_NAME:-kc-db-inst}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:?0.29.0 or 0.30.0}
IMG=${PG_IMAGE:-ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie}
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp); SHARED=$(mktemp -d /tmp/shared-volumes.XXXXXX); chmod 777 "$SHARED"
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
ms() { date +%s%3N; }
ROW=setup; FAILS=0; BG=()
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
pass() { echo "PASS  [$ROW] $*"; }
fail() { echo "FAIL  [$ROW] $*"; FAILS=$((FAILS+1)); }
ev() { echo "MEASURED [$ROW] $*"; }
die() { fail "$*"; exit 1; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
NS=keycloak-system; DB=keycloak-db; CL=clusters.postgresql.cnpg.io
PROBE=$ROOT/hack/e2e/cnpg-downgrade-probe.py; WPROBE=$ROOT/hack/e2e/db-instances-probe.py

diagnose() {
  kc get nodes -o wide > "$OUT/nodes.txt" 2>&1; kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
  kc -n "$NS" get "$CL",pods,pvc,pdb,jobs -o yaml > "$OUT/objects.yaml" 2>&1
  kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -500 > "$OUT/events.txt"
  kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=8000 > "$OUT/operator.log" 2>&1
  local p; for p in $(kc -n "$NS" get pods -o name 2>/dev/null); do timeout 30 kubectl --kubeconfig "$KCFG" -n "$NS" logs "$p" --all-containers --tail=500 > "$OUT/$(basename "$p").log" 2>&1; done
}
cleanup() {
  rc=$?; echo "== cleanup rc=$rc $(now)"
  for p in "${BG[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then fetch_writes; diagnose; kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -1; fi
  sudo rm -rf "$SHARED"; rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

# ---- readers ----------------------------------------------------------------------------------------------------------------
cl() { kc -n "$NS" get "$CL" "${2:-$DB}" -o jsonpath="$1" 2>/dev/null; }
prim() { cl '{.status.currentPrimary}'; }
pod_node() { kc -n "$NS" get pod "$1" -o jsonpath='{.spec.nodeName}' 2>/dev/null; }
pod_uid() { kc -n "$NS" get pod "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
uids() { kc -n "$NS" get pods -l "cnpg.io/cluster=$DB,cnpg.io/podRole=instance" -o json | jq -r '[.items[]|"\(.metadata.name)=\(.metadata.uid[0:8]) restarts=\([.status.containerStatuses[]?|select(.name=="postgres")|.restartCount][0]//"-") node=\(.spec.nodeName//"none")"]|sort|join(", ")'; }
standby() { kc -n "$NS" get pods -l "cnpg.io/cluster=$DB,cnpg.io/instanceRole=replica" -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name][0]//empty'; }
sql() { local p; p=$(prim); [ -n "$p" ] && timeout 60 kubectl --kubeconfig "$KCFG" -n "$NS" exec "$p" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
budget() { kc -n "$NS" get pdb -o json | jq -r --arg c "$DB" '[.items[]|select(.metadata.name|startswith($c))|"\(.metadata.name): allowed=\(.status.disruptionsAllowed) healthy=\(.status.currentHealthy) wanted=\(.status.desiredHealthy)"]|if length==0 then "none" else join("; ") end'; }
sync_state() { echo "names=[$(sql 'show synchronous_standby_names')] standbys=[$(sql "select string_agg(application_name||':'||state||':'||sync_state, ',') from pg_stat_replication")]"; }
# healthy with N ready instances, six looks in a row (30 s)
healthy() { # <instances> <timeout s> [<cluster>]
  local t0 ok=0; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$2" ]; do
    if [ "$(cl '{.status.phase}|{.status.readyInstances}' "${3:-$DB}")" = "Cluster in healthy state|$1" ]; then ok=$((ok+1)); else ok=0; fi
    [ $ok -ge 6 ] && return 0; sleep 5
  done; return 1
}
snap() {
  kc -n "$NS" get "$CL" -o json 2>/dev/null | jq -r '[.items[]|"\(.metadata.name): \(.status.phase//"?") ready=\(.status.readyInstances//0) primary=\(.status.currentPrimary//"?") target=\(.status.targetPrimary//"?")"]|join(" | ")' | tr '\n' ' '
  kc -n "$NS" get pods -l cnpg.io/cluster -o json 2>/dev/null | jq -r '[.items[]|"\(.metadata.name)(\(.metadata.uid[0:6]))@\(.spec.nodeName//"none")\(if .metadata.deletionTimestamp then " terminating" else "" end) \(.metadata.labels["cnpg.io/instanceRole"]//"-") ready=\([.status.conditions[]?|select(.type=="Ready")|.status][0]//"-")"]|join("; ")'
}
observe() { local last="" cur; while :; do cur=$(snap); [ "$cur" != "$last" ] && { echo "TIMELINE $(date -u +%H:%M:%SZ) $cur"; last=$cur; }; sleep 2; done; }
# the sign-in probe: the last 30 tries, all begun after <ms>, were answered
kc_good_since() { [ -s "$OUT/token.log" ] && [ "$(tail -n 30 "$OUT/token.log" | awk -v t="$1" '$1>=t && $2==200' | wc -l)" = 30 ]; }
kc_good() { local since=$1 t0; t0=$(date +%s); while [ $(( $(date +%s) - t0 )) -lt "$2" ]; do kc_good_since "$since" && return 0; sleep 2; done; return 1; }
fetch_writes() { kc -n "$NS" exec writer -- cat /w/ok > "$OUT/ok.now" 2>/dev/null && [ "$(wc -l < "$OUT/ok.now")" -ge "$(wc -l < "$OUT/ok.log" 2>/dev/null || echo 0)" ] && mv "$OUT/ok.now" "$OUT/ok.log"; kc -n "$NS" exec writer -- cat /w/err > "$OUT/write-errors.log" 2>/dev/null; }
KC_FAILED=-1; PAUSE=-1; CONFIRMED=0
report() { # <label> <from ms> <to ms>: sets KC_FAILED, PAUSE (whole seconds), CONFIRMED, WRITING
  local k w; k=$(python3 "$PROBE" gaps "$OUT/token.log" "$2" "$3"); fetch_writes; w=$(python3 "$WPROBE" pause "$OUT/ok.log" "$2" "$3")
  ev "$1 ($(( ($3 - $2) / 1000 )) s): sign-ins: $k"; ev "$1 ($(( ($3 - $2) / 1000 )) s): confirmed writes: $w"
  KC_FAILED=$(sed 's/.* failed=\([0-9]*\).*/\1/' <<<"$k"); CONFIRMED=$(sed 's/confirmed=\([0-9]*\).*/\1/' <<<"$w")
  PAUSE=$(sed 's/.*pause_s=\([0-9]*\).*/\1/' <<<"$w"); WRITING=$(sed 's/.*writing_at_end=//' <<<"$w")
  [ "$(sed 's/samples=\([0-9]*\).*/\1/' <<<"$k")" -gt 5 ] && [ "$CONFIRMED" -gt 0 ] || fail "$1: a probe saw nothing in this window"
}
MISSING=-1
lost_writes() { # <label>: every write the database ever confirmed is still there; sets MISSING
  local m; fetch_writes; sql 'select id from db_write' > "$WK/table.ids" || { fail "$1: the table of writes could not be read"; return; }
  m=$(python3 "$WPROBE" missing "$OUT/ok.log" "$WK/table.ids"); ev "$1: $m"
  MISSING=$(sed 's/.*missing=\([0-9]*\).*/\1/' <<<"$m"); [ "$(sed 's/confirmed=\([0-9]*\).*/\1/' <<<"$m")" -gt 100 ] || fail "$1: too few confirmed writes to say anything"
}
none_lost() { lost_writes "$1"; [ "$MISSING" = 0 ] && pass "$1: no confirmed write is missing" || fail "$1: $MISSING confirmed writes are missing"; }
# After d3 and d4 some writes are gone for good: the log starts anew, so that the next row counts its own.
new_log() { kc -n "$NS" exec writer -- sh -c ': > /w/ok; : > /w/err' ; : > "$OUT/ok.log"; }
fingerprint() { sql "select count(*)||':'||md5(string_agg(id||note, ',' order by id)) from db_data"; }
data_same() { local d; d=$(fingerprint); [ -n "$d" ] && [ "$d" = "$DATA" ] && pass "$1: the data is complete ($d)" || fail "$1: the data is [$d], expected [$DATA]"; }
two_machines() { local n; n=$(kc -n "$NS" get pods -l "cnpg.io/cluster=${2:-$DB},cnpg.io/podRole=instance" -o json | jq -r '[.items[]|select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))|.spec.nodeName]|"\(length) \(unique|length) \(join(","))"'); [ "${n% *}" = "2 2" ] && pass "$1: two ready instances on two machines (${n##* })" || fail "$1: ready instances, machines: $n"; }

# ---- changes ----------------------------------------------------------------------------------------------------------------
values() { # <instances> <spread> <durability> [<update method>]; an empty word leaves its key out where the chart before would not have it
  cat > "$WK/values.yaml" <<YAML
keycloak:
  instances: 2
  ingress:
    enabled: false
  scheduling:
    tolerations:
      - key: role
        operator: Equal
        value: services
        effect: NoSchedule
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: role
                  operator: In
                  values:
                    - services
db:
  cloudnativepg:
    instances: $1
    imageName: "$IMG"
YAML
  [ -z "$2$3" ] || cat >> "$WK/values.yaml" <<YAML
    affinity:
      podAntiAffinityType: "$2"
    synchronous:
      dataDurability: "$3"
YAML
  [ -z "${4:-}" ] || printf '    primaryUpdateMethod: "%s"\n' "$4" >> "$WK/values.yaml"
}
release() { # <chart>
  hm upgrade --install keycloak "$1" -n "$NS" -f "$WK/values.yaml" > "$WK/release.log" 2>&1 || { tail -5 "$WK/release.log"; return 1; }
}
durability() { # <word>: changes only the word, and proves that this restarts nothing
  local u t; u=$(uids); t=$(ms); values 2 required "$1"; release "$WK/new" || die "the chart refused durability '$1'"
  word_in() { if [ -n "$1" ]; then [ "$(sql "select count(*) from pg_stat_replication where sync_state in ('quorum','sync')")" = 1 ]; else [ -z "$(sql 'show synchronous_standby_names')" ]; fi; }
  waitfor 36 word_in "$1" && pass "durability '$1' is in force: $(sync_state)" || fail "durability '$1' is not in force: $(sync_state)"
  sleep 30; report "durability '$1'" "$t" "$(ms)"
  [ -n "$u" ] && [ "$(uids)" = "$u" ] && [ "$KC_FAILED" = 0 ] && pass "changing the durability restarted nothing and cost no sign-in" || fail "changing the durability: pods before [$u], after [$(uids)], failed sign-ins $KC_FAILED"
}
node_ready() { [ "$(kc get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = "$2" ]; }
machine_back() { # <node>
  local t; t=$(ms); docker start "$1" >/dev/null || die "docker start $1"
  waitfor 60 node_ready "$1" True || die "the machine $1 does not come back"
  healthy 2 1200 && pass "with its machine back the database has two ready instances again after $(( ($(ms) - t) / 1000 - 30 )) s" || { snap; die "the database does not get its second instance back"; }
  kc_good "$t" 300 || fail "sign-ins are not steady after the machine came back"
}
slow_line() { # <primary's node> <standby pod ip>: what goes from one to the other takes 300 ms longer
  local pid; pid=$(docker inspect -f '{{.State.Pid}}' "$1")
  sudo modprobe sch_netem 2>/dev/null; sudo modprobe sch_prio 2>/dev/null; sudo modprobe cls_u32 2>/dev/null
  sudo nsenter -t "$pid" -n tc qdisc add dev eth0 root handle 1: prio && sudo nsenter -t "$pid" -n tc qdisc add dev eth0 parent 1:3 handle 30: netem delay 300ms \
    && sudo nsenter -t "$pid" -n tc filter add dev eth0 protocol ip parent 1:0 prio 3 u32 match ip dst "$2/32" flowid 1:3
}
stop_primary() { # <sync|async> <slow|fast>
  local old node sb t lag t1 went=0
  healthy 2 600 || { snap; die "not healthy before the stop"; }
  two_machines "before the stop"; kc_good "$(ms)" 120 || fail "sign-ins are not steady before the stop"
  old=$(prim); node=$(pod_node "$old"); sb=$(standby); [ -n "$old" ] && [ -n "$node" ] && [ -n "$sb" ] || die "no primary, node or standby"
  ev "before: primary $old on $node, standby $sb on $(pod_node "$sb"); $(sync_state); budget: $(budget)"
  [ "$(kc -n cnpg-system get pods -o json | jq --arg n "$node" '[.items[]|select(.spec.nodeName==$n)]|length')" = "$([ "${ROW#g}" != "$ROW" ] && echo 1 || echo 0)" ] || fail "the database operator is not where this row needs it"
  if [ "$2" = slow ]; then
    slow_line "$node" "$(kc -n "$NS" get pod "$sb" -o jsonpath='{.status.podIP}')" || die "the slow line could not be set"
    sleep 15; lag=$(sql "select coalesce(round(extract(epoch from max(write_lag))*1000),0) from pg_stat_replication"); ev "slow line: the standby is $lag ms behind"
    [ "${lag:-0}" -ge 200 ] && pass "control: the standby really is behind" || fail "control: the standby is only ${lag:-?} ms behind, so this row can't show a loss"
  fi
  sleep 10; t=$(ms); docker kill "$node" >/dev/null || die "docker kill $node"; echo "STOPPED $node at $(date -u +%H:%M:%SZ)"
  for _ in $(seq 1 900); do t1=$(prim); [ -n "$t1" ] && [ "$t1" != "$old" ] && { went=$(( ($(ms) - t) / 1000 )); break; }; sleep 1; done
  [ "$went" -gt 0 ] && pass "$t1 is the primary $went s after the stop" || { snap; die "no new primary within 15 minutes"; }
  [ "$ROW" = g2 ] && new_leader "$node" "$t"
  kc_good "$(ms)" 1200 && pass "sign-ins work again with the machine still gone" || fail "sign-ins do not work again within 20 minutes"
  node_ready "$node" True && fail "the stopped machine counts as ready, so this was no loss"
  report "the primary's machine stopped ($1, $2)" "$t" "$(ms)"; RESULT="new primary after $went s, longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED"
  [ "$WRITING" = yes ] && pass "writes go on with one instance" || fail "no writes at the end of the window"
  ev "with the machine gone: $(sync_state); budget: $(budget)"
  lost_writes "after the takeover"; RESULT="$RESULT, confirmed writes missing $MISSING"
  case "$1-$2" in
    sync-*)     [ "$MISSING" = 0 ] && pass "synchronous: no confirmed write is missing" || fail "synchronous: $MISSING confirmed writes are missing";;
    async-slow) [ "$MISSING" -gt 0 ] && pass "control: asynchronous with the same slow line loses $MISSING confirmed writes, so this test can see a loss" || fail "control: nothing was lost although the standby was behind: the synchronous rows prove nothing";;
    async-fast) ev "asynchronous without a slow line: $MISSING confirmed writes are missing (chance, no expectation)";;
  esac
  echo "RESULT [$ROW] $1, $2 line: $RESULT"
  machine_back "$node"; data_same "after the machine came back"
  if [ "$MISSING" -gt 0 ]; then new_log; fi
  sleep 10
}
stop_standby() { # <sync|async>
  local sb node t names
  healthy 2 600 || { snap; die "not healthy before the stop"; }
  two_machines "before the stop"; kc_good "$(ms)" 120 || fail "sign-ins are not steady before the stop"
  sb=$(standby); node=$(pod_node "$sb"); [ -n "$node" ] || die "no standby"
  ev "before: $(sync_state)"; P0=$(pod_uid "$(prim)"); t=$(ms); docker kill "$node" >/dev/null || die "docker kill $node"; echo "STOPPED $node at $(date -u +%H:%M:%SZ)"
  sleep 150; kc_good "$(ms)" 600 && pass "sign-ins work with the standby's machine gone" || fail "sign-ins do not work with the standby's machine gone"
  node_ready "$node" True && fail "the stopped machine counts as ready, so this was no loss"
  report "the standby's machine stopped ($1)" "$t" "$(ms)"; names=$(sync_state); ev "with the machine gone: $names"
  [ "$WRITING" = yes ] && pass "writes go on; the longest pause was $PAUSE s" || fail "writes do not go on"
  [ "$(pod_uid "$(prim)")" = "$P0" ] && pass "the primary is the same pod" || fail "the primary was replaced"
  case $1 in
    async) [ "$PAUSE" -le 5 ] && pass "asynchronous: the writes never waited" || fail "asynchronous: a pause of $PAUSE s";;
    sync)  case "$names" in "names=[]"*) pass "the standby left the list, the primary goes on alone";; *) fail "the list of standbys is not empty: $names";; esac;;
  esac
  none_lost "with the standby's machine gone"
  echo "RESULT [$ROW] $1: longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED"
  machine_back "$node"
  if [ "$1" = sync ]; then back_in() { [ "$(sql "select count(*) from pg_stat_replication where sync_state in ('quorum','sync')")" = 1 ]; }; waitfor 24 back_in && pass "the standby is on the list again: $(sync_state)" || fail "the standby is not on the list again: $(sync_state)"; fi
}

# ---- the stack ----------------------------------------------------------------------------------------------------------------
step "kind: three machines for databases, two for everything else"
echo "start $(now); kind $(kind version); helm $(helm version --short); rows: $ROWS"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
{ printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n'
  for _ in 1 2 3 4 5; do printf '  - role: worker\n    extraMounts:\n      - hostPath: %s\n        containerPath: /shared\n' "$SHARED"; done; } > "$WK/kind.yaml"
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --config "$WK/kind.yaml" --wait 240s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
mapfile -t W < <(kc get nodes -o name | sed 's,node/,,' | grep worker | sort -V); [ "${#W[@]}" = 5 ] || die "expected five workers, got ${#W[@]}"
DBN=("${W[@]:0:3}"); SVN=("${W[@]:3:2}")
for n in "${SVN[@]}"; do kc label node "$n" role=services >/dev/null; kc taint node "$n" role=services:NoSchedule >/dev/null; done
ev "Kubernetes $(kc version -o json | jq -r .serverVersion.gitVersion); machines for databases: ${DBN[*]}; for the rest: ${SVN[*]}"
kc -n local-path-storage get cm local-path-config -o json | jq '.data["config.json"]="{\"sharedFileSystemPath\":\"/shared\"}"' | kc apply -f - >/dev/null 2>&1 || die "shared volumes"
kc -n local-path-storage rollout restart deploy/local-path-provisioner >/dev/null; kc -n local-path-storage rollout status deploy/local-path-provisioner --timeout=180s >/dev/null || die "the volume provisioner is not ready"

step "CloudNativePG chart $CNPG_CHART_VERSION, Keycloak operator"
cat > "$WK/place.yaml" <<'YAML'
nodeSelector:
  role: services
tolerations:
  - key: role
    operator: Equal
    value: services
    effect: NoSchedule
YAML
hm install cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "${CNPG_FIRST_VERSION:-$CNPG_CHART_VERSION}" -n cnpg-system --create-namespace -f "$WK/place.yaml" --wait --timeout 8m > "$WK/cnpg.log" 2>&1 || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart"; }
pass "CloudNativePG: $(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')"
stamp() { rm -rf "$2"; cp -r "$1" "$2"; sed -i "s/CHART_VERSION/$3/g" "$2/Chart.yaml"; }
stamp "$ROOT/helm/keycloak-operator" "$WK/operator" 0.0.0-ci; stamp "$ROOT/helm/keycloak" "$WK/new" 0.23.0-ci; stamp "$BEFORE" "$WK/old" 0.22.0-ci
grep -q 'dbSynchronous' "$WK/new/templates/_helpers.tpl" && ! grep -rq 'dbSynchronous' "$WK/old/templates" && pass "control: the chart before does not know the keys, this one does" || die "the two charts are not what they should be"
hm install keycloak-operator "$WK/operator" -n "$NS" --create-namespace --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" patch deploy keycloak-operator --type merge -p '{"spec":{"template":{"spec":{"nodeSelector":{"role":"services"},"tolerations":[{"key":"role","operator":"Equal","value":"services","effect":"NoSchedule"}]}}}}' >/dev/null || die "the Keycloak operator could not be placed"
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "the Keycloak operator is not ready"

step "the chart before: one instance, no keys; data; Keycloak with two copies"
values 1 "" ""; grep -q synchronous "$WK/values.yaml" && die "the values of the chart before carry the new keys"
release "$WK/old" || die "the chart before"
healthy 1 900 || { snap; die "the database is not healthy"; }
waitfor 90 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s || die "Keycloak is not ready"
if [ -n "${CNPG_FIRST_VERSION:-}" ]; then
  hm upgrade cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$CNPG_CHART_VERSION" --reset-values -n cnpg-system -f "$WK/place.yaml" --wait --timeout 8m > "$WK/cnpg-up.log" 2>&1 || { tail -20 "$WK/cnpg-up.log"; die "the update of the operator"; }
  OPI=$(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')
  from_new() { [ "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB,cnpg.io/podRole=instance" -o json | jq --arg i "$OPI" '[.items[]|select(.metadata.deletionTimestamp==null and any(.spec.initContainers[]?; .image==$i))]|length')" = 1 ]; }
  waitfor 120 from_new && healthy 1 900 && pass "the database was made by chart $CNPG_FIRST_VERSION and now runs on $OPI" || { snap; die "the database is not healthy after the update of the operator"; }
  waitfor 60 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s || die "Keycloak is not ready after the update of the operator"
fi
[ -z "$(kc get pv -o json | jq -r '.items[]|select(.spec.nodeAffinity!=null)|.metadata.name')" ] && [ "$(kc get pv -o name | wc -l)" -gt 0 ] && pass "control: the volumes are not tied to one machine" || die "the volumes are tied to one machine"
ev "the database: $(sql 'show server_version'), smartShutdownTimeout stored: $(cl '{.spec.smartShutdownTimeout}'), spec.affinity $(cl '{.spec.affinity}'), primaryUpdateMethod '$(cl '{.spec.primaryUpdateMethod}')'"
sql "create table db_data as select g::int id, md5(g::text)||repeat('x',200) note from generate_series(1,300000) g; create table db_write(id text primary key, at timestamptz default clock_timestamp()); alter table db_write owner to keycloak" >/dev/null || die "the test data"
DATA=$(fingerprint); case "$DATA" in 300000:*) ev "data: $DATA, database size $(sql "select pg_size_pretty(pg_database_size('keycloak'))")";; *) die "the test data is [$DATA]";; esac

cat > "$WK/writer.sh" <<'SH'
run=$(date +%s)
one() { n=0; while :; do n=$((n+1)); id=$run-$1-$n
  if e=$(timeout 10 psql -qAt -v ON_ERROR_STOP=1 -c "insert into db_write(id) values ('$id')" 2>&1); then echo "$id $(date +%s%3N)" >> /w/ok; else echo "$(date -u +%H:%M) ${e:-no answer within 10 s}" | head -1 | cut -c1-200 >> /w/err; sleep 0.2; fi; done; }
touch /w/ok /w/err; for i in 1 2 3 4; do one $i & done; wait
SH
kc -n "$NS" create configmap writer --from-file=writer.sh="$WK/writer.sh" >/dev/null
kc -n "$NS" apply -f - >/dev/null <<YAML || die "the writer"
apiVersion: v1
kind: Pod
metadata:
  name: writer
spec:
  nodeSelector:
    role: services
  tolerations:
    - key: role
      operator: Exists
  terminationGracePeriodSeconds: 1
  containers:
    - name: writer
      image: $IMG
      command:
        - bash
        - /s/writer.sh
      env:
        - name: PGHOST
          value: $DB-rw
        - name: PGDATABASE
          value: keycloak
        - name: PGCONNECT_TIMEOUT
          value: "3"
        - name: PGUSER
          valueFrom:
            secretKeyRef:
              name: $DB-app
              key: username
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: $DB-app
              key: password
      volumeMounts:
        - name: s
          mountPath: /s
        - name: w
          mountPath: /w
  volumes:
    - name: s
      configMap:
        name: writer
    - name: w
      emptyDir: {}
YAML
kc -n "$NS" wait --for=condition=Ready pod/writer --timeout=180s >/dev/null || die "the writer is not ready"

kc -n "$NS" get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"probe-nodeport",namespace:.metadata.namespace},spec:{type:"NodePort",selector:.spec.selector,ports:[{port:8080,targetPort:8080,nodePort:30080}]}}' | kc apply -f - >/dev/null || die "NodePort"
TURL="http://$(kc get node "${SVN[0]}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'):30080/realms/master/protocol/openid-connect/token"
( umask 077; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d > "$WK/pw"; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d > "$WK/un"; echo wrong > "$WK/nopw" )
tok_ok() { [ "$(python3 "$PROBE" once "$TURL" "$WK/un" "$WK/pw")" = 200 ]; }
waitfor 36 tok_ok || die "no sign-in through the NodePort"
C=$(python3 "$PROBE" why "$TURL" "$WK/un" "$WK/nopw"); case "$C" in "401 invalid_grant"|"400 invalid_grant") pass "control: a wrong password is refused ($C)";; *) fail "control: a wrong password gives '$C'";; esac
: > "$OUT/token.log"; : > "$OUT/ok.log"
python3 "$PROBE" loop "$TURL" "$WK/un" "$WK/pw" "$OUT/token.log" & BG+=($!)
observe & BG+=($!)
ev "Keycloak pods: $(kc -n "$NS" get pods -l app=keycloak,app.kubernetes.io/component=server -o json | jq -r '[.items[]|"\(.metadata.name)@\(.spec.nodeName)"]|join(", ")')"
T=$(ms); sleep 60; report "a quiet minute" "$T" "$(ms)"
[ "$KC_FAILED" = 0 ] && [ "$PAUSE" -le 2 ] && [ "$CONFIRMED" -gt 300 ] && pass "control: a quiet minute, $CONFIRMED confirmed writes, no failed sign-in" || fail "control: the quiet minute was not quiet"
if [ "$CONFIRMED" -gt 300 ]; then
  cp "$OUT/ok.log" "$WK/planted"; echo "planted-1 $(ms)" >> "$WK/planted"; sql 'select id from db_write' > "$WK/table.ids"
  case "$(python3 "$WPROBE" missing "$WK/planted" "$WK/table.ids")" in *" missing=1 "*) pass "control: one planted write that the database does not have is found";; *) fail "control: the planted missing write is not found";; esac
fi

# ---- the rows -------------------------------------------------------------------------------------------------------------------
# healthy can be true before the operator has looked at a change, so the pods themselves must carry the rule, or no longer carry it
with_rule() { [ "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB,cnpg.io/podRole=instance" -o json | jq --argjson n "$1" '[.items[]|select(.metadata.deletionTimestamp==null and ((.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution//[])|length)==$n)]|length')" = "$2" ]; }
ruled() { with_rule 1 2; }
unruled() { with_rule 0 2; }
MOVED=-; REPLACED=-
change() { # <label> <chart> <rule on the pods afterwards: 1 or 0> <instances afterwards>: one upgrade with $WK/values.yaml, measured
  local p u t t1 before; kc_good "$(ms)" 300 || fail "$1: sign-ins are not steady before the change"
  p=$(prim); u=$(pod_uid "$p"); before=$(uids); t=$(ms); ev "$1: before: $before; primary $p"
  release "$2" || die "$1: refused"
  sleep 15; waitfor 240 with_rule "$3" "$4" && healthy "$4" 1200 || { snap; die "$1: not healthy with $4 instance(s), or the pods do not have the rule they should have"; }
  t1=$(ms); kc_good "$t1" 600 || fail "$1: sign-ins are not steady afterwards"; report "$1" "$t" "$(ms)"
  [ "$(prim)" = "$p" ] && MOVED=no || MOVED=yes; [ "$(pod_uid "$p")" = "$u" ] && REPLACED=no || REPLACED=yes
  ev "$1: after: $(uids); primary $(prim); spec.primaryUpdateMethod $(cl '{.spec.primaryUpdateMethod}'), smartShutdownTimeout $(cl '{.spec.smartShutdownTimeout}'); $(sync_state)"
  echo "RESULT [$ROW] $1: longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED, primary's pod replaced: $REPLACED, primary moved: $MOVED, healthy after $(( (t1 - t) / 1000 - 30 )) s"
  data_same "$1"; none_lost "$1"
}
switched() { [ "$MOVED" = yes ] && [ "$REPLACED" = yes ] && pass "$1: another instance became the primary before the old pod was replaced" || fail "$1: primary moved: $MOVED, its pod replaced: $REPLACED, expected both"; }
in_place() { [ "$MOVED" = no ] && [ "$REPLACED" = yes ] && pass "$1: the primary was replaced in place" || fail "$1: primary moved: $MOVED, its pod replaced: $REPLACED, expected a restart in place"; }
untouched() { [ "$MOVED" = no ] && [ "$REPLACED" = no ] && [ "$KC_FAILED" = 0 ] && [ "$PAUSE" -le 2 ] && pass "$1: nothing was replaced, no failed sign-in, no pause" || fail "$1: primary moved: $MOVED, replaced: $REPLACED, failed sign-ins $KC_FAILED, pause $PAUSE s, expected nothing"; }
row_i1() { step "i1. one -> two instances, everything in one upgrade, switchover"; values 2 required preferred switchover; change "one upgrade with switchover" "$WK/new" 1 2; switched "one upgrade with switchover"; two_machines "afterwards"; }
row_j() {
  step "j. the way back in two steps"; values 2 "" preferred switchover; change "way back 1: affinity emptied" "$WK/new" 0 2; switched "way back 1"
  values 2 required preferred switchover; change "way back 2: the chart before" "$WK/old" 0 2; untouched "way back 2"
  [ -z "$(cl '{.spec.postgresql.synchronous}')" ] && [ "$(cl '{.spec.primaryUpdateMethod}')" = restart ] && pass "the chart before took the keys off" || fail "keys left on the Cluster: $(cl '{.spec.postgresql.synchronous}') $(cl '{.spec.primaryUpdateMethod}')"
}
row_h() {
  step "h. two instances: affinity set with restart and with switchover"
  values 2 required preferred restart; change "affinity set, restart" "$WK/new" 1 2; in_place "affinity set, restart"; R_PAUSE=$PAUSE
  values 2 "" preferred switchover; change "affinity emptied, switchover" "$WK/new" 0 2; switched "affinity emptied, switchover"
  values 2 required preferred switchover; change "affinity set, switchover" "$WK/new" 1 2; switched "affinity set, switchover"
  [ "$PAUSE" -lt "$R_PAUSE" ] && pass "switchover pauses writes for $PAUSE s, restart for $R_PAUSE s" || fail "switchover ($PAUSE s) is not shorter than restart ($R_PAUSE s)"
}
row_i2() {
  step "i2. back to one instance, then two steps"; values 2 "" "" switchover; change "preparation: no rule" "$WK/new" 0 2
  values 1 "" "" switchover; change "preparation: one instance" "$WK/new" 0 1; [ "$(cl '{.status.instances}')" = 1 ] || die "not one instance"
  values 2 "" preferred switchover; change "two steps, 1: instances, switchover, synchronous" "$WK/new" 0 2; untouched "two steps, 1"
  values 2 required preferred switchover; change "two steps, 2: affinity" "$WK/new" 1 2; switched "two steps, 2"; two_machines "afterwards"
}
row_a() {
  step "a. one instance with data -> two instances, affinity and synchronous, one upgrade, the operator's default method"
  local u p t t1; p=$(prim); u=$(pod_uid "$p"); t=$(ms); ev "before: $(uids); budget: $(budget)"
  values 2 required preferred; release "$WK/new" || die "the upgrade was refused"
  waitfor 240 ruled && healthy 2 1200 || { snap; die "the database is not healthy with two instances"; }
  t1=$(ms); kc_good "$t1" 600 || fail "sign-ins are not steady after the upgrade"
  report "one -> two instances with both keys" "$t" "$(ms)"
  echo "RESULT [a] healthy with two instances after $(( (t1 - t) / 1000 - 30 )) s, longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED"
  ev "after: $(uids); primary $(prim); $(sync_state); budget: $(budget); spec.affinity $(cl '{.spec.affinity}')"
  [ "$(pod_uid "$p")" != "$u" ] && pass "the first instance was replaced (as READ); the primary is $(prim), before $p" || fail "the first instance was NOT replaced: the reading of the source is wrong"
  kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=-1 2>/dev/null | jq -rR 'fromjson?|select((.msg//"")|test("Restarting primary|switchover|Recreating instance|needs to be restarted";"i"))|"\(.ts//"") \(.msg) \(.reason//"")"' | sort | uniq | tail -8 | sed 's/^/OPLOG [a] /'
  two_machines "after the upgrade"; data_same "after the upgrade"; none_lost "after the upgrade"
  case "$(sync_state)" in *":quorum]"|*":sync]") pass "the standby confirms the writes";; *) fail "the standby does not confirm the writes: $(sync_state)";; esac
}
row_b() {
  step "b. only one machine takes new pods: with and without the key"
  local c v n m
  for n in "${DBN[1]}" "${DBN[2]}"; do kc taint node "$n" crowd=full:NoSchedule >/dev/null; done
  for c in crowd-off crowd-on; do
    [ $c = crowd-on ] && v=required || v=""
    hm template "$c" "$WK/new" -n "$NS" -s templates/cluster-cnpg.yaml --set keycloak.ingress.enabled=false --set db.cloudnativepg.clusterName=$c --set db.cloudnativepg.instances=2 --set "db.cloudnativepg.imageName=$IMG" --set "db.cloudnativepg.affinity.podAntiAffinityType=$v" | kc -n "$NS" apply -f - >/dev/null || die "$c not accepted"
  done
  healthy 2 600 crowd-off && pass "control: without the key both instances are ready" || { snap; fail "control: without the key the database is not healthy"; }
  n=$(kc -n "$NS" get pods -l cnpg.io/cluster=crowd-off,cnpg.io/podRole=instance -o json | jq -r '[.items[].spec.nodeName]|"\(length) \(unique|join(","))"')
  [ "$n" = "2 ${DBN[0]}" ] && pass "control: without the key the crowded cluster puts both instances on one machine (${DBN[0]})" || fail "control: without the key the instances are on: $n; then the next line proves nothing"
  waiting() { kc -n "$NS" get pods -l cnpg.io/cluster=crowd-on -o json | jq -er '[.items[]|select(.status.phase=="Pending")|.metadata.name as $p|.status.conditions[]?|select(.type=="PodScheduled" and .status=="False" and .reason=="Unschedulable")|"\($p): \(.message)"]|first//empty'; }
  waitfor 60 waiting; sleep 30; m=$(waiting)
  case "$m" in *anti-affinity*) pass "with the key the second instance waits: $m";; *) snap; fail "with the key no instance waits for its own machine: [$m]";; esac
  [ "$(cl '{.status.readyInstances}' crowd-on)" = 1 ] && pass "with the key the first instance serves meanwhile" || fail "with the key ready instances: $(cl '{.status.readyInstances}' crowd-on)"
  for n in "${DBN[1]}" "${DBN[2]}"; do kc taint node "$n" crowd- >/dev/null; done
  healthy 2 900 crowd-on && two_machines "with the key, once another machine is free" crowd-on || { snap; fail "with the key the second instance does not come although machines are free"; }
  kc -n "$NS" delete "$CL" crowd-off crowd-on --wait=true --timeout=300s >/dev/null || fail "the two small databases were not deleted"
  crowd_gone() { [ -z "$(kc -n "$NS" get pods,pvc -l 'cnpg.io/cluster in (crowd-off,crowd-on)' -o name)" ]; }; waitfor 60 crowd_gone || fail "something of the two small databases is left"
}
row_c() {
  step "c. the primary's machine is drained"
  local p n t t1 rc b; healthy 2 600 || die "not healthy before the drain"; kc_good "$(ms)" 120
  p=$(prim); n=$(pod_node "$p"); b=$(budget); ev "before: primary $p on $n; budget: $b"
  t=$(ms); kc drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=900s > "$OUT/drain.log" 2>&1; rc=$?; t1=$(ms)
  [ $rc = 0 ] && pass "the drain finished after $(( (t1 - t) / 1000 )) s" || { tail -5 "$OUT/drain.log"; fail "the drain did not finish (exit $rc, $(( (t1 - t) / 1000 )) s)"; }
  ev "refused evictions during the drain: $(grep -c 'Cannot evict pod' "$OUT/drain.log")"
  healthy 2 900 && pass "two ready instances again with the machine still empty: $(uids)" || { snap; fail "no two instances while the machine is empty"; }
  kc_good "$(ms)" 300 || fail "sign-ins are not steady after the drain"; report "the drain" "$t" "$(ms)"
  [ "$(prim)" != "$p" ] && pass "another instance became the primary: $p -> $(prim)" || fail "the primary is still $p"
  [ -z "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o json | jq -r --arg n "$n" '.items[]|select(.spec.nodeName==$n)|.metadata.name')" ] && pass "no database pod is left on $n" || fail "a database pod is still on $n"
  ev "after: budget: $(budget)"; echo "RESULT [c] drain $(( (t1 - t) / 1000 )) s, longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED, budget before: $b, after: $(budget)"
  kc uncordon "$n" >/dev/null; two_machines "after the drain"; data_same "after the drain"; none_lost "after the drain"
}
operator_to_primary() { # the operator's pod runs on the primary's machine
  local n o; n=$(pod_node "$(prim)")
  for o in $(kc get nodes -o name | sed 's,node/,,'); do [ "$o" = "$n" ] || kc cordon "$o" >/dev/null; done
  kc -n cnpg-system patch deploy cnpg-cloudnative-pg --type json -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]' >/dev/null || fail "the operator's place could not be changed"
  kc -n cnpg-system rollout status deploy/cnpg-cloudnative-pg --timeout=300s >/dev/null || fail "the operator is not ready on the primary's machine"
  for o in $(kc get nodes -o name | sed 's,node/,,'); do [ "$o" = "$n" ] || kc uncordon "$o" >/dev/null; done
  sleep 30; [ "$(pod_node "$(prim)")" = "$n" ] && pass "the operator's pod is on the primary's machine $n" || fail "the primary moved meanwhile"
}
# The lease names the pod that leads: <pod>_<uuid>
OPL=app.kubernetes.io/name=cloudnative-pg; LEASE=db9c8771.cnpg.io
leader() { local h; h=$(kc -n cnpg-system get lease "$LEASE" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null); echo "${h%_*}"; }
op_node() { [ -n "$1" ] && kc -n cnpg-system get pod "$1" -o jsonpath='{.spec.nodeName}' 2>/dev/null; }
op_ready() { kc -n cnpg-system get pods -l "$OPL" -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True"))|.spec.nodeName]|"\(length) \(unique|length)"'; }
new_leader() { # <stopped node> <ms of the stop>
  local l n at; l=$(leader); n=$(op_node "$l"); at=$(kc -n cnpg-system get lease "$LEASE" -o jsonpath='{.spec.acquireTime}')
  [ -n "$n" ] && [ -n "$at" ] && [ "$n" != "$1" ] && pass "the other operator pod leads: $l on $n, $(( $(date -d "$at" +%s) - $2 / 1000 )) s after the stop" || fail "the operator that leads is [$l] on [$n], expected one that is not on $1"
}
operator_two() { # two operator pods on two machines, the one that leads on the primary's machine
  local p n m o l i; p=$(prim); n=$(pod_node "$p"); m=${SVN[0]}
  cat > "$WK/two.yaml" <<'YAML'
replicaCount: 2
affinity:
  podAntiAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
        labelSelector:
          matchLabels:
            app.kubernetes.io/name: cloudnative-pg
        matchLabelKeys:
          - pod-template-hash
tolerations:
  - key: role
    operator: Equal
    value: services
    effect: NoSchedule
YAML
  for o in $(kc get nodes -o name | sed 's,node/,,'); do [ "$o" = "$n" ] || [ "$o" = "$m" ] || kc cordon "$o" >/dev/null; done
  hm upgrade cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$CNPG_CHART_VERSION" --reset-values -n cnpg-system -f "$WK/two.yaml" --wait --timeout 8m > "$WK/cnpg-two.log" 2>&1 || { tail -20 "$WK/cnpg-two.log"; die "the operator with two pods"; }
  kc -n cnpg-system rollout status deploy/cnpg-cloudnative-pg --timeout=300s >/dev/null || die "the operator with two pods is not rolled out"
  [ "$(op_ready)" = "2 2" ] && pass "two ready operator pods on two machines" || fail "operator pods ready, machines: $(op_ready), expected 2 2"
  kc -n cnpg-system rollout restart deploy/cnpg-cloudnative-pg >/dev/null
  kc -n cnpg-system rollout status deploy/cnpg-cloudnative-pg --timeout=300s >/dev/null && [ "$(op_ready)" = "2 2" ] && pass "the operator's pods can be replaced with only two machines free, and are on two again" || fail "replacing the operator's pods with two machines free: ready, machines: $(op_ready)"
  for i in 1 2 3 4; do
    sleep 20; l=$(leader); [ "$(op_node "$l")" = "$n" ] && break
    [ "$i" = 4 ] || { echo "the operator that leads is ${l:-unknown}, not on $n: this pod is deleted ($i)"; [ -n "$l" ] && kc -n cnpg-system delete pod "$l" --ignore-not-found >/dev/null; kc -n cnpg-system rollout status deploy/cnpg-cloudnative-pg --timeout=300s >/dev/null; }
  done
  for o in $(kc get nodes -o name | sed 's,node/,,'); do kc uncordon "$o" >/dev/null; done
  sleep 30; l=$(leader); ev "operator pods: $(kc -n cnpg-system get pods -l "$OPL" -o json | jq -r '[.items[]|"\(.metadata.name)@\(.spec.nodeName)"]|join(", ")'); leads: $l"
  [ "$(op_ready)" = "2 2" ] && [ "$(op_node "$l")" = "$n" ] && [ "$(prim)" = "$p" ] && pass "the operator pod that leads is on the primary's machine $n" || die "not the case to measure: ready, machines $(op_ready); leader on [$(op_node "$l")], primary $p -> $(prim) on $n"
}
compare_operators() {
  echo "RESULT [g2] longest pause of writes: one operator pod $G_PAUSE s, two pods $PAUSE s"
  [ "$G_PAUSE" -ge 300 ] && pass "control: with one operator pod nobody took over for minutes" || fail "control: row g paused $G_PAUSE s, expected 300 or more: this run shows no difference"
  [ "$PAUSE" -ge 0 ] && [ "$PAUSE" -le 100 ] && pass "with two operator pods the pause is that of a loss without the operator (100 s at most)" || fail "with two operator pods the pause is $PAUSE s, expected 100 at most"
  local p; for p in $(kc -n cnpg-system get pods -l "$OPL" -o name); do kc -n cnpg-system logs "$p" --tail=20000 > "$OUT/operator-g2-$(basename "$p").log" 2>/dev/null; done
}
row_f() {
  step "f. back to the chart before with the same values, and forward again"
  local u t d; u=$(uids); t=$(ms)
  if ! release "$WK/old"; then fail "the chart before refuses values that carry the new keys"; return; fi
  pass "the chart before accepts the values with the new keys and ignores them"
  waitfor 240 unruled && healthy 2 1200 && pass "back: two ready instances without the required rule" || { snap; fail "back: not healthy, or the rule is still on the pods"; }
  kc_good "$(ms)" 600 || fail "back: sign-ins are not steady"; report "back to the chart before" "$t" "$(ms)"
  echo "RESULT [f] back: longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED; spec.affinity $(cl '{.spec.affinity}'), spec.postgresql.synchronous '$(cl '{.spec.postgresql.synchronous}')', $(sync_state)"
  ev "pods before: $u; after: $(uids)"; [ -z "$(cl '{.spec.postgresql.synchronous}')" ] && pass "back: replication is asynchronous again" || fail "back: the synchronous block is still there"
  [ "$(cl '{.spec.instances}')" = 2 ] && pass "back: still two instances" || fail "back: instances $(cl '{.spec.instances}')"
  data_same back; none_lost back
  step "f. forward again"; t=$(ms); release "$WK/new" || { fail "forward: refused"; return; }
  waitfor 240 ruled && healthy 2 1200 && pass "forward: two ready instances with the rule" || { snap; fail "forward: not healthy, or the rule is not on the pods"; }
  kc_good "$(ms)" 600 || fail "forward: sign-ins are not steady"; report "forward again" "$t" "$(ms)"
  echo "RESULT [f] forward: longest pause of writes $PAUSE s, failed sign-ins $KC_FAILED; $(sync_state)"
  two_machines forward; data_same forward; none_lost forward
}
case "$ROWS" in a|"a "*|i1|"i1 "*) ;; *) echo "the first row must be a or i1: they make the two instances"; exit 2;; esac
DONE=""; G_PAUSE=-1
for r in $ROWS; do
  ROW=$r; F0=$FAILS; [ "$r" = d1 ] || [ "$r" = d2 ] || [ "$r" = d3 ] || [ "$r" = d4 ] || [ "$r" = e1 ] || [ "$r" = e2 ] || [ "$r" = g ] || [ "$r" = g2 ] && step "$r"
  case $r in
    a) row_a;; b) row_b;; c) row_c;; f) row_f;; i1) row_i1;; i2) row_i2;; h) row_h;; j) row_j;;
    d1) stop_primary sync fast;;
    d2) stop_primary sync slow;;
    d3) durability ""; stop_primary async slow;;
    d4) stop_primary async fast;;
    e1) stop_standby async;;
    e2) durability preferred; stop_standby sync;;
    g) operator_to_primary; stop_primary sync fast; G_PAUSE=$PAUSE;;
    g2) operator_two; stop_primary sync fast; compare_operators;;
    *) fail "unknown row $r";;
  esac
  echo "ROW $r: $((FAILS - F0)) FAIL"; DONE="$DONE $r"
  kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=20000 > "$OUT/operator-$r.log" 2>/dev/null
done
ROW=end
fetch_writes; echo "the writer's errors, by kind:"; sed 's/^[0-9:]* //' "$OUT/write-errors.log" | sed 's/[0-9]\{1,3\}\.[0-9.]*/ADDR/g' | sort | uniq -c | sort -rn | head -12
echo "RESULT rows=[$DONE ] operator chart $CNPG_CHART_VERSION FAIL=$FAILS"
exit "$FAILS"
