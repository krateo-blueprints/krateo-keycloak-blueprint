#!/usr/bin/env bash
# Kind end-to-end of the default Krateo Keycloak image: the keycloak-operator and keycloak charts from THIS working tree
# plus CloudNativePG (the default db.provider), in two arms:
#   root  - chart defaults: the pinned image, startOptimized true, served at the root
#   path  - keycloak.http.relativePath=/keycloak: startOptimized false, served under /keycloak
# Each arm asserts the pod runs the pinned digest, discovery answers 200, the master admin console and login page are
# served, and the `krateo` theme is listed for login, email and account in /admin/serverinfo.
#
#   hack/e2e/image.sh            (from the repo root; needs kind, kubectl, helm, jq, curl, python3, docker)
#
# Env: OUT (artifact dir, ./out). Credentials are read in-cluster into files of mode 600 and never printed.
# Exit status: the number of FAILed lines.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-image-e2e}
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
PUBLIC=https://keycloak.example.com
PF_PID=
# The operator chart grants RBAC in its own release namespace only, so both arms run there, one after the other.
NS=keycloak-system

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get keycloak -A -o yaml > "$OUT/keycloak-cr.yaml" 2>&1
    if [ $rc != 0 ] || [ $FAILS != 0 ]; then
      kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -150 > "$OUT/events.txt"
      kc -n keycloak-system logs deploy/keycloak-operator --tail=120 > "$OUT/keycloak-operator.log" 2>&1
      kc -n "$NS" logs keycloak-0 --tail=200 > "$OUT/keycloak.log" 2>&1
    fi
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

step "kind cluster"
echo "start $(now); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
DEFAULT_IMAGE=$(hm show values "$WK/keycloak" | awk '/^  image: /{print $2}')
DIGEST=${DEFAULT_IMAGE##*@}
echo "default image: $DEFAULT_IMAGE"
case "$DEFAULT_IMAGE" in ghcr.io/krateo-blueprints/krateo-keycloak:*@sha256:*) pass "chart default image is the Krateo image pinned by digest";; *) fail "chart default image is not tag@digest: $DEFAULT_IMAGE"; exit 1;; esac

step "CloudNativePG chart $CNPG_CHART_VERSION"
hm repo add cnpg https://cloudnative-pg.github.io/charts > "$WK/repo.log" 2>&1 || { cat "$WK/repo.log"; exit 1; }
hm install cnpg cnpg/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_CHART_VERSION" || { fail "cloudnative-pg chart"; tail -20 "$WK/cnpg.log"; exit 1; }

