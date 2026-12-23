#!/usr/bin/env bash
# Kind measurement of keycloak.update.strategy: how long does sign-in stay unanswered when the Keycloak image changes?
# The keycloak-operator and keycloak charts of THIS working tree plus CloudNativePG; a prober pod inside the cluster reads the realm's
# discovery document and asks for a token once a second through the Service; each "roll" changes the image with `helm upgrade` and
# is measured from the prober's log, the watcher's log of the pods and the operator's log.
#
#   hack/e2e/update-strategy.sh   (repo root; needs kind, kubectl, helm, jq, python3, docker)
#
# Env: OUT (artifact dir, ./out); PHASES (default "a c b d e f", in that order, see below); IMG_A, IMG_B (the two images
#      of the 26.8.3 phases; default the image of chart 0.14.0 and the working tree's); IMG_OLD_SERVER, IMG_NEW_SERVER (phase e, an
#      older and a newer server version: default upstream 26.6.3 and 26.8.3).
# Phases (one stack, run in this order):
#   a  strategy "" (nothing rendered, the operator's default), 1 instance, 3 rolls
#   c  strategy Auto set in the SAME helm upgrade as the new image, 1 roll
#   b  strategy Auto already set, 1 instance, 3 rolls
#   d  strategy Auto, 2 instances, 2 rolls; a refresh token taken before every roll is used again after it
#   f  provoke the long wait of the default strategy: the old pod's end held back by a finalizer (60 s; the same under Auto),
#      and the operator's connection to the API server cut for 20 s while the pod goes
#   e  a fresh database, Auto, an older server version then a newer one (does it choose to recreate?)
# Credentials are read in-cluster, kept in the prober pod and never printed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-update-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}
PREV_CHART_VERSION=${PREV_CHART_VERSION:-0.14.0}
PHASES=${PHASES:-"g f d e a c b"}   # h needs WORKERS=2: WORKERS=2 PHASES=h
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
REG=oci://ghcr.io/krateo-blueprints/charts
WATCH_PID=

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc exec -n "$NS" probe -- cat /tmp/probe.log > "$OUT/probe.log" 2>/dev/null
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get keycloak -A -o yaml > "$OUT/keycloak-cr.yaml" 2>&1
    kc -n "$NS" logs deploy/keycloak-operator > "$OUT/keycloak-operator-all.log" 2>&1
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }

step "kind cluster"
echo "start $(now); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
WORKERS=${WORKERS:-0}   # worker nodes next to the control plane (phase h needs 2)
{ echo "kind: Cluster"; echo "apiVersion: kind.x-k8s.io/v1alpha4"; echo "nodes:"; echo "  - role: control-plane"; for _ in $(seq 1 "$WORKERS"); do echo "  - role: worker"; done; } > "$WK/kind.yaml"
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --config "$WK/kind.yaml" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
IMG_B=${IMG_B:-$(hm show values "$WK/keycloak" | awk '/^  image: /{print $2}')}
IMG_A=${IMG_A:-$(hm show values "$REG/keycloak" --version "$PREV_CHART_VERSION" | awk '/^  image: /{print $2}')}
IMG_OLD_SERVER=${IMG_OLD_SERVER:-quay.io/keycloak/keycloak:26.6.3}
IMG_NEW_SERVER=${IMG_NEW_SERVER:-quay.io/keycloak/keycloak:26.8.3}
echo "EVIDENCE image A (chart $PREV_CHART_VERSION): $IMG_A"
echo "EVIDENCE image B (working tree): $IMG_B"
echo "EVIDENCE operator chart appVersion: $(hm show chart "$WK/operator" | awk '/^appVersion:/{print $2}')"

step "CloudNativePG chart $CNPG_CHART_VERSION"
hm repo add cnpg https://cloudnative-pg.github.io/charts > "$WK/repo.log" 2>&1 || { cat "$WK/repo.log"; exit 1; }
hm install cnpg cnpg/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_CHART_VERSION" || { fail "cloudnative-pg chart"; tail -20 "$WK/cnpg.log"; exit 1; }

