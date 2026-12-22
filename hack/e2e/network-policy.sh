#!/usr/bin/env bash
# Kind end-to-end of keycloak.networkPolicy: the keycloak-operator and keycloak charts from THIS working tree, CloudNativePG, and four plain
# client pods: a listed caller and a listed scraper (namespace np-caller), an ordinary pod in Keycloak's OWN namespace and an ordinary pod
# in another one (np-other). Every verdict is read with a real client (curl in a pod), not from the policy object.
#
#   0  control   kind's network plugin enforces NetworkPolicy: a deny-all policy on a plain server pod turns a 200 into a connection timeout
#                and removing it turns it back into 200 (so a timeout below can only come from a policy)
#   A  default   keycloak.networkPolicy {}: the operator's own policy has empty lists and every client reaches http 8080 and management 9000
#   B  listed    http = the caller, management = the scraper: the caller gets the realm's discovery document, the scraper gets /health/ready;
#                the ordinary pods (own namespace, other namespace) and the listed-for-the-other-port pod time out (curl exit 28, not a refusal);
#                an ordinary pod still connects to the database's 5432 (the policy selects only the Keycloak pods);
#                the Keycloak CR stays Ready, a pod restart works, and with 2 instances the pods find each other (cluster view of 2)
#   C  emptied   the key back to {}: the same ordinary pods are let in again (the refusal came from the policy)
#
#   hack/e2e/network-policy.sh   (from the repo root; needs kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out). No credential is read or printed. Exit status: the number of FAILed lines.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-netpol-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}   # CloudNativePG 1.29.1, the version docs/usage.md installs
CURL_IMAGE=${CURL_IMAGE:-docker.io/curlimages/curl:8.12.1}
SERVER_IMAGE=${SERVER_IMAGE:-registry.k8s.io/e2e-test-images/agnhost:2.53}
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
NS=keycloak-system   # the operator chart grants RBAC in its own release namespace only
URL="http://keycloak-service.$NS.svc:8080/realms/master/.well-known/openid-configuration"

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide --show-labels > "$OUT/pods.txt" 2>&1
    kc -n "$NS" get networkpolicy -o yaml > "$OUT/networkpolicies.yaml" 2>&1
    kc get keycloak -A -o yaml > "$OUT/keycloak-cr.yaml" 2>&1
    if [ $rc != 0 ] || [ $FAILS != 0 ]; then
      kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -150 > "$OUT/events.txt"
      kc -n "$NS" logs deploy/keycloak-operator --tail=150 > "$OUT/keycloak-operator.log" 2>&1
      kc -n "$NS" logs keycloak-0 --tail=200 > "$OUT/keycloak-0.log" 2>&1
    fi
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

# probe <namespace> <pod> <url>: prints "<http code> <curl exit code>" (000 and 28 = connection timed out; 000 and 7 = refused; 000 and 6 = no DNS)
probe() {
  local code rc
  code=$(kc -n "$1" exec "$2" -- curl -s -o /dev/null -m 6 -w '%{http_code}' "$3" 2>/dev/null); rc=$?
  echo "${code:-000} $rc"
}
# expect <label> <namespace> <pod> <url> <want: 200 | timeout>: timeout means curl exit 28, and nothing else
expect() {
  local got; got=$(probe "$2" "$3" "$4")
  case "$5:$got" in
    200:"200 0") pass "$1 -> 200";;
    timeout:"000 28") pass "$1 -> connection timed out (curl exit 28)";;
    *) fail "$1: wanted $5, got '$got' (code, curl exit)";;
  esac
}
# eventually <label> <namespace> <pod> <url> <want>: the policy takes a moment to reach the network plugin, so a wrong answer is retried for up to 100s
eventually() {
  local i got want=$5
  for i in $(seq 1 20); do
    got=$(probe "$2" "$3" "$4")
    case "$want:$got" in 200:"200 0"|timeout:"000 28") pass "$1 -> $want (after $((i-1)) retries)"; return 0;; esac
    sleep 5
  done
  fail "$1: wanted $want, last answer '$got' (code, curl exit)"
}
# dbreach <label> <namespace> <pod>: the database's port 5432 accepts a TCP connection from the pod. Speaking HTTP to PostgreSQL is answered with
# an error or a close (curl exit 1, 52 or 56), which proves the connection was made; 28 (timeout), 6 and 7 mean it was not.
dbreach() {
  local rc; kc -n "$2" exec "$3" -- curl -s -o /dev/null -m 6 "http://keycloak-db-rw.$NS.svc:5432/" >/dev/null 2>&1; rc=$?
  case $rc in 1|52|56) pass "$1 -> database 5432 connects (curl exit $rc)";; *) fail "$1 -> database 5432 did not connect (curl exit $rc)";; esac
}
mkpod() { # <namespace> <name> <label app=...> [image] [args...]
  local ns=$1 name=$2 lbl=$3 img=${4:-$CURL_IMAGE}; shift 4 2>/dev/null || shift 3
  kc -n "$ns" run "$name" --image="$img" --labels="$lbl" --restart=Never "$@" >/dev/null
}
policy_lists() { kc -n "$NS" get networkpolicy -o json | jq -c '[.items[]|select(.spec.podSelector.matchLabels.app=="keycloak")|.spec.ingress[]|{ports:[.ports[]?.port],from:(.from|length)}]'; }