step "keycloak-operator chart"
hm install keycloak-operator "$WK/operator" -n keycloak-system --create-namespace \
  --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 \
  && pass "keycloak-operator chart" || { fail "keycloak-operator chart"; tail -20 "$WK/op.log"; exit 1; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" \
  || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }

step "a second installation of the operator chart is refused, the first is untouched"
first_ids() { kc get clusterrole,clusterrolebinding,crd -o json | jq -r '.items[]|select(.metadata.annotations["meta.helm.sh/release-name"]=="keycloak-operator")|[.kind,.metadata.name,.metadata.uid,.metadata.resourceVersion,.metadata.annotations["meta.helm.sh/release-namespace"]]|@tsv' | sort; }
first_ids > "$WK/op-first.txt"
[ "$(wc -l < "$WK/op-first.txt")" -ge 6 ] && pass "control: the first installation's cluster objects are listed ($(wc -l < "$WK/op-first.txt"))" || fail "control: only $(wc -l < "$WK/op-first.txt") cluster objects listed"
if hm install second-operator "$WK/operator" -n second-operator --create-namespace --take-ownership > "$WK/op2.log" 2>&1; then
  fail "the second installation was accepted"
elif grep -qF 'The Keycloak operator is already installed in this cluster. One is enough for the whole cluster: use that one and delete this installation. Your platform team can see where it is in the annotations of the ClusterRole keycloak-operator-clusterrole.' "$WK/op2.log"; then
  pass "the second installation is refused and the message says where to look"
else fail "the second installation failed with another message"; tail -5 "$WK/op2.log"; fi
where=$(kc get clusterrole keycloak-operator-clusterrole -o json | jq -r '.metadata.annotations|"\(."meta.helm.sh/release-namespace")/\(."meta.helm.sh/release-name")"')
[ "$where" = keycloak-system/keycloak-operator ] && pass "the annotations of that ClusterRole name the first installation" || fail "the annotations of that ClusterRole say: $where"
first_ids > "$WK/op-after.txt"
cmp -s "$WK/op-first.txt" "$WK/op-after.txt" && pass "the first installation's cluster objects are unchanged" || { fail "the first installation's cluster objects changed"; diff "$WK/op-first.txt" "$WK/op-after.txt"; }
hm upgrade keycloak-operator "$WK/operator" -n keycloak-system --reset-then-reuse-values > "$WK/op3.log" 2>&1 \
  && pass "the first installation can still be upgraded" || { fail "upgrade of the first installation"; tail -5 "$WK/op3.log"; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready after the upgrade" || fail "operator not Ready after the upgrade"

# arm <namespace> <relative path or ""> <expected startOptimized> <helm --set args...>
arm() {
  local ns=$1 rp=$2 want=$3; shift 3
  local base="" t0 t1
  [ -n "$rp" ] && base=$rp
  step "arm $ns (namespace $NS): chart defaults${rp:+ + relativePath $rp}"
  t0=$(date -u +%s)
  hm install keycloak "$WK/keycloak" -n "$NS" --set keycloak.ingress.enabled=false "$@" > "$WK/kc-$ns.log" 2>&1 \
    && pass "[$ns] keycloak chart installed" || { fail "[$ns] keycloak chart"; tail -20 "$WK/kc-$ns.log"; return 1; }
  waitfor 60 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s \
    && pass "[$ns] CNPG cluster Ready" || { fail "[$ns] CNPG cluster not Ready"; kc -n "$NS" get cluster,pods; return 1; }
  waitfor 180 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s \
    && pass "[$ns] Keycloak CR Ready" || { fail "[$ns] Keycloak CR not Ready"; kc -n "$NS" get pods,keycloak; return 1; }
  t1=$(date -u +%s)
  # container start to Ready, from the pod's own timestamps (the image pull is not included)
  start=$(kc -n "$NS" get pod keycloak-0 -o json | jq -r '.status.containerStatuses[0].state.running.startedAt')
  ready=$(kc -n "$NS" get pod keycloak-0 -o json | jq -r '.status.conditions[]|select(.type=="Ready")|.lastTransitionTime')
  echo "DURATION [$ns] (first pod) containerStarted=$start ready=$ready seconds=$(( $(date -u -d "$ready" +%s) - $(date -u -d "$start" +%s) )) (chart install to Keycloak CR Ready: $((t1-t0))s)"
  kc -n "$NS" logs keycloak-0 2>/dev/null | grep -E 'Keycloak [0-9.]+ .* started in|Updating the configuration and installing your custom providers|Server configuration updated and persisted' | sed 's/^/[log] /' | head -5
  # Observed: the operator may roll the StatefulSet once shortly after the first Ready. Let it settle (and say so) so the
  # assertions read the final pod; when it happened, print what the two StatefulSet revisions differ in.
  local uid0 uid1
  uid0=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.metadata.uid}')
  sleep 45
  waitfor 120 kc -n "$NS" wait --for=condition=Ready pod/keycloak-0 --timeout=5s
  uid1=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.metadata.uid}')
  if [ "$uid0" != "$uid1" ]; then
    echo "NOTE [$ns] the operator replaced pod keycloak-0 after the first Ready (rolling update); StatefulSet revisions differ in:"
    kc -n "$NS" get controllerrevision -o json | jq '[.items|sort_by(.revision)|.[]|.data.spec.template]|[.[0],.[-1]]' > "$OUT/revisions-$ns.json"
    python3 - "$OUT/revisions-$ns.json" <<'PY'
import json, sys
a, b = json.load(open(sys.argv[1]))
def flat(o, p=""):
    if isinstance(o, dict):
        for k, v in o.items(): yield from flat(v, f"{p}.{k}")
    elif isinstance(o, list):
        for i, v in enumerate(o): yield from flat(v, f"{p}[{i}]")
    else: yield p, o
fa, fb = dict(flat(a)), dict(flat(b))
for k in sorted(set(fa) | set(fb)):
    if fa.get(k) != fb.get(k) and "ASSWORD" not in str(k).upper(): print(f"  {k}: {str(fa.get(k))[:120]!r} -> {str(fb.get(k))[:120]!r}")
PY
  fi

  # --- assertions on the object model
  local cr spec_so image_id args start ready
  spec_so=$(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.startOptimized')
  [ "$spec_so" = "$want" ] && pass "[$ns] spec.startOptimized is $want" || fail "[$ns] spec.startOptimized is $spec_so, want $want"
  args=$(kc -n "$NS" get pod keycloak-0 -o json | jq -r '[.spec.containers[0].args[]?, .spec.containers[0].command[]?]|join(" ")')
  echo "[$ns] container command/args: $args"
  if [ "$want" = true ]; then
    case " $args " in *" --optimized "*) pass "[$ns] the server starts with --optimized";; *) fail "[$ns] the server does not start with --optimized";; esac
  else
    case " $args " in *" --optimized "*) fail "[$ns] the server starts with --optimized, want a re-augmenting start";; *) pass "[$ns] the server starts without --optimized";; esac
  fi
  image_id=$(kc -n "$NS" get pod keycloak-0 -o json | jq -r '.status.containerStatuses[0].imageID')
  case "$image_id" in *"$DIGEST") pass "[$ns] the pod runs the pinned digest ($DIGEST)";; *) fail "[$ns] pod imageID $image_id does not end in $DIGEST";; esac

  # --- the CR repeats the baked build option, so the operator has no complaint and creates a ServiceMonitor where it can
  local conds mo klog
  kc -n "$NS" get keycloak keycloak -o json > "$WK/cr-$ns.json"
  mo=$(jq -c '[.spec.additionalOptions[]?|select(.name=="metrics-enabled")|.value]' "$WK/cr-$ns.json")
  [ "$mo" = '["true"]' ] && pass "[$ns] spec.additionalOptions carries metrics-enabled=true exactly once" || fail "[$ns] metrics-enabled in spec.additionalOptions is $mo, want [\"true\"]"
  # keycloak.outgoingHttp: the default limit for connecting reaches the server, as the one variable of that name in the pod
  mo=$(kc -n "$NS" get pod keycloak-0 -o json | jq -c '[.spec.containers[0].env[]|select(.name=="KC_SPI_CONNECTIONS_HTTP_CLIENT__DEFAULT__ESTABLISH_CONNECTION_TIMEOUT_MILLIS")|.value]')
  [ "$mo" = '["5000"]' ] && pass "[$ns] the pod gets the limit for outgoing connections (5000 ms)" || fail "[$ns] the limit for outgoing connections in the pod is $mo, want [\"5000\"]"
  # positive control: the conditions were read (a non-empty list holding Ready=True), so an empty answer below means "absent"
  conds=$(jq -r '[.status.conditions[]?]|length' "$WK/cr-$ns.json")
  jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' "$WK/cr-$ns.json" >/dev/null \
    && pass "[$ns] control: the Keycloak CR conditions were read ($conds conditions, Ready=True)" || fail "[$ns] control: no Ready=True condition in the Keycloak CR ($conds conditions)"
  echo "[$ns] CR conditions: $(jq -c '[.status.conditions[]?|{type,status,message}]' "$WK/cr-$ns.json" | cut -c1-600)"
  if jq -e '[.status.conditions[]?|select(.type=="HasErrors" and ((.message // "")|test("metrics-enabled")))]|length==0' "$WK/cr-$ns.json" >/dev/null; then
    pass "[$ns] no HasErrors condition mentions metrics-enabled"
  else fail "[$ns] a HasErrors condition mentions metrics-enabled: $(jq -c '[.status.conditions[]|select(.type=="HasErrors")|.message]' "$WK/cr-$ns.json")"; fi
  # the server log: read in full, with a positive control that it is the real log (it holds the startup line)
  klog="$WK/klog-$ns.txt"
  kc -n "$NS" logs keycloak-0 > "$klog" 2>&1
  if [ -s "$klog" ] && grep -qE 'Keycloak [0-9.]+ .* started in' "$klog"; then
    pass "[$ns] control: the keycloak pod log was read ($(wc -l < "$klog") lines, holds the started line)"
    if grep -q 'build time options have values that differ from what is persisted' "$klog"; then
      fail "[$ns] the keycloak pod log reports build-time options that differ from the persisted ones: $(grep -m1 'build time options have values that differ' "$klog" | cut -c1-300)"
    else pass "[$ns] the keycloak pod log has no build-time-options-differ line"; fi
  else fail "[$ns] control: the keycloak pod log is empty or lacks the started line, the absence check proves nothing"; fi
  cp "$klog" "$OUT/keycloak-$ns.log"

  # --- assertions over HTTP (port-forward; the admin credentials stay in files of mode 600)
  local port=$((18080 + RANDOM % 500)); local u="http://127.0.0.1:$port"
  local mport=$((port + 1000))
  kc -n "$NS" port-forward pod/keycloak-0 "$port":8080 "$mport":9000 > "$WK/pf-$ns.log" 2>&1 & PF_PID=$!
  waitfor 12 curl -s -o /dev/null "$u$base/realms/master" || { fail "[$ns] port-forward did not come up"; cat "$WK/pf-$ns.log"; return 1; }
  local code
  code=$(curl -s -o "$WK/disc-$ns.json" -w '%{http_code}' "$u$base/realms/master/.well-known/openid-configuration")
  [ "$code" = 200 ] && pass "[$ns] GET $base/realms/master/.well-known/openid-configuration -> 200" || fail "[$ns] discovery -> $code"
  local iss; iss=$(jq -r '.issuer' "$WK/disc-$ns.json" 2>/dev/null)
  [ "$iss" = "$PUBLIC$base/realms/master" ] && pass "[$ns] issuer is $iss" || fail "[$ns] issuer is '$iss', want $PUBLIC$base/realms/master"
  code=$(curl -s -o "$WK/console-$ns.html" -w '%{http_code}' "$u$base/admin/master/console/")
  grep -qi 'keycloak' "$WK/console-$ns.html" && [ "$code" = 200 ] && pass "[$ns] master admin console served (200)" || fail "[$ns] admin console -> $code"
  # the authorization endpoint redirects to the login form: follow by hand, mapping the public host to the port-forward
  local url="$u$base/realms/master/protocol/openid-connect/auth?client_id=security-admin-console&response_type=code&scope=openid&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256&redirect_uri=$PUBLIC$base/admin/master/console/" loc hop
  : > "$WK/jar-$ns"
  for hop in 1 2 3 4 5; do
    code=$(curl -s -c "$WK/jar-$ns" -b "$WK/jar-$ns" -o "$WK/login-$ns.html" -D "$WK/h-$ns" -w '%{http_code}' "$url")
    case "$code" in 3??) loc=$(awk 'tolower($1)=="location:"{sub(/\r$/,"");print $2}' "$WK/h-$ns"); url=${loc/#$PUBLIC/$u};; *) break;; esac
  done
  grep -q 'name="username"\|id="username"' "$WK/login-$ns.html" && [ "$code" = 200 ] && pass "[$ns] master login page served with the username field (200)" || fail "[$ns] login page -> $code (last location: ${loc:-none})"
  # metrics-enabled is baked into the image and the chart repeats it in the CR on both starts
  code=$(curl -s -o "$WK/metrics-$ns.txt" -w '%{http_code}' "http://127.0.0.1:$mport$base/metrics")
  [ "$code" = 200 ] && pass "[$ns] management GET $base/metrics -> 200" || fail "[$ns] metrics -> $code"
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$mport$base/health/ready")
  [ "$code" = 200 ] && pass "[$ns] management GET $base/health/ready -> 200" || fail "[$ns] health/ready -> $code"
  if [ -n "$rp" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' "$u/realms/master/.well-known/openid-configuration")
    [ "$code" = 404 ] && pass "[$ns] the root path is not served (404)" || fail "[$ns] root path answers $code, want 404"
  fi

  umask 077
  kc -n "$NS" get secret keycloak-bootstrap-admin -o json | jq -j '"client_id=admin-cli&grant_type=password&username=\(.data.username|@base64d)&password=\(.data.password|@base64d)"' > "$WK/cred-$ns"
  code=$(curl -s -o "$WK/token-$ns.json" -w '%{http_code}' -d @"$WK/cred-$ns" "$u$base/realms/master/protocol/openid-connect/token")
  if [ "$code" = 200 ]; then
    jq -r '"Authorization: Bearer \(.access_token)"' "$WK/token-$ns.json" > "$WK/hdr-$ns"
    code=$(curl -s -o "$WK/serverinfo-$ns.json" -w '%{http_code}' -H @"$WK/hdr-$ns" "$u$base/admin/serverinfo")
    if [ "$code" = 200 ]; then
      echo "[$ns] themes.login: $(jq -c '[.themes.login[].name]' "$WK/serverinfo-$ns.json")"
      echo "[$ns] themes.email: $(jq -c '[.themes.email[].name]' "$WK/serverinfo-$ns.json")"
      echo "[$ns] themes.account: $(jq -c '[.themes.account[].name]' "$WK/serverinfo-$ns.json")"
      jq -e '[.themes.login[].name]|index("krateo")' "$WK/serverinfo-$ns.json" >/dev/null && pass "[$ns] theme krateo listed in themes.login" || fail "[$ns] theme krateo not in themes.login"
      jq -e '[.themes.email[].name]|index("krateo")' "$WK/serverinfo-$ns.json" >/dev/null && pass "[$ns] theme krateo listed in themes.email" || fail "[$ns] theme krateo not in themes.email"
      jq -e '[.themes.account[].name]|index("krateo")' "$WK/serverinfo-$ns.json" >/dev/null && pass "[$ns] theme krateo listed in themes.account" || fail "[$ns] theme krateo not in themes.account"
    else fail "[$ns] GET /admin/serverinfo -> $code"; fi
  else fail "[$ns] admin token -> $code"; fi
  rm -f "$WK/cred-$ns" "$WK/token-$ns.json" "$WK/hdr-$ns"
  kill "$PF_PID" 2>/dev/null; PF_PID=
  # Tear the arm down so the next one starts from nothing. The chart keeps the CNPG Cluster (helm.sh/resource-policy: keep),
  # so the uninstall must leave it and its PVC (a keep proof here too), and removing it is the explicit kubectl delete an
  # operator does; CNPG then removes its pods, PVC and Secrets.
  hm uninstall keycloak -n "$NS" --wait --timeout 5m >/dev/null 2>&1
  kc -n "$NS" get cluster.postgresql.cnpg.io keycloak-db >/dev/null 2>&1 && pass "[$ns] CNPG Cluster kept by helm uninstall" || fail "[$ns] CNPG Cluster was deleted by helm uninstall"
  kc -n "$NS" get pvc keycloak-db-1 >/dev/null 2>&1 && pass "[$ns] CNPG PVC kept by helm uninstall" || fail "[$ns] CNPG PVC was deleted by helm uninstall"
  kc -n "$NS" delete cluster.postgresql.cnpg.io keycloak-db --wait=true --timeout=300s >/dev/null 2>&1
  waitfor 60 sh -c "! kubectl --kubeconfig $KCFG -n $NS get keycloak,statefulset,cluster.postgresql.cnpg.io,pvc,pod -o name | grep -v keycloak-operator | grep -q ." \
    && pass "[$ns] arm torn down" || { fail "[$ns] arm not torn down"; kc -n "$NS" get keycloak,statefulset,cluster.postgresql.cnpg.io,pvc,pod; }
}

arm root "" true
arm path /keycloak false --set keycloak.http.relativePath=/keycloak --set "keycloak.hostname=$PUBLIC/keycloak"

echo; echo "RESULT fails=$FAILS"
exit $FAILS
