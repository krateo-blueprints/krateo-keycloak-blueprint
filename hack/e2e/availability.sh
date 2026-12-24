#!/usr/bin/env bash
# Kind end-to-end of the availability keys of the Keycloak chart: keycloak.scheduling, keycloak.update and keycloak.podDisruptionBudget, with
# TWO Keycloak instances, a sign-in tried every second from inside the cluster, and a sign-in in progress carried across each change. The
# keycloak-operator and keycloak charts come from THIS working tree. NOT run by CI (about an hour, three worker nodes): run it on a
# disposable machine, never on a developer laptop.
#
#   0  control   two instances, no change: a sign-in started and finished a minute later completes; the prober sees every second answered
#   a  scheduling  default placement (MEASURED), an empty topologySpreadConstraints list (MEASURED what the pods carry), a required
#                  spread over nodes (the pods are on different nodes), more instances than nodes (the surplus pod stays Pending)
#   b  update    default strategy, a change of the image tag
#   c  update    Auto, the same image change back; the update Job, its exit codes, and the operator's right to create it
#   e  update    Explicit: first use, same revision, new revision
#   f  renewal   the serving certificate renewed, with each of the three strategies (a rolling restart, whatever the strategy)
#   g  budget    two evictions back to back without and with keycloak.podDisruptionBudget, and a node drain with it
#
# Every row prints "ROW <label>: samples, failed token requests, seconds the sign-in page was down, longest stretch" and the result of the
# sign-in in progress. A control that fails (a prober that sees nothing, a baseline that is not clean, a probe that cannot see a real outage)
# fails the run. Exit status: the number of FAILed lines; a last line "RESULT fails=N" always prints, "RESULT: aborted at <step>" when the
# script stops early. No credential is printed: the prober reads the admin credentials from the cluster's own Secret.
#
#   hack/e2e/availability.sh   (from the repo root; needs docker, kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out), KEYCLOAK_IMAGE_OLD (the image to change to, default the previous theme tag of the same Keycloak version).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-avail-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.1}
CMCTL_VERSION=${CMCTL_VERSION:-latest}
PY_IMAGE=${PY_IMAGE:-docker.io/library/python:3.13-alpine}
IMAGE_OLD=${KEYCLOAK_IMAGE_OLD:-ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.2}
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
FAILS=0; STEP=start; FINISHED=0
step() { STEP="$*"; echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
die() { fail "$*"; exit 1; }
NS=keycloak-system   # the operator chart grants RBAC in its own release namespace only (RoleBindings there), so Keycloak lives there too
SEL="app=keycloak,app.kubernetes.io/component=server"

cleanup() {
  rc=$?
  [ "$FINISHED" = 1 ] || echo "RESULT: aborted at step: $STEP (rc=$rc)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get keycloak -A -o yaml > "$OUT/keycloak-cr.yaml" 2>&1
    kc -n "$NS" exec probe -- cat /work/probe.log > "$OUT/probe.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -300 > "$OUT/events.txt"
    kc -n "$NS" logs deploy/keycloak-operator --tail=300 > "$OUT/keycloak-operator.log" 2>&1
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

# ---- tools --------------------------------------------------------------------------------------------------------------
arch=$(uname -m); case "$arch" in x86_64) arch=amd64;; aarch64) arch=arm64;; esac
mkdir -p "$WK/bin"; export PATH="$WK/bin:$PATH"
if ! command -v cmctl >/dev/null; then
  curl -fsSL "https://github.com/cert-manager/cmctl/releases/$([ "$CMCTL_VERSION" = latest ] && echo latest/download || echo "download/$CMCTL_VERSION")/cmctl_linux_$arch.tar.gz" | tar -xz -C "$WK/bin" cmctl \
    || { echo "cmctl download failed"; exit 2; }
fi