step "kind cluster"
echo "start $(now); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
echo "network plugin pods: $(kc -n kube-system get pods -o json | jq -c '[.items[]|select(.metadata.name|test("kindnet|calico|cilium|flannel"))|{name:.metadata.name,image:.spec.containers[0].image}]')"

step "client pods and the control that the plugin enforces NetworkPolicy"
for n in np-caller np-other; do kc create namespace "$n" >/dev/null; done
kc create namespace "$NS" >/dev/null
mkpod np-caller caller app=example-caller "$CURL_IMAGE" --command -- sleep 7200
mkpod np-caller scraper app=example-scraper "$CURL_IMAGE" --command -- sleep 7200
mkpod np-other ordinary app=ordinary "$CURL_IMAGE" --command -- sleep 7200
mkpod "$NS" ordinary app=ordinary "$CURL_IMAGE" --command -- sleep 7200
mkpod np-other ctl-server app=ctl-server "$SERVER_IMAGE" -- netexec --http-port=8080
for p in "np-caller caller" "np-caller scraper" "np-other ordinary" "$NS ordinary" "np-other ctl-server"; do
  set -- $p; kc -n "$1" wait --for=condition=Ready "pod/$2" --timeout=240s >/dev/null && pass "pod $1/$2 Ready" || die "pod $1/$2 not Ready"
done
CTL=$(kc -n np-other get pod ctl-server -o jsonpath='{.status.podIP}')
expect "control: no policy, $NS/ordinary -> ctl-server" "$NS" ordinary "http://$CTL:8080/hostname" 200
kc -n np-other apply -f - >/dev/null <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ctl-deny-all
spec:
  podSelector:
    matchLabels:
      app: ctl-server
  policyTypes:
    - Ingress
YAML
eventually "control: deny-all policy on ctl-server, $NS/ordinary -> ctl-server" "$NS" ordinary "http://$CTL:8080/hostname" timeout
kc -n np-other delete networkpolicy ctl-deny-all >/dev/null
eventually "control: policy removed, $NS/ordinary -> ctl-server" "$NS" ordinary "http://$CTL:8080/hostname" 200
kc -n np-other delete pod ctl-server --wait=false >/dev/null

step "CloudNativePG chart $CNPG_CHART_VERSION"
hm repo add cnpg https://cloudnative-pg.github.io/charts > "$WK/repo.log" 2>&1 || { cat "$WK/repo.log"; exit 1; }
hm install cnpg cnpg/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_CHART_VERSION" || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart"; }

step "keycloak-operator chart"
stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
hm install keycloak-operator "$WK/operator" -n "$NS" --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 \
  && pass "keycloak-operator chart" || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || die "operator not Ready"

kc_ready() { waitfor 180 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s; }
cat > "$WK/listed.yaml" <<'YAML'
keycloak:
  networkPolicy:
    http:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: np-caller
        podSelector:
          matchLabels:
            app: example-caller
    management:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: np-caller
        podSelector:
          matchLabels:
            app: example-scraper
YAML
# the same lists as listed.yaml, for the exact comparison with what the CR carries
cat > "$WK/listed.json" <<'JSON'
{"http":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"np-caller"}},"podSelector":{"matchLabels":{"app":"example-caller"}}}],
 "management":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"np-caller"}},"podSelector":{"matchLabels":{"app":"example-scraper"}}}]}
