#!/usr/bin/env bash
# What stays after `helm uninstall` of the keycloak chart (with its CloudNativePG database), and what an install with the same name
# finds. Kind, one node. NOT run by CI: run it on a disposable machine. Needs docker, kind, kubectl, helm, jq, curl, python3, and a
# route from the host to the cluster's pod and service networks (the wrapper that calls it adds them).
#
#   install, a real sign-in (someone signed in), list everything in the namespace and the volumes, helm uninstall, wait 3 minutes,
#   list again, install again with the same release name, and look at what the new install does with the kept data.
#
# Env: CHART_DIR (default helm/keycloak), OPERATOR_DIR (default helm/keycloak-operator), PKG (a published chart reference such as
# oci://ghcr.io/krateo-blueprints/charts/keycloak, instead of CHART_DIR), PKG_VERSION, OUT (artifact dir). Prints "UNINSTALL ..." lines.
# No password is printed: only whether two of them are equal.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-uninstall-e2e}
NS=keycloak-system
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
say() { echo "UNINSTALL $*"; }
FINISHED=0
cleanup() { rc=$?; [ "$FINISHED" = 1 ] || echo "RESULT: aborted (rc=$rc)"; [ -s "$KCFG" ] && kind delete cluster --name "$NAME" --kubeconfig "$KCFG" >/dev/null 2>&1; rm -rf "$KCFG" "$WK"; }
trap cleanup EXIT
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 240s >/dev/null || exit 1
hm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
hm install cnpg cnpg/cloudnative-pg --version "${CNPG_CHART_VERSION:-0.28.3}" -n cnpg-system --create-namespace --wait --timeout 8m >/dev/null || exit 1
op=${OPERATOR_DIR:-$ROOT/helm/keycloak-operator}
if [ -n "${PKG:-}" ]; then ch=("$PKG" --version "$PKG_VERSION"); else
  rm -rf "$WK/chart"; cp -r "${CHART_DIR:-$ROOT/helm/keycloak}" "$WK/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$WK/chart/Chart.yaml"; ch=("$WK/chart")
  rm -rf "$WK/op"; cp -r "$op" "$WK/op"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$WK/op/Chart.yaml"; op=$WK/op
fi
hm install keycloak-operator "$op" -n "$NS" --create-namespace --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 >/dev/null || exit 1
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || exit 1

ready() { kc -n "$NS" get pod keycloak-0 -o json 2>/dev/null | jq -e '.status.conditions|any(.type=="Ready" and .status=="True")' >/dev/null && \
          kc -n "$NS" get keycloak keycloak -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null; }
inst() { hm install keycloak "${ch[@]}" -n "$NS" --set keycloak.ingress.enabled=false --set keycloak.instances=1 "$@" 2>&1; }
snap() { # <file>: names of everything the chart or the operator made in the namespace, plus the volumes
  { for k in statefulset deployment pod service secret configmap serviceaccount role rolebinding pvc poddisruptionbudget networkpolicy certificate.cert-manager.io \
             cluster.postgresql.cnpg.io keycloak.k8s.keycloak.org job; do kc -n "$NS" get "$k" -o name 2>/dev/null; done
    kc get pv -o json | jq -r --arg ns "$NS" '.items[]|select(.spec.claimRef.namespace==$ns)|"persistentvolume/"+.metadata.name+" ("+.spec.claimRef.name+")"'; } | sort > "$1"
}
admin_pw() { kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' 2>/dev/null | base64 -d; }
admin_ok() { # <password>: can this password get an admin token?
  curl -s -o /dev/null -w '%{http_code}' -d client_id=admin-cli -d grant_type=password -d username=admin --data-urlencode "password=$1" "$BASE/realms/master/protocol/openid-connect/token"; }

out=$(inst) || { echo "$out" | tail -5; exit 1; }
waitfor 120 ready || { kc -n "$NS" get pods; echo "first install not Ready"; exit 1; }
SVC=$(kc -n "$NS" get svc keycloak-service -o jsonpath='{.spec.clusterIP}'); export BASE=http://$SVC:8080
export ADMIN_USER=$(kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d); export ADMIN_PASSWORD=$(admin_pw)
OLDHASH=$(admin_pw | sha256sum | cut -c1-16); admin_pw > "$WK/oldadmin"
mkdir -p /work 2>/dev/null || sudo mkdir -p /work; [ -w /work ] || sudo chown "$USER" /work; rm -f /work/pw
python3 -I "$ROOT/hack/e2e/availability-probe.py" setup | sed 's/^/UNINSTALL setup: /'
python3 -I "$ROOT/hack/e2e/availability-probe.py" start >/dev/null
r=$(python3 -I "$ROOT/hack/e2e/availability-probe.py" finish); say "someone signed in, first install: $r"
cp /work/pw "$WK/oldpw"
snap "$WK/before.txt"; say "objects before the delete: $(wc -l < "$WK/before.txt")"
cp "$WK/before.txt" "$OUT/before.txt"

hm uninstall keycloak -n "$NS" 2>&1 | sed 's/^/UNINSTALL helm: /'
sleep 180
snap "$WK/after.txt"; cp "$WK/after.txt" "$OUT/after.txt"
say "REMOVED by helm uninstall (3 minutes later):"; comm -23 "$WK/before.txt" "$WK/after.txt" | sed 's/^/UNINSTALL   removed: /'
say "STAYS after helm uninstall:"; comm -12 "$WK/before.txt" "$WK/after.txt" | sed 's/^/UNINSTALL   stays: /'
say "NEW after helm uninstall (made by the operators):"; comm -13 "$WK/before.txt" "$WK/after.txt" | sed 's/^/UNINSTALL   new: /'

out=$(inst); rc=$?
say "install again with the same release name: exit $rc"; echo "$out" | head -6 | cut -c1-300 | sed 's/^/UNINSTALL   helm: /'
if [ "$rc" = 0 ]; then
  waitfor 120 ready && say "second install Ready" || { say "second install NOT Ready"; kc -n "$NS" get pods | sed 's/^/UNINSTALL   /'; }
  SVC=$(kc -n "$NS" get svc keycloak-service -o jsonpath='{.spec.clusterIP}'); export BASE=http://$SVC:8080   # a new Service has a new address
  waitfor 24 curl -fs "$BASE/realms/master"
  NEWHASH=$(admin_pw | sha256sum | cut -c1-16)
  say "the admin Secret of the second install holds $([ "$NEWHASH" = "$OLDHASH" ] && echo "the SAME password as before" || echo "a DIFFERENT password than before")"
  say "the OLD admin password against the second install: HTTP $(admin_ok "$(cat "$WK/oldadmin")")"
  say "the NEW admin Secret's password against the second install: HTTP $(admin_ok "$(admin_pw)")"
  code=$(curl -s -o /dev/null -w '%{http_code}' -d client_id=web -d grant_type=password -d username=probe-user --data-urlencode "password=$(cat "$WK/oldpw")" -d scope=openid "$BASE/realms/probe/protocol/openid-connect/token")
  say "the user made before the delete signs in after the second install: HTTP $code ($([ "$code" = 200 ] && echo "the OLD database came back" || echo "a NEW, empty database or no answer"))"
  kc -n "$NS" get pvc -o name | sed 's/^/UNINSTALL   pvc after the second install: /'
fi
FINISHED=1
echo RESULT done