# ---- images must exist ---------------------------------------------------------------------------------------------------
step "images"
stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
IMAGE_NEW=$(hm show values "$WK/keycloak" | awk '/^  image: /{print $2}')
echo "image new (chart default): $IMAGE_NEW"; echo "image old: $IMAGE_OLD"
tag_exists() { # ghcr.io/<org>/<name>:<tag>
  local repo=${1#ghcr.io/} tag=${1##*:} tok; repo=${repo%:*}
  tok=$(curl -fsS "https://ghcr.io/token?scope=repository:$repo:pull" | jq -r .token) || return 1
  [ "$(curl -s -o /dev/null -w '%{http_code}' -I -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/$repo/manifests/$tag")" = 200 ]
}
tag_exists "${IMAGE_OLD%@*}" && pass "the old image exists and can be pulled anonymously" || die "the old image $IMAGE_OLD cannot be found"

# ---- cluster: one control plane, three workers ---------------------------------------------------------------------------
step "kind cluster (three workers)"
echo "start $(now); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
cat > "$WK/kind.yaml" <<'YAML'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
  - role: worker
  - role: worker
YAML
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --config "$WK/kind.yaml" --wait 240s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
kc get nodes --no-headers | sed 's/^/node: /'

step "cert-manager $CERT_MANAGER_VERSION and a self-signed ClusterIssuer"
kc apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" > "$WK/cm.log" 2>&1 || { tail "$WK/cm.log"; die "cert-manager apply"; }
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do kc -n cert-manager rollout status deploy/$d --timeout=300s >/dev/null || die "cert-manager $d not Ready"; done
# A bare self-signed issuer gives a leaf with an EMPTY issuer name, which the Java in Keycloak refuses ("Empty issuer DN not allowed"), so
# the test issuer is a small CA: self-signed bootstrap issuer -> CA certificate with a subject -> CA issuer.
apply_issuer() { kc apply -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: selfsigned
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: kc-test-ca
  namespace: cert-manager
spec:
  isCA: true
  commonName: kc-test-ca
  secretName: kc-test-ca
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    name: selfsigned
    kind: ClusterIssuer
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: kc-test-ca
spec:
  ca:
    secretName: kc-test-ca
YAML
}
waitfor 24 apply_issuer && waitfor 24 kc -n cert-manager wait --for=condition=Ready certificate/kc-test-ca --timeout=5s && pass "cert-manager Ready, test CA issuer kc-test-ca" || die "ClusterIssuer"

step "CloudNativePG chart $CNPG_CHART_VERSION"
hm repo add cnpg https://cloudnative-pg.github.io/charts > "$WK/repo.log" 2>&1 || { cat "$WK/repo.log"; exit 1; }
hm install cnpg cnpg/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg chart $CNPG_CHART_VERSION" || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart"; }

step "keycloak-operator chart"
hm install keycloak-operator "$WK/operator" -n "$NS" --create-namespace --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 \
  && pass "keycloak-operator chart" || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || die "operator not Ready"