JSON
install() { hm upgrade --install keycloak "$WK/keycloak" -n "$NS" --set keycloak.ingress.enabled=false "$@" > "$WK/kc.log" 2>&1 || { tail -20 "$WK/kc.log"; return 1; }; }

step "A. keycloak chart, default keycloak.networkPolicy"
install && pass "keycloak chart installed (default)" || die "keycloak chart"
waitfor 60 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s && pass "CNPG cluster Ready" || die "CNPG cluster not Ready"
kc_ready && pass "Keycloak CR Ready" || { kc -n "$NS" get pods,keycloak; die "Keycloak CR not Ready"; }
[ "$(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.networkPolicy')" = null ] && pass "the Keycloak CR has no spec.networkPolicy" || fail "the Keycloak CR carries spec.networkPolicy by default"
echo "operator policy (ingress rules: ports and number of sources; 0 = open): $(policy_lists)"
[ "$(kc -n "$NS" get networkpolicy -o json | jq '[.items[]|select(.spec.podSelector.matchLabels.app=="keycloak")]|length')" = 1 ] && pass "the operator created its NetworkPolicy for the Keycloak pods" || fail "no operator NetworkPolicy for the Keycloak pods"
PODIP=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.status.podIP}')
MGMT="http://$PODIP:9000/health/ready"
expect "default: np-caller/caller -> http" np-caller caller "$URL" 200
expect "default: $NS/ordinary -> http" "$NS" ordinary "$URL" 200
expect "default: np-other/ordinary -> http" np-other ordinary "$URL" 200
expect "default: np-caller/scraper -> management" np-caller scraper "$MGMT" 200
expect "default: np-other/ordinary -> management" np-other ordinary "$MGMT" 200

step "B. keycloak.networkPolicy lists the caller (http) and the scraper (management)"
install -f "$WK/listed.yaml" && pass "helm upgrade with the lists" || die "helm upgrade with the lists"
# The API server adds the CRD's default enabled=true to the CR, so the object is compared key by key: http and management exactly as
# listed in listed.yaml, https absent (an empty list is not rendered), enabled the CRD default true.
kc -n "$NS" get keycloak keycloak -o json | jq -e --slurpfile want "$WK/listed.json" \
  '.spec.networkPolicy as $np | ($np.http==$want[0].http) and ($np.management==$want[0].management) and ($np|has("https")|not) and ($np.enabled==true)' >/dev/null \
  && pass "spec.networkPolicy: http and management as listed, https absent, enabled=true (the CRD default)" || fail "spec.networkPolicy: $(kc -n "$NS" get keycloak keycloak -o json | jq -c .spec.networkPolicy)"
waitfor 24 sh -c "kubectl --kubeconfig $KCFG -n $NS get networkpolicy -o json | jq -e '[.items[]|select(.spec.podSelector.matchLabels.app==\"keycloak\")|.spec.ingress[]|select(.from!=null)]|length>=2'" \
  && pass "the operator's policy now has sources on its rules" || fail "the operator's policy has no sources after the upgrade"
echo "operator policy (ingress rules: ports and number of sources): $(policy_lists)"
kc -n "$NS" get networkpolicy -o json | jq '[.items[]|select(.spec.podSelector.matchLabels.app=="keycloak")|.spec.ingress]' > "$OUT/operator-policy-ingress-B.json"
echo "operator policy podSelector: $(kc -n "$NS" get networkpolicy -o json | jq -c '[.items[]|select(.spec.podSelector.matchLabels.app=="keycloak")|.spec.podSelector]')"
[ "$(kc -n "$NS" get pods -l app=keycloak -o name | grep -c keycloak-db)" = 0 ] && pass "the policy's selector (app=keycloak) matches no database pod" || fail "the policy's selector matches a database pod"
kc_ready && pass "Keycloak CR stays Ready" || fail "Keycloak CR not Ready after the upgrade"
PODIP=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.status.podIP}'); MGMT="http://$PODIP:9000/health/ready"
checks_B() {
  local t=$1
  eventually "$t: np-other/ordinary -> http" np-other ordinary "$URL" timeout
  eventually "$t: $NS/ordinary (Keycloak's own namespace) -> http" "$NS" ordinary "$URL" timeout
  eventually "$t: np-caller/scraper (listed for management only) -> http" np-caller scraper "$URL" timeout
  eventually "$t: np-caller/caller (listed for http only) -> management" np-caller caller "$MGMT" timeout
  eventually "$t: np-other/ordinary -> management" np-other ordinary "$MGMT" timeout
  eventually "$t: $NS/ordinary -> management" "$NS" ordinary "$MGMT" timeout
  # the operator's policy selects the Keycloak pods only: the database (backup and restore jobs depend on it) stays reachable
  dbreach "$t: $NS/ordinary" "$NS" ordinary
  dbreach "$t: np-other/ordinary" np-other ordinary
  expect "$t: np-caller/caller -> http (discovery)" np-caller caller "$URL" 200
  expect "$t: np-caller/scraper -> management /health/ready" np-caller scraper "$MGMT" 200
  kc -n np-caller exec caller -- curl -s -m 6 "$URL" 2>/dev/null | jq -e '.issuer and .jwks_uri' >/dev/null 2>&1 \
    && pass "$t: the caller got the realm's discovery document (issuer, jwks_uri)" \
    || { kc -n np-caller exec caller -- curl -s -m 6 "$URL" 2>/dev/null | grep -q '"issuer"' && pass "$t: the caller got the realm's discovery document (issuer)" || fail "$t: the caller did not get a discovery document"; }
}
checks_B "listed"