step "keycloak-operator chart"
hm install keycloak-operator "$WK/operator" -n "$NS" --create-namespace --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 \
  && pass "keycloak-operator chart" || { fail "keycloak-operator chart"; tail -20 "$WK/op.log"; exit 1; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator Ready" || { fail "operator not Ready"; exit 1; }
# Measurement only: the operator logs nothing at INFO while it rolls Keycloak, so its own packages log at DEBUG for these runs.
kc -n "$NS" set env deploy/keycloak-operator QUARKUS_LOG_CATEGORY__ORG_KEYCLOAK_OPERATOR__LEVEL=DEBUG >/dev/null \
  && kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator Ready with DEBUG logging of org.keycloak.operator" || { fail "operator DEBUG logging"; exit 1; }

# kc_install <image> <instances> <strategy>
kc_values() { # prints --set arguments, one per line, for helm
  printf '%s\n' --set "keycloak.ingress.enabled=false" --set "keycloak.image=$1" --set "keycloak.instances=$2" --set "keycloak.update.strategy=$3"
  # an upstream image is not built for an optimized start: the operator would start it with --optimized and it would not start
  case "$1" in ghcr.io/krateo-blueprints/*) ;; *) printf '%s\n' --set "keycloak.startOptimized=false" ;; esac
}
CUR_IMG=; CUR_N=; CUR_S=
kc_helm() { # kc_helm <install|upgrade> <image> <instances> <strategy>
  local verb=$1; CUR_IMG=$2; CUR_N=$3; CUR_S=$4
  kc_values "$2" "$3" "$4" | xargs -d '\n' helm --kubeconfig "$KCFG" "$verb" keycloak "$WK/keycloak" -n "$NS" > "$WK/kc-$verb.log" 2>&1
}
kc_settled() { # CR Ready, no rolling update, every pod on CUR_IMG and ready
  kc -n "$NS" get keycloak keycloak -o json | jq -e '([.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length)==1 and ([.status.conditions[]?|select(.type=="RollingUpdate" and .status=="True")]|length)==0' >/dev/null || return 1
  kc -n "$NS" get sts keycloak -o json | jq -e --argjson n "$CUR_N" '.spec.replicas==$n and .status.readyReplicas==$n and .status.updatedReplicas==$n and .status.replicas==$n' >/dev/null || return 1
  local imgs; imgs=$(kc -n "$NS" get pods -o json | jq -r '[.items[]|select((.metadata.name|test("^keycloak-[0-9]+$")) and .metadata.deletionTimestamp==null)|.spec.containers[0].image]|unique|join(",")')
  [ "$imgs" = "$CUR_IMG" ]
}

step "keycloak chart first install: image A, 1 instance, strategy empty"
kc_helm install "$IMG_A" 1 "" && pass "keycloak chart installed" || { fail "keycloak chart"; tail -20 "$WK/kc-install.log"; exit 1; }
waitfor 80 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s && pass "CNPG cluster Ready" || { fail "CNPG not Ready"; exit 1; }
waitfor 90 kc_settled && pass "Keycloak Ready on image A" || { fail "Keycloak not settled"; kc -n "$NS" get pods,keycloak; kc -n "$NS" get sts keycloak -o json | jq -c .status; kc -n "$NS" get keycloak keycloak -o json | jq -c "[.status.conditions[]|{type,status}]"; exit 1; }
echo "EVIDENCE the CR renders update: $(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.update // "absent"')"

step "prober pod"
start_probe() {
  kc -n "$NS" delete pod probe --ignore-not-found --wait=true >/dev/null 2>&1
  kc -n "$NS" get svc keycloak-service >/dev/null 2>&1 || { fail "no Service keycloak-service"; kc -n "$NS" get svc; exit 1; }
cat > "$WK/probe.yaml" <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: probe
spec:
  containers:
    - name: probe
      image: alpine:3.21
      env:
        - name: KC_USER
          valueFrom: {secretKeyRef: {name: keycloak-bootstrap-admin, key: username}}
        - name: KC_PASS
          valueFrom: {secretKeyRef: {name: keycloak-bootstrap-admin, key: password}}
      command: ["/bin/sh", "-c"]
      args:
        - |
          apk add --no-cache curl jq >/dev/null 2>&1 || exit 1
          U=http://keycloak-service:8080/realms/master
          : > /tmp/probe.log
          while true; do
            t=$(date +%s)
            d=$(curl -s -m 2 -o /dev/null -w '%{http_code}' $U/.well-known/openid-configuration || true)
            k=$(curl -s -m 2 -o /dev/null -w '%{http_code}' -d client_id=admin-cli -d grant_type=password --data-urlencode "username=$KC_USER" --data-urlencode "password=$KC_PASS" $U/protocol/openid-connect/token || true)
            echo "$t ${d:-000} ${k:-000}" >> /tmp/probe.log
            sleep 1
          done
YAML
kc -n "$NS" apply -f "$WK/probe.yaml" >/dev/null
waitfor 40 kc -n "$NS" wait --for=condition=Ready pod/probe --timeout=5s && pass "prober running" || { fail "prober not running"; exit 1; }
  sleep 20
}
start_probe
echo "EVIDENCE prober before any roll: $(kc -n "$NS" exec probe -- sh -c 'tail -n 20 /tmp/probe.log | cut -d" " -f2,3 | sort | uniq -c | tr "\n" ";"')"

# session_take / session_check: a refresh token taken before the roll must still work after it
session_take() { kc -n "$NS" exec probe -- sh -c 'curl -s -m 5 -d client_id=admin-cli -d grant_type=password --data-urlencode "username=$KC_USER" --data-urlencode "password=$KC_PASS" http://keycloak-service:8080/realms/master/protocol/openid-connect/token | jq -r .refresh_token > /tmp/rt; [ -s /tmp/rt ] && [ "$(cat /tmp/rt)" != null ]'; }
session_check() { kc -n "$NS" exec probe -- sh -c 'curl -s -m 5 -o /dev/null -w "%{http_code}" -d client_id=admin-cli -d grant_type=refresh_token --data-urlencode "refresh_token=$(cat /tmp/rt)" http://keycloak-service:8080/realms/master/protocol/openid-connect/token'; }

# login_start / login_finish: the browser flow of the master realm's admin console, split in two: GET the login form (cookies kept, the form's
# action address kept), later POST the credentials to that address. Over http inside the cluster, so the cookies are sent by hand.
login_start() { kc -n "$NS" exec probe -- sh -c '
  P="http://keycloak-service:8080/realms/master/protocol/openid-connect/auth?client_id=security-admin-console&response_type=code&scope=openid&redirect_uri=https%3A%2F%2Fkeycloak.example.com%2Fadmin%2Fmaster%2Fconsole%2F"
  curl -s -m 10 -H "X-Forwarded-Proto: https" -H "X-Forwarded-Host: keycloak.example.com" -D /tmp/h1 -o /tmp/p1 "$P" || exit 1
  grep -i "^set-cookie:" /tmp/h1 | sed "s/^[^:]*: *//; s/;.*//" | tr "\n" ";" | sed "s/;\$//; s/;/; /g" > /tmp/ck
  grep -o "action=\"[^\"]*\"" /tmp/p1 | head -1 | sed "s/^action=\"//; s/\"\$//; s/&amp;/\&/g" > /tmp/act
  [ -s /tmp/act ] && [ -s /tmp/ck ]'; }
login_finish() { kc -n "$NS" exec probe -- sh -c '
  A=$(cat /tmp/act); A=$(echo "$A" | sed "s#^https://keycloak.example.com#http://keycloak-service:8080#")
  code=$(curl -s -m 10 -H "X-Forwarded-Proto: https" -H "X-Forwarded-Host: keycloak.example.com" -H "Cookie: $(cat /tmp/ck)" -D /tmp/h2 -o /tmp/p2 -w "%{http_code}" --data-urlencode "username=$KC_USER" --data-urlencode "password=$KC_PASS" "$A")
  if grep -qi "^location:.*code=" /tmp/h2; then echo "HTTP $code, signed in (redirected with a code)"
  else echo "HTTP $code, NOT signed in: $(sed "s/<[^>]*>/ /g" /tmp/p2 | tr -s " \n\t" " " | cut -c1-160)"; fi'; }

# roll <label> <expect-restart yes|no|any> <image> <instances> <strategy> [hook]   hook: a function started right after the helm upgrade
ROLL_N=0
roll() {
  local label=$1 img=$3 n=$4 strat=$5 hook=${6:-}
  ROLL_N=$((ROLL_N+1))
  step "roll $label: image -> ${img##*/}, instances $n, strategy '${strat}'"
  waitfor 60 kc_settled || { fail "[$label] not settled before the roll"; return 1; }
  session_take && echo "[$label] a refresh token was taken before the roll" || echo "[$label] no refresh token taken"
  login_start && echo "[$label] a person is in the middle of signing in: the login form was served before the roll" || echo "[$label] login form not served"
  local w="$OUT/watch-$label.log" t0 tend
  ( last=; while true; do
      cur=$(kc -n "$NS" get sts keycloak -o json 2>/dev/null | jq -r '"spec=\(.spec.replicas) status=\(.status.replicas) ready=\(.status.readyReplicas // 0) updated=\(.status.updatedReplicas // 0)"')
      pods=$(kc -n "$NS" get pods -o json 2>/dev/null | jq -r '[.items[]|select(.metadata.name!="probe")|"\(.metadata.name)/\(.metadata.uid[0:4])/\(if .metadata.deletionTimestamp then "terminating" else .status.phase end)/\(if ([.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length)>0 then "ready" else "notready" end)/\((.spec.containers[0].image|split(":")|last)[0:24])"]|sort|join(" ")')
      jobs=$(kc -n "$NS" get jobs -o json 2>/dev/null | jq -r '[.items[]|"job:\(.metadata.name)/active=\(.status.active // 0)/ok=\(.status.succeeded // 0)/failed=\(.status.failed // 0)"]|join(" ")')
      s="$cur | $pods | $jobs"
      [ "$s" != "$last" ] && echo "$(date +%s) $s" >> "$w"; last=$s
      for p in $(kc -n "$NS" get pods -o json 2>/dev/null | jq -r '.items[]|select(.metadata.ownerReferences[0].kind=="Job")|.metadata.name'); do
        kc -n "$NS" logs "$p" > "$WK/jl-$p" 2>/dev/null; [ -s "$WK/jl-$p" ] && cp "$WK/jl-$p" "$OUT/job-$label-$p.log"
      done
      sleep 1
    done ) & WATCH_PID=$!
  [ -n "$hook" ] && "$hook" pre
  t0=$(date +%s)
  kc_helm upgrade "$img" "$n" "$strat" || { fail "[$label] helm upgrade"; tail -10 "$WK/kc-upgrade.log"; kill $WATCH_PID 2>/dev/null; WATCH_PID=; return 1; }
  [ -n "$hook" ] && { "$hook" post & }
  local HOOK_PID=$!
  sleep 5
  local ok=0 i
  for i in $(seq 1 360); do kc_settled && { sleep 8; kc_settled && { ok=1; break; }; }; sleep 2; done
  tend=$(date +%s)
  sleep 15
  [ -n "$hook" ] && wait "$HOOK_PID" 2>/dev/null
  kill $WATCH_PID 2>/dev/null; wait $WATCH_PID 2>/dev/null; WATCH_PID=
  [ "$ok" = 1 ] && pass "[$label] settled on the new image after $((tend-t0)) s" || fail "[$label] not settled after $((tend-t0)) s"
  echo "[$label] session after the roll: refresh token answers $(session_check)"
  echo "[$label] the person who started to sign in before the roll submits the form now: $(login_finish)"
  kc exec -n "$NS" probe -- cat /tmp/probe.log > "$OUT/probe.log" 2>/dev/null
  kc -n "$NS" logs deploy/keycloak-operator --since-time="$(date -u -d "@$t0" +%Y-%m-%dT%H:%M:%SZ)" > "$OUT/operator-$label.log" 2>&1
  python3 - "$label" "$t0" "$tend" "$OUT/probe.log" "$w" "$OUT/operator-$label.log" <<'PY'
import sys, re
label, t0, tend, probe, watch, oplog = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
rows = []
for l in open(probe):
    p = l.split()
    if len(p) == 3 and p[0].isdigit():
        rows.append((int(p[0]), p[1], p[2]))
win = [r for r in rows if t0 - 3 <= r[0] <= tend + 20]
def gaps(col):
    ok = [r[0] for r in win if r[col] == "200"]
    bad = [r for r in win if r[col] != "200"]
    nbad = len(bad)
    if not bad: return nbad, 0, None, None
    # longest stretch between two answered requests
    best = 0; b0 = b1 = None
    for a, b in zip(ok, ok[1:]):
        if b - a > best: best, b0, b1 = b - a, a, b
    return nbad, best, b0, b1
for name, col in (("discovery", 1), ("token", 2)):
    n, g, a, b = gaps(col)
    codes = {}
    for r in win:
        codes[r[col]] = codes.get(r[col], 0) + 1
    print(f"RESULT [{label}] {name}: {n} failed of {len(win)} requests, codes {codes}, longest time between two answers {g} s" + (f" (from +{a-t0} s to +{b-t0} s after the helm upgrade)" if a else ""))
print(f"RESULT [{label}] helm upgrade to settled: {tend - t0} s")
print(f"WATCH [{label}] pod and StatefulSet changes (seconds after the helm upgrade):")
for l in open(watch):
    t, rest = l.split(" ", 1)
    print(f"  +{int(t)-t0:4d} s  {rest.rstrip()}")
import datetime
def off(line):
    m = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)", line)
    return int(datetime.datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").replace(tzinfo=datetime.timezone.utc).timestamp()) - t0 if m else None
first = {}
for l in open(oplog):
    for k in ("scaling down", "scaling up", "Creating Update Job", "Rolling Update not possible", "Error reconciling"):
        if k in l and k not in first and off(l) is not None: first[k] = off(l)
print(f"OPERATOR [{label}] first lines (seconds after the helm upgrade): " + ", ".join(f"{k}: +{v} s" for k, v in first.items()))
keys = re.compile(r"update|strateg|scal|replica|recreat|job|compat|image|rolling|stateful|revision|watch|connect|error|warn", re.I)
print(f"OPERATOR [{label}] log lines at the turning points:")
n = 0
for l in open(oplog):
    if keys.search(l) and "Hash is equals" not in l:
        print("  " + l.rstrip()[:260]); n += 1
        if n >= 70: print("  ..."); break
PY
  for f in "$OUT"/job-"$label"-*.log; do [ -f "$f" ] && { echo "JOB [$label] log of ${f##*/} (last 12 lines):"; tail -12 "$f" | sed 's/^/  /'; }; done
  echo "JOB [$label] jobs now: $(kc -n "$NS" get jobs -o json | jq -c '[.items[]|{name:.metadata.name,succeeded:(.status.succeeded//0),failed:(.status.failed//0)}]')"
}

has() { case " $PHASES " in *" $1 "*) return 0;; *) return 1;; esac; }
other() { [ "$CUR_IMG" = "$IMG_A" ] && echo "$IMG_B" || echo "$IMG_A"; }

has a && { step "PHASE a: strategy empty, 1 instance, 3 rolls"
  for i in 1 2 3; do roll "a$i" any "$(other)" 1 ""; done; }
has c && { step "PHASE c: Auto and the new image in the same upgrade"
  roll "c1" any "$(other)" 1 Auto
  echo "EVIDENCE the CR renders update: $(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.update // "absent"')"; }
has b && { step "PHASE b: Auto already set, 1 instance, 3 rolls"
  for i in 1 2 3; do roll "b$i" any "$(other)" 1 Auto; done; }
has d && { step "PHASE d: Auto, 2 instances"
  roll "d0-scale" any "$CUR_IMG" 2 Auto
  for i in 1 2; do roll "d$i" any "$(other)" 2 Auto; done
  roll "d-back" any "$CUR_IMG" 1 Auto; }

terminating() { kc -n "$NS" get pod keycloak-0 -o json 2>/dev/null | jq -e '.metadata.deletionTimestamp' >/dev/null 2>&1; }
add_finalizer() {
  kc -n "$NS" patch pod keycloak-0 --type merge -p '{"metadata":{"finalizers":["test.example.com/hold"]}}' >/dev/null 2>&1
  kc -n "$NS" get pod keycloak-0 -o json | jq -e '.metadata.finalizers|index("test.example.com/hold")' >/dev/null && echo "HOOK finalizer set on keycloak-0 before the upgrade" || echo "HOOK FINALIZER NOT SET"
}
wait_terminating() { local t=0; until terminating; do sleep 0.2; t=$((t+1)); [ $t -gt 1500 ] && return 1; done; echo "HOOK the old pod is terminating at $(date +%s)"; }
drop_finalizer() { kc -n "$NS" patch pod keycloak-0 --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; echo "HOOK finalizer removed at $(date +%s)"; }
# the end of keycloak-0 is held for $HOLD s by a finalizer added BEFORE the upgrade
hold_finalizer() {
  [ "$1" = pre ] && { add_finalizer; return; }
  wait_terminating || return; sleep "$HOLD"; drop_finalizer
}
# the old pod's end is held by a finalizer, and the operator's packets to the API server are dropped on the node (a silent stall,
# no reset) from 5 s after the pod starts terminating for $CUT s; the finalizer goes at $FREE s into the cut, while the operator cannot see it
cut_hold() {
  [ "$1" = pre ] && { add_finalizer; return; }
  local node=$NAME-control-plane ip
  wait_terminating || return
  sleep 5
  ip=$(kc -n "$NS" get pod -l app.kubernetes.io/name=keycloak-operator -o jsonpath='{.items[0].status.podIP}')
  docker exec "$node" iptables -I INPUT -s "$ip" -p tcp --dport 6443 -j DROP && echo "HOOK operator packets to the API server dropped at $(date +%s)"
  sleep "$FREE"; drop_finalizer
  sleep $((CUT-FREE))
  docker exec "$node" iptables -D INPUT -s "$ip" -p tcp --dport 6443 -j DROP && echo "HOOK operator packets allowed again at $(date +%s)"
}

# Silent loss of the operator's watch: DROP (both directions, no reset) of the operator pod's ESTABLISHED connections to the API server that
# exist at this moment, matched by source port; no rule for new connections, which keep working. The rules stay until $1 settles or 600 s are over.
CUTRULES=$WK/cutrules
cut_established() {
  local node=$NAME-control-plane ip n=0 peer port
  ip=$(kc -n "$NS" get pod -l app.kubernetes.io/name=keycloak-operator -o jsonpath='{.items[0].status.podIP}')
  : > "$CUTRULES"
  for peer in $(docker exec "$node" ss -Htn state established '( sport = :6443 )' | awk '{print $4}' | grep "^$ip:" ); do
    port=${peer##*:}
    docker exec "$node" iptables -I INPUT -s "$ip" -p tcp --sport "$port" --dport 6443 -j DROP && echo "-s $ip -p tcp --sport $port --dport 6443" >> "$CUTRULES"
    docker exec "$node" iptables -I OUTPUT -d "$ip" -p tcp --dport "$port" --sport 6443 -j DROP && echo "-d $ip -p tcp --dport $port --sport 6443" >> "$CUTRULES.out"
    n=$((n+1))
  done
  echo "HOOK $n established connections of the operator to the API server are dropped silently at $(date +%s); new connections are not touched"
}
uncut_established() {
  local node=$NAME-control-plane r
  while read -r r; do docker exec "$node" iptables -D INPUT $r 2>/dev/null; done < "$CUTRULES" 2>/dev/null
  while read -r r; do docker exec "$node" iptables -D OUTPUT $r 2>/dev/null; done < "$CUTRULES.out" 2>/dev/null
  : > "$CUTRULES"; : > "$CUTRULES.out"
  echo "HOOK silent drop removed at $(date +%s)"
}
wait_settled_or() { local t=0; until kc_settled; do sleep 2; t=$((t+2)); [ $t -ge "$1" ] && return; done; }
# g1/g2: right after the old pod starts to end (held by a finalizer for the moment), the established connections die, then the old pod goes
cut_at_scaledown() {
  [ "$1" = pre ] && { add_finalizer; : > "$CUTRULES.out"; return; }
  wait_terminating || return
  cut_established; drop_finalizer
  wait_settled_or 600; uncut_established
}
# g3/g4: the established connections die $BEFORE s before the roll starts, then the image changes
cut_before_roll() {
  [ "$1" = pre ] && { : > "$CUTRULES.out"; cut_established; sleep "$BEFORE"; echo "HOOK $BEFORE s with a dead watch, the image changes now ($(date +%s))"; return; }
  wait_settled_or 600; uncut_established
}
has g && { step "PHASE g: the operator's watch dies silently (established connections dropped, new ones work)"
  roll "g1-silent-at-scaledown-default" any "$(other)" 1 "" cut_at_scaledown
  roll "g2-silent-at-scaledown-auto" any "$(other)" 1 Auto cut_at_scaledown
  BEFORE=120; roll "g3-silent-before-roll-default" any "$(other)" 1 "" cut_before_roll
  BEFORE=120; roll "g4-silent-before-roll-auto" any "$(other)" 1 Auto cut_before_roll; }

# cgroup numbers of a pod's container: memory now, memory peak, CPU seconds used so far
cg() { local p=$1 cur peak cpu
  cur=$(kc -n "$NS" exec "$p" -- cat /sys/fs/cgroup/memory.current 2>/dev/null); peak=$(kc -n "$NS" exec "$p" -- cat /sys/fs/cgroup/memory.peak 2>/dev/null)
  cpu=$(kc -n "$NS" exec "$p" -- cat /sys/fs/cgroup/cpu.stat 2>/dev/null | awk '/^usage_usec/{print $2}')
  echo "$cur $peak $cpu"; }
mib() { awk -v b="$1" 'BEGIN{printf "%d", b/1048576}'; }
has h && { step "PHASE h: 2 instances over 2 workers: placement, memory and CPU, a person signing in, a drained node, the network policy"
  [ "$WORKERS" -ge 2 ] || { fail "phase h needs WORKERS=2"; exit 1; }
  roll "h0-two-instances" any "$CUR_IMG" 2 Auto
  echo "EVIDENCE nodes: $(kc get nodes -o json | jq -c '[.items[]|{name:.metadata.name,cpu:.status.allocatable.cpu,memory:.status.allocatable.memory}]')"
  echo "EVIDENCE placement by itself: $(kc -n "$NS" get pods -o json | jq -c '[.items[]|select(.metadata.name|test("^keycloak-[0-9]+$"))|{pod:.metadata.name,node:.spec.nodeName}]')"
  echo "EVIDENCE pod labels: $(kc -n "$NS" get pod keycloak-0 -o json | jq -c .metadata.labels)"
  echo "EVIDENCE the operator's own scheduling in the StatefulSet: $(kc -n "$NS" get sts keycloak -o json | jq -c '{topologySpreadConstraints:.spec.template.spec.topologySpreadConstraints, affinity:.spec.template.spec.affinity, resources:.spec.template.spec.containers[0].resources}')"
  echo "EVIDENCE PodDisruptionBudget: $(kc -n "$NS" get pdb keycloak -o json 2>&1 | jq -c '{spec:.spec,status:{expectedPods:.status.expectedPods,currentHealthy:.status.currentHealthy,disruptionsAllowed:.status.disruptionsAllowed}}' 2>&1)"
  # --- memory and CPU: the start, idle, 10 sign-ins a minute
  step "h1: what one instance uses"
  kc -n "$NS" delete pod probe --wait=true >/dev/null 2>&1
  kc -n "$NS" delete pod keycloak-1 --wait=true >/dev/null 2>&1
  waitfor 60 kc_settled
  S1=$(cg keycloak-1)
  echo "RESOURCES start (container start to Ready, a replaced pod, no traffic): memory now $(mib "$(echo "$S1"|cut -d' ' -f1)") MiB, peak $(mib "$(echo "$S1"|cut -d' ' -f2)") MiB, CPU used since start $(echo "$S1"|awk '{printf "%.1f", $3/1000000}') s"
  sleep 30; A0=$(cg keycloak-0); sleep 60; A1=$(cg keycloak-0)
  echo "RESOURCES idle over 60 s: memory $(mib "$(echo "$A1"|cut -d' ' -f1)") MiB, peak since its start $(mib "$(echo "$A1"|cut -d' ' -f2)") MiB, CPU $(awk -v a="$(echo "$A0"|cut -d' ' -f3)" -v b="$(echo "$A1"|cut -d' ' -f3)" 'BEGIN{printf "%.3f", (b-a)/60000000}') cores"
  kc -n "$NS" run load --image=alpine:3.21 --restart=Never --env="KC_USER=$(kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}'|base64 -d)" --env="KC_PASS=$(kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}'|base64 -d)" --command -- sh -c 'apk add --no-cache curl >/dev/null 2>&1; while true; do curl -s -m 5 -o /dev/null -d client_id=admin-cli -d grant_type=password --data-urlencode "username=$KC_USER" --data-urlencode "password=$KC_PASS" http://keycloak-service:8080/realms/master/protocol/openid-connect/token; sleep 6; done' >/dev/null 2>&1
  waitfor 30 kc -n "$NS" wait --for=condition=Ready pod/load --timeout=5s; sleep 40
  for p in keycloak-0 keycloak-1; do L0=$(cg $p); echo "$p $L0" > "$WK/l0-$p"; done; sleep 60
  for p in keycloak-0 keycloak-1; do L1=$(cg $p); L0=$(cat "$WK/l0-$p")
    echo "RESOURCES 10 sign-ins a minute over 60 s, $p (each sign-in a password grant through the Service; half of them land on each instance): memory $(mib "$(echo "$L1"|cut -d' ' -f1)") MiB, peak $(mib "$(echo "$L1"|cut -d' ' -f2)") MiB, CPU $(awk -v a="$(echo "$L0"|cut -d' ' -f3)" -v b="$(echo "$L1"|cut -d' ' -f3)" 'BEGIN{printf "%.3f", (b-a)/60000000}') cores"; done
  kc -n "$NS" delete pod load --wait=false >/dev/null 2>&1
  start_probe
  # --- an image change over 2 instances, with a person in the middle of signing in
  step "h2: image change, 2 instances, Auto; a person is signing in"
  roll "h2-two-instances-image" any "$(other)" 2 Auto
  # --- drain: both pods on one node, with and without the budget
  drain_case() { # <label> <pdb true|false>
    local label=$1 pdb=$2 node other_node
    kc_values "$CUR_IMG" 2 Auto | xargs -d '\n' helm --kubeconfig "$KCFG" upgrade keycloak "$WK/keycloak" -n "$NS" --set "keycloak.podDisruptionBudget.enabled=$pdb" > "$WK/pdb.log" 2>&1 || { fail "[$label] helm upgrade"; return; }
    waitfor 60 kc_settled
    echo "EVIDENCE [$label] PodDisruptionBudget present: $(kc -n "$NS" get pdb keycloak -o name 2>&1 | head -1)"
    node=$(kc get nodes -o json | jq -r '[.items[]|select(.metadata.labels["node-role.kubernetes.io/control-plane"]==null)|.metadata.name]|.[0]')
    other_node=$(kc get nodes -o json | jq -r '[.items[]|select(.metadata.labels["node-role.kubernetes.io/control-plane"]==null)|.metadata.name]|.[1]')
    kc cordon "$other_node" >/dev/null; kc -n "$NS" delete pod keycloak-0 keycloak-1 --wait=true >/dev/null 2>&1
    waitfor 90 kc_settled; kc uncordon "$other_node" >/dev/null
    echo "EVIDENCE [$label] both Keycloak pods on: $(kc -n "$NS" get pods -o json | jq -c '[.items[]|select(.metadata.name|test("^keycloak-[0-9]+$"))|.spec.nodeName]')"
    sleep 20
    local t0 tend; t0=$(date +%s)
    ( kc drain "$node" --pod-selector=app=keycloak --ignore-daemonsets --delete-emptydir-data --timeout=300s > "$OUT/drain-$label.log" 2>&1; echo "drain exit $?" >> "$OUT/drain-$label.log" ) &
    local dp=$!
    for _ in $(seq 1 100); do kc_settled && [ $(( $(date +%s) - t0 )) -gt 15 ] && break; sleep 2; done
    wait $dp; tend=$(date +%s); sleep 15
    kc uncordon "$node" >/dev/null
    kc exec -n "$NS" probe -- cat /tmp/probe.log > "$OUT/probe.log" 2>/dev/null
    python3 - "$label" "$t0" "$tend" "$OUT/probe.log" <<'PY'
import sys
label, t0, tend, probe = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
rows = [tuple(l.split()) for l in open(probe) if len(l.split()) == 3 and l.split()[0].isdigit()]
win = [(int(a), b, c) for a, b, c in rows if t0 - 3 <= int(a) <= tend + 20]
for name, col in (("discovery", 1), ("token", 2)):
    ok = [r[0] for r in win if r[col] == "200"]; bad = sum(1 for r in win if r[col] != "200")
    gap = max([b - a for a, b in zip(ok, ok[1:])] or [0])
    print(f"RESULT [{label}] {name}: {bad} failed of {len(win)} requests, longest time between two answers {gap} s")
PY
    echo "DRAIN [$label] drain output (last lines):"; tail -8 "$OUT/drain-$label.log" | sed 's/^/  /'
  }
  drain_case "h3-drain-with-budget" true
  drain_case "h4-drain-without-budget" false
  # --- the operator's NetworkPolicy narrowed: do the two pods still find each other
  step "h5: keycloak.networkPolicy set, a pod replaced, the cluster view"
  kc -n "$NS" label pod probe app=probe-client --overwrite >/dev/null
  kc_values "$CUR_IMG" 2 Auto | xargs -d '\n' helm --kubeconfig "$KCFG" upgrade keycloak "$WK/keycloak" -n "$NS" --set "keycloak.networkPolicy.http[0].podSelector.matchLabels.app=probe-client" > "$WK/np.log" 2>&1 && pass "networkPolicy.http set to the probe pod only" || fail "networkPolicy upgrade"
  sleep 15; kc -n "$NS" delete pod keycloak-1 --wait=true >/dev/null 2>&1; waitfor 60 kc_settled; sleep 20
  echo "EVIDENCE NetworkPolicies: $(kc -n "$NS" get networkpolicy -o name | tr '\n' ' ')"
  echo "EVIDENCE cluster view lines of keycloak-0 (last 2): $(kc -n "$NS" logs keycloak-0 2>/dev/null | grep -E 'Received new cluster view' | tail -2 | sed 's/.*Received new cluster view/Received new cluster view/' | tr '\n' '|')"
  echo "EVIDENCE a client that is not listed: $(kc -n "$NS" run other --image=alpine:3.21 --restart=Never --rm -i --command -- sh -c 'apk add --no-cache curl >/dev/null 2>&1; curl -s -m 5 -o /dev/null -w "%{http_code}" http://keycloak-service:8080/realms/master || true' 2>&1 | tail -1) (000 = timed out, so the policy is enforced)"
  echo "EVIDENCE the listed probe pod still gets: $(kc -n "$NS" exec probe -- sh -c 'tail -n 5 /tmp/probe.log | cut -d" " -f2,3 | sort | uniq -c | tr "\n" ";"')"
}

has f && { step "PHASE f: provoke the long wait of the default strategy"
  HOLD=60; roll "f1-hold60-default" any "$(other)" 1 "" hold_finalizer
  HOLD=60; roll "f2-hold60-auto" any "$(other)" 1 Auto hold_finalizer
  CUT=30; FREE=10; roll "f3-cut30-default" any "$(other)" 1 "" cut_hold
  CUT=90; FREE=15; roll "f4-cut90-default" any "$(other)" 1 "" cut_hold
  CUT=30; FREE=10; roll "f5-cut30-auto" any "$(other)" 1 Auto cut_hold; }

has e && { step "PHASE e: a fresh database, Auto, an older server version then a newer one"
  # the database of the 26.8.3 phases has been migrated and cannot serve an older server: delete the CNPG Cluster and its volumes too
  hm uninstall keycloak -n "$NS" --wait > "$WK/un.log" 2>&1
  kc -n "$NS" delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1
  kc -n "$NS" delete pvc --all --wait=true --timeout=300s >/dev/null 2>&1
  echo "EVIDENCE after the clean-up: $(kc -n "$NS" get cluster.postgresql.cnpg.io,pvc,pods -o name | tr '\n' ' ')"
  kc_helm install "$IMG_OLD_SERVER" 1 Auto && pass "installed on ${IMG_OLD_SERVER##*/}" || { fail "install old server"; tail -10 "$WK/kc-install.log"; }
  waitfor 80 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s
  waitfor 120 kc_settled && pass "Keycloak Ready on ${IMG_OLD_SERVER##*/}" || { fail "old server not settled"; kc -n "$NS" get pods,keycloak
    echo "DIAG pod log (previous container, last 40 lines):"; kc -n "$NS" logs keycloak-0 --previous --tail=40 2>&1 | cut -c1-300
    echo "DIAG pod args: $(kc -n "$NS" get pod keycloak-0 -o json | jq -c '[.spec.containers[0].args[]?, .spec.containers[0].command[]?]')"; exit 1; }
  start_probe
  roll "e1-minor-26.6-to-26.8" any "$IMG_NEW_SERVER" 1 Auto; }

echo; echo "SUMMARY FAILS=$FAILS"
exit "$FAILS"