# ---- helpers ----------------------------------------------------------------------------------------------------------------
: > "$WK/extra.yaml"            # values every later upgrade carries (set in row a)
KC_ARGS=()                      # extra --set arguments every later upgrade carries (strategy, image, certificate, budget)
upgrade() { hm upgrade --install keycloak "$WK/keycloak" -n "$NS" --set keycloak.ingress.enabled=false --set keycloak.instances=2 -f "$WK/extra.yaml" "${KC_ARGS[@]}" "$@" > "$WK/kc.log" 2>&1 || { tail -20 "$WK/kc.log"; return 1; }; }
pods_json() { kc -n "$NS" get pods -l "$SEL" -o json; }
uids() { pods_json | jq -r '.items[]|select(.metadata.deletionTimestamp==null)|.metadata.uid' | sort; }
ready_n() { pods_json | jq -e --argjson n "$1" '[.items[]|select(.metadata.deletionTimestamp==null)|select(.status.conditions//[]|any(.type=="Ready" and .status=="True"))]|length==$n' >/dev/null; }
cr_ready() { kc -n "$NS" get keycloak keycloak -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null; }
all_replaced() { # <n> <file of the old uids>
  local cur u; cur=$(uids); [ "$(echo "$cur" | grep -c .)" = "$1" ] || return 1
  for u in $cur; do grep -qx "$u" "$2" && return 1; done
  ready_n "$1" && cr_ready
}
pe() { kc -n "$NS" exec probe -- "$@"; }
diag() { # what a stuck row looks like: pods, the CR and Certificate status, and the log of a pod that is not Ready
  echo "---- diag $(now)"; kc -n "$NS" get pods,certificate 2>&1 | head -20
  kc -n "$NS" get keycloak keycloak -o json 2>&1 | jq -c '.status.conditions' 2>&1 | head -c 1500; echo
  kc -n "$NS" get certificate keycloak-tls -o json 2>&1 | jq -c '.status.conditions' 2>&1 | head -c 600; echo
  local p
  for p in $(kc -n "$NS" get pods -l "$SEL" -o json | jq -r '.items[]|select(.status.conditions//[]|any(.type=="Ready" and .status=="False"))|.metadata.name'); do
    echo "---- $p: describe (events) and log"; kc -n "$NS" describe pod "$p" 2>&1 | tail -15
    kc -n "$NS" logs "$p" --previous --tail=40 2>&1 | cut -c1-300 | tail -40
    kc -n "$NS" logs "$p" --tail=40 2>&1 | cut -c1-300 | tail -40
  done
  echo "---- end diag"
}
probe_report() { pe python3 /s/probe.py report "$1" "$2" "$3"; }
cond() { kc -n "$NS" get keycloak keycloak -o json | jq -r '[.status.conditions[]?|select(.type=="RecreateUpdateUsed")|"RecreateUpdateUsed=\(.status) \(.message // "")"]|join("; ")'; }
node_of() { kc -n "$NS" get pod "$1" -o jsonpath='{.spec.nodeName}'; }
pod_nodes() { pods_json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name+"@"+.spec.nodeName]|sort|join(" ")'; }

# one change: <label> <instances expected> <helm upgrade extra args...>; asserts a clean baseline first, carries a sign-in in progress across
change() {
  local label=$1 n=$2; shift 2
  local t0 t1 rep i jobs=""
  uids > "$WK/old.uids"
  rep=$(probe_report $(( $(date -u +%s) - 15 )) "$(date -u +%s)" "$label baseline")
  echo "$rep"; echo "$rep" | grep -q 'token_failed=0 page_down_s=0 ' && pass "[$label] the baseline is clean (15 s, every answer 200)" || fail "[$label] the baseline is not clean: $rep"
  pe python3 /s/probe.py start || fail "[$label] could not start a sign-in"
  t0=$(date -u +%s)
  upgrade "$@" || { fail "[$label] helm upgrade"; return 1; }
  for i in $(seq 1 ${CHANGE_WAIT:-240}); do
    all_replaced "$n" "$WK/old.uids" && break
    jobs=$(kc -n "$NS" get pods -l app=keycloak-update-job -o json 2>/dev/null | jq -c --arg since "$(date -u -d "@$t0" +%Y-%m-%dT%H:%M:%SZ)" '[.items[]|select(.metadata.creationTimestamp>=$since)|{pod:.metadata.name,init:[.status.initContainerStatuses[]?|{n:.name,exit:.state.terminated.exitCode}],c:[.status.containerStatuses[]?|{n:.name,exit:.state.terminated.exitCode}]}]' 2>/dev/null)
    [ -n "$jobs" ] && [ "$jobs" != "[]" ] && echo "$jobs" > "$WK/job-$label.json"
    sleep 5
  done
  all_replaced "$n" "$WK/old.uids" && pass "[$label] all $n pods replaced and Ready" || { fail "[$label] the pods were not replaced and Ready in 20 minutes"; diag; }
  sleep 20; t1=$(date -u +%s)
  probe_report "$t0" "$t1" "$label"
  pe python3 /s/probe.py finish | sed "s/^/[$label] /"
  echo "[$label] $(cond)"
  [ -s "$WK/job-$label.json" ] && echo "[$label] update Job pod: $(cat "$WK/job-$label.json")"
  echo "[$label] seconds from the upgrade to all pods replaced and Ready: $((t1 - 20 - t0))"
}