step "B. restart of the pod"
kc -n "$NS" delete pod keycloak-0 --wait=true >/dev/null
waitfor 60 kc -n "$NS" wait --for=condition=Ready pod/keycloak-0 --timeout=5s && pass "keycloak-0 Ready again after the restart" || fail "keycloak-0 not Ready after the restart"
kc_ready && pass "Keycloak CR Ready after the restart" || fail "Keycloak CR not Ready after the restart"
PODIP=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.status.podIP}'); MGMT="http://$PODIP:9000/health/ready"
checks_B "after restart"

step "B. 2 instances: the pods still find each other"
install -f "$WK/listed.yaml" --set keycloak.instances=2 && pass "helm upgrade to 2 instances" || die "helm upgrade to 2 instances"
waitfor 120 kc -n "$NS" wait --for=condition=Ready pod/keycloak-1 --timeout=5s && pass "keycloak-1 Ready" || { kc -n "$NS" get pods; fail "keycloak-1 not Ready"; }
kc_ready && pass "Keycloak CR Ready with 2 instances" || fail "Keycloak CR not Ready with 2 instances"
kc -n "$NS" get keycloak keycloak -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null && pass "control: Ready=True read from the CR conditions" || fail "no Ready=True in the CR conditions"
waitfor 36 sh -c "kubectl --kubeconfig $KCFG -n $NS logs keycloak-0 | grep -E 'Received new cluster view' | tail -1 | grep -q '(2)'" \
  && pass "keycloak-0 logs a cluster view of 2 members" || fail "keycloak-0 never logged a cluster view of 2 members"
for p in keycloak-0 keycloak-1; do kc -n "$NS" logs "$p" 2>/dev/null | grep -E 'Received new cluster view' | tail -1 | sed "s/^/[log $p] /" | cut -c1-260; done
kc -n "$NS" logs keycloak-1 2>/dev/null | grep -E 'Received new cluster view' | tail -1 | grep -q '(2)' && pass "keycloak-1 logs a cluster view of 2 members" || fail "keycloak-1 never logged a cluster view of 2 members"
PODIP=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.status.podIP}'); MGMT="http://$PODIP:9000/health/ready"
checks_B "2 instances"

step "C. keycloak.networkPolicy emptied"
install --set keycloak.instances=2 && pass "helm upgrade without the key" || die "helm upgrade without the key"
[ "$(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.networkPolicy')" = null ] && pass "the Keycloak CR has no spec.networkPolicy again" || fail "spec.networkPolicy is still on the CR"
kc_ready && pass "Keycloak CR Ready" || fail "Keycloak CR not Ready after emptying"
eventually "emptied: np-other/ordinary -> http" np-other ordinary "$URL" 200
eventually "emptied: $NS/ordinary -> http" "$NS" ordinary "$URL" 200
eventually "emptied: np-caller/scraper -> http" np-caller scraper "$URL" 200
eventually "emptied: np-other/ordinary -> management" np-other ordinary "http://$PODIP:9000/health/ready" 200
echo "operator policy after emptying: $(policy_lists)"

echo; echo "RESULT fails=$FAILS"
exit $FAILS