# ---- the first install and the prober -----------------------------------------------------------------------------------
step "keycloak chart, two instances, defaults"
upgrade && pass "keycloak chart installed" || die "keycloak chart"
waitfor 60 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s && pass "CNPG cluster Ready" || die "CNPG cluster not Ready"
waitfor 240 ready_n 2 \
  && pass "two Keycloak pods Ready" || { kc -n "$NS" get pods; die "two Keycloak pods not Ready"; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || die "Keycloak CR not Ready"
echo "pods: $(pod_nodes)"
kc -n "$NS" create configmap probe-script --from-file=probe.py="$ROOT/hack/e2e/availability-probe.py" >/dev/null
kc -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: probe
spec:
  nodeName: $NAME-control-plane
  restartPolicy: Never
  containers:
    - name: probe
      image: $PY_IMAGE
      command: ["sh", "-c", "mkdir -p /work && exec python3 /s/probe.py loop"]
      env:
        - name: BASE
          value: http://keycloak-service.$NS.svc:8080
        - name: ADMIN_USER
          valueFrom:
            secretKeyRef:
              name: keycloak-bootstrap-admin
              key: username
        - name: ADMIN_PASSWORD
          valueFrom:
            secretKeyRef:
              name: keycloak-bootstrap-admin
              key: password
      volumeMounts:
        - name: s
          mountPath: /s
  volumes:
    - name: s
      configMap:
        name: probe-script
YAML
kc -n "$NS" wait --for=condition=Ready pod/probe --timeout=300s >/dev/null && pass "prober pod Ready (on the control-plane node, so no drain takes it)" || die "prober pod not Ready"
pe python3 /s/probe.py setup | sed 's/^/[prober] /'
probe_ok() { [ "$(pe sh -c 'tail -3 /work/probe.log' | grep -c ' 200 200$')" = 3 ]; }
waitfor 24 probe_ok \
  && pass "the prober sees the token request and the sign-in page answered 200 every second" || die "the prober does not see Keycloak answer"

step "0. control: no change, a sign-in carried across a minute"
pe python3 /s/probe.py start
T0=$(date -u +%s); sleep 60; T1=$(date -u +%s)
probe_report "$T0" "$T1" "control, no change" | tee "$WK/ctl.txt"
grep -q 'token_failed=0 page_down_s=0 ' "$WK/ctl.txt" && pass "control: a quiet minute, every answer 200" || fail "control: the prober saw failures in a quiet minute"
pe python3 /s/probe.py finish | tee "$WK/fin.txt"
grep -q 'RESULT SIGNED-IN' "$WK/fin.txt" && pass "control: a sign-in started a minute earlier completes" || fail "control: a sign-in started a minute earlier did not complete"

# ---- a. scheduling ----------------------------------------------------------------------------------------------------------------
step "a. scheduling"
echo "MEASURED a1 default placement: $(pod_nodes)"
echo "MEASURED a1 topologySpreadConstraints on the pod template by default: $(kc -n "$NS" get sts keycloak -o json | jq -c '[.spec.template.spec.topologySpreadConstraints[]?|{k:.topologyKey,w:.whenUnsatisfiable,skew:.maxSkew}]')"
uids > "$WK/old.uids"
cat > "$WK/extra.yaml" <<'YAML'
keycloak:
  scheduling:
    topologySpreadConstraints: []
YAML
upgrade && pass "upgrade with an empty topologySpreadConstraints list" || fail "upgrade with an empty list"
sleep 40
echo "MEASURED a2 empty list: spec.scheduling on the CR = $(kc -n "$NS" get keycloak keycloak -o json | jq -c '.spec.scheduling')"
echo "MEASURED a2 empty list: topologySpreadConstraints on the pod template = $(kc -n "$NS" get sts keycloak -o json | jq -c '[.spec.template.spec.topologySpreadConstraints[]?|{k:.topologyKey,w:.whenUnsatisfiable}]')"
LABELS='app: keycloak
            app.kubernetes.io/managed-by: keycloak-operator
            app.kubernetes.io/instance: keycloak
            app.kubernetes.io/component: server'
cat > "$WK/extra.yaml" <<YAML
keycloak:
  scheduling:
    topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: DoNotSchedule
        labelSelector:
          matchLabels:
            $LABELS
      - maxSkew: 1
        topologyKey: topology.kubernetes.io/zone
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels:
            $LABELS
YAML
uids > "$WK/old.uids"
upgrade && pass "upgrade with the required spread over nodes" || fail "upgrade with the required spread"
# a changed pod template rolls the pods; the constraint only applies to the NEW pods, so look only after both are replaced
for i in $(seq 1 120); do all_replaced 2 "$WK/old.uids" && break; sleep 5; done
all_replaced 2 "$WK/old.uids" && pass "a3: both pods replaced and Ready after the scheduling change" || fail "a3: the pods were not replaced after the scheduling change"
echo "a3 placement with the required spread: $(pod_nodes)"
[ "$(pods_json | jq '[.items[]|select(.metadata.deletionTimestamp==null)|.spec.nodeName]|unique|length')" = 2 ] \
  && pass "a3: the two pods are on different nodes" || fail "a3: the two pods share a node with the required spread"
kc -n "$NS" get sts keycloak -o json | jq -e '[.spec.template.spec.topologySpreadConstraints[]?|select(.whenUnsatisfiable=="DoNotSchedule")]|length==1' >/dev/null \
  && pass "a3: the pod template carries the required constraint (and only our two: $(kc -n "$NS" get sts keycloak -o json | jq '.spec.template.spec.topologySpreadConstraints|length') constraints)" || fail "a3: the pod template does not carry the required constraint"
upgrade --set keycloak.instances=4 && pass "a4: upgrade to 4 instances on 3 worker nodes" || fail "a4: upgrade to 4 instances"
sleep 120
echo "a4 pods: $(kc -n "$NS" get pods -l "$SEL" --no-headers | awk '{print $1":"$3}' | tr '\n' ' ')"
[ "$(kc -n "$NS" get pods -l "$SEL" -o json | jq '[.items[]|select(.status.phase=="Pending")]|length')" -ge 1 ] \
  && pass "a4: with more instances than nodes a pod stays Pending under the required rule" || fail "a4: no pod is Pending with 4 instances on 3 nodes"
upgrade --set keycloak.instances=2 && pass "a4: back to 2 instances" || fail "a4: back to 2 instances"
waitfor 120 ready_n 2 && cr_ready && pass "two pods Ready again" || fail "two pods not Ready after scaling back"
echo "pods: $(pod_nodes)"

# ---- b. default strategy -----------------------------------------------------------------------------------------------------------
step "b. update: default strategy, image $IMAGE_NEW -> $IMAGE_OLD"
KC_ARGS=(--set keycloak.image="$IMAGE_OLD")
change "b default, image change" 2
echo "MEASURED b: the StatefulSet's update annotation: $(kc -n "$NS" get sts keycloak -o json | jq -c '.metadata.annotations|with_entries(select(.key|test("recreate|update|revision";"i")))')"

# ---- c. Auto ---------------------------------------------------------------------------------------------------------------------------
step "c. update: Auto, image back to the default"
echo "operator may create Jobs: $(kc -n "$NS" auth can-i create jobs --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1), may list pods: $(kc -n "$NS" auth can-i list pods --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1)"
[ "$(kc auth can-i create jobs.batch --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1)" = yes ] && pass "c: the operator's service account may create Jobs in the namespace (same namespace as Keycloak)" || fail "c: the operator's service account may not create Jobs"
KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW")
change "c Auto, image change" 2
kc -n "$NS" logs deploy/keycloak-operator 2>&1 | grep -ci 'forbidden' | sed 's/^/c: lines with "forbidden" in the operator log: /'
echo "MEASURED c: update Jobs seen: $(kc -n "$NS" get jobs -l app=keycloak-update-job --no-headers 2>&1 | head -3)"

# ---- e. Explicit --------------------------------------------------------------------------------------------------------------------------
step "e. update: Explicit"
KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r1 --set keycloak.image="$IMAGE_OLD")
change "e1 Explicit r1, first use, image change" 2
KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r1 --set keycloak.image="$IMAGE_NEW")
change "e2 Explicit r1, same revision, image change" 2
KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r2 --set keycloak.image="$IMAGE_OLD")
change "e3 Explicit r2, new revision, image change" 2

# ---- f. certificate renewal ---------------------------------------------------------------------------------------------------------------------
step "f. the serving certificate"
CERT_ARGS=(--set keycloak.http.certificate.enabled=true --set keycloak.http.tlsSecretName=kc-tls --set keycloak.http.certificate.issuerRef.name=kc-test-ca --set keycloak.image="$IMAGE_NEW")
KC_ARGS=("${CERT_ARGS[@]}")
CHANGE_WAIT=72 change "f0 certificate switched on (default strategy)" 2
F_OK=1; ready_n 2 && cr_ready || F_OK=0
if [ "$F_OK" = 0 ]; then
  fail "f: with the certificate on the pods are not Ready; the renewal rows are skipped and the budget rows run without the certificate"
  CERT_ARGS=(--set keycloak.image="$IMAGE_NEW"); KC_ARGS=("${CERT_ARGS[@]}"); upgrade; waitfor 120 ready_n 2
fi
[ "$F_OK" = 1 ] && { waitfor 24 kc -n "$NS" wait --for=condition=Ready certificate/keycloak-tls --timeout=5s && pass "f: Certificate keycloak-tls Ready" || fail "f: the Certificate is not Ready"; }
renew() { # <label> <strategy args...>
  local label=$1; shift
  KC_ARGS=("${CERT_ARGS[@]}" "$@")
  upgrade && pass "[$label] strategy set" || fail "[$label] upgrade"
  sleep 75
  ready_n 2 && cr_ready && pass "[$label] a change of strategy alone restarted nothing and the CR stays Ready" || fail "[$label] pods not Ready after the strategy change"
  local before after t0 t1 sum0
  uids > "$WK/old.uids"
  sum0=$(kc -n "$NS" get secret kc-tls -o jsonpath='{.data.tls\.crt}' | sha256sum | cut -c1-16)
  pe python3 /s/probe.py start
  t0=$(date -u +%s)
  cmctl renew keycloak-tls -n "$NS" --kubeconfig "$KCFG" >/dev/null 2>&1 && pass "[$label] cmctl renew" || fail "[$label] cmctl renew"
  SUM0=$sum0
  secret_changed() { [ "$(kc -n "$NS" get secret kc-tls -o jsonpath='{.data.tls\.crt}' | sha256sum | cut -c1-16)" != "$SUM0" ]; }
  waitfor 24 secret_changed && pass "[$label] a new certificate is in the Secret" || fail "[$label] the Secret did not change"
  for i in $(seq 1 120); do all_replaced 2 "$WK/old.uids" && break; sleep 5; done
  all_replaced 2 "$WK/old.uids" && pass "[$label] both pods replaced and Ready after the renewal" || { fail "[$label] the pods were not replaced after the renewal"; diag; }
  sleep 20; t1=$(date -u +%s)
  probe_report "$t0" "$t1" "$label"
  pe python3 /s/probe.py finish | sed "s/^/[$label] /"
  echo "[$label] $(cond)"
}
if [ "$F_OK" = 1 ]; then
  renew "f1 renewal, default strategy" --set keycloak.update.strategy=
  renew "f2 renewal, Auto" --set keycloak.update.strategy=Auto
  renew "f3 renewal, Explicit" --set keycloak.update.strategy=Explicit --set keycloak.update.revision=r2
fi

# ---- g. disruption budget -------------------------------------------------------------------------------------------------------------------
step "g. PodDisruptionBudget"
KC_ARGS=("${CERT_ARGS[@]}")
upgrade && pass "g: strategy back to the default" || fail "g: upgrade"
sleep 60; waitfor 60 ready_n 2
evict() { # <pod>: prints the HTTP outcome of an eviction through the API
  kc create --raw "/api/v1/namespaces/$NS/pods/$1/eviction" -f - 2>&1 <<JSON | tr '\n' ' ' | cut -c1-300
{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"$1","namespace":"$NS"}}
JSON
}
g_pair() { # <label> <expect second refused: yes|no>
  local label=$1 refuse=$2 t0 t1 r0 r1
  uids > "$WK/old.uids"; pe python3 /s/probe.py start; t0=$(date -u +%s)
  r0=$(evict keycloak-0); r1=$(evict keycloak-1)
  echo "[$label] eviction of keycloak-0: $r0"; echo "[$label] eviction of keycloak-1 right after: $r1"
  if [ "$refuse" = yes ]; then
    echo "$r1" | grep -qi 'disruption budget' && pass "[$label] the second eviction was refused by the budget" || fail "[$label] the second eviction was not refused"
  else
    echo "$r1" | grep -qi 'disruption budget' && fail "[$label] the second eviction was refused without a budget" || pass "[$label] without a budget both evictions were accepted"
  fi
  for i in $(seq 1 120); do ready_n 2 && cr_ready && break; sleep 5; done
  ready_n 2 && pass "[$label] two pods Ready again" || fail "[$label] two pods not Ready after the evictions"
  sleep 20; t1=$(date -u +%s)
  probe_report "$t0" "$t1" "$label" | tee "$WK/g-$label.txt"
  pe python3 /s/probe.py finish | sed "s/^/[$label] /"
}
g_pair "g1 two evictions, no budget" no
grep -q 'page_down_s=0 ' "$WK/g-g1 two evictions, no budget.txt" && fail "control: two evictions without a budget showed NO outage, the prober cannot see one" || pass "control: the prober sees the outage of two simultaneous evictions"
KC_ARGS=("${CERT_ARGS[@]}" --set keycloak.podDisruptionBudget.enabled=true)
upgrade && pass "g: keycloak.podDisruptionBudget.enabled=true" || fail "g: upgrade with the budget"
sleep 15
kc -n "$NS" get pdb keycloak -o json | jq -e '.spec.maxUnavailable==1 and .spec.unhealthyPodEvictionPolicy=="AlwaysAllow"' >/dev/null && pass "g: the budget has maxUnavailable 1 and AlwaysAllow" || fail "g: the budget is not as rendered"
echo "MEASURED g: budget status: $(kc -n "$NS" get pdb keycloak -o json | jq -c '{currentHealthy:.status.currentHealthy,desiredHealthy:.status.desiredHealthy,disruptionsAllowed:.status.disruptionsAllowed,expectedPods:.status.expectedPods}')"
g_pair "g2 two evictions, with the budget" yes
# a drain of a node that holds a Keycloak pod and NOT the database
DBNODES=$(kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db -o jsonpath='{.items[*].spec.nodeName}')
echo "database pod node(s): $DBNODES; Keycloak: $(pod_nodes)"
DRAIN=""
for p in keycloak-0 keycloak-1; do n=$(node_of "$p"); case " $DBNODES " in *" $n "*) ;; *) DRAIN=$n; break;; esac; done
[ -n "$DRAIN" ] && pass "g3: node $DRAIN holds a Keycloak pod and no database pod" || { fail "g3: every node with a Keycloak pod also holds the database pod, the drain would measure the wrong thing"; DRAIN=""; }
if [ -n "$DRAIN" ]; then
  uids > "$WK/old.uids"; pe python3 /s/probe.py start; T0=$(date -u +%s)
  kc drain "$DRAIN" --ignore-daemonsets --delete-emptydir-data --timeout=420s > "$WK/drain.log" 2>&1 && pass "g3: the drain finished" || { fail "g3: the drain did not finish"; tail -8 "$WK/drain.log"; }
  for i in $(seq 1 120); do ready_n 2 && cr_ready && break; sleep 5; done
  ready_n 2 && pass "g3: two Keycloak pods Ready after the drain, on $(pod_nodes)" || fail "g3: two pods not Ready after the drain"
  sleep 20; T1=$(date -u +%s)
  probe_report "$T0" "$T1" "g3 drain of one node, with the budget"
  pe python3 /s/probe.py finish | sed 's/^/[g3] /'
  grep -c 'cannot evict\|disruption budget' "$WK/drain.log" | sed 's/^/MEASURED g3: lines in the drain log about the budget: /'
  kc uncordon "$DRAIN" >/dev/null
fi

FINISHED=1
echo; echo "RESULT fails=$FAILS"
exit $FAILS
