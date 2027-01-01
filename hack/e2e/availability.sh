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
#   c  update    Auto: strategy and image set in one step (c), then only the image changes there (c2) and back (c2b); the update Job, its
#                exit codes, and the operator's right to create it
#   c3 update    Auto with the required spread and as many instances as machines: does the update Job find room, what are its pod phases
#   e  update    Explicit: first use, same revision, new revision
#   r  roll      the moment a pod closes, with 100 new connections a second from every node and some kept ones: a quiet control (no failure),
#                a control WITHOUT a shutdown delay (failures: the probe sees the gap), then ROLL_CHANGES rolling changes with the
#                chart's default (no failure), and a change of the delay alone with the default update strategy (rolling)
#   h  options   keycloak.additionalOptions[].secret: log-level from a Secret takes effect (control: not without), and a changed Secret
#                restarts the pods
#   f  renewal   the serving certificate renewed, with each of the three strategies (a rolling restart, whatever the strategy)
#   g  budget    two evictions back to back without and with keycloak.podDisruptionBudget, and a node drain with it (two instances)
#   g4 budget    ONE instance with the budget: disruptionsAllowed, one eviction accepted, a drain finishes with the pod Ready and with it
#                NOT Ready (the database is hibernated); control: a budget of minAvailable 1 hangs the drain (stopped after 60 s)
#
# PLACEMENT: from row a on, every row runs with the REQUIRED spread over nodes (hostname DoNotSchedule, zone ScheduleAnyway) that row a
# installs, NOT with the operator's default placement. Read the numbers of rows b to g4 as numbers with that placement.
# ROWS="f g" runs only those rows (default: a b c c3 e r h f g m s g4). The rows form a chain (b to e change the image and strategy one after
# the other from the chart's default), so run a subset from the start of a chain or alone (r, f, g, g4 set their own values).
# Before every row a hard PRECONDITION: the expected number of pods Ready with distinct uids, the custom resource Ready and 15 s of clean
# answers from the prober; if not met the row is NOT measured and the run fails. Every row with an expected outcome (rolling or a
# recreate) asserts it; an eviction counts as accepted only on Status Success and as refused only on 429 with "disruption budget".
#
# Every row prints "ROW <label>: samples, failed token requests, seconds the sign-in page was down, longest stretch" and the result of the
# sign-in in progress. A control that fails (a prober that sees nothing, a baseline that is not clean, a probe that cannot see a real outage)
# fails the run. Exit status: the number of FAILed lines; a last line "RESULT fails=N" always prints, "RESULT: aborted at <step>" when the
# script stops early. No credential is printed: the prober reads the admin credentials from the cluster's own Secret.
#
#   hack/e2e/availability.sh   (from the repo root; needs docker, kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out), KEYCLOAK_IMAGE_OLD (the image to change to, default the previous theme release of the same Keycloak version, so that the Auto row measures the update people really do),
#      ROLL_CHANGES (12), ROLL_CONTROL_CHANGES (3), BURST_RATE (20: new connections a second per kind and node) for row r;
#      ROLL_SET, ROLL_CONTROL_SET, ROLL_ALONE_SET: helm arguments instead of the chart's default, of the control without a delay and of the
#      change of the delay alone, to compare another setting.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-avail-e2e}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.1}
CMCTL_VERSION=${CMCTL_VERSION:-latest}
PY_IMAGE=${PY_IMAGE:-docker.io/library/python:3.13-alpine}
IMAGE_OLD=${KEYCLOAK_IMAGE_OLD:-ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.3.3@sha256:5cdd1162fb784c1caeb81c7a5ecdb34106c34973a829b5c5930084077e1d9bf3}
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

want() { case " ${ROWS:-a b c c3 e r h f g m s g4} " in *" $1 "*) return 0;; esac; return 1; }
probe_clean() { # the last 15 s: at least 12 samples, every token request and every sign-in page answered
  local rep; rep=$(probe_report $(( $(date -u +%s) - 15 )) "$(date -u +%s)" "precondition")
  echo "$rep" | grep -q 'token_failed=0 page_down_s=0 ' && [ "$(echo "$rep" | sed 's/.*samples=\([0-9]*\).*/\1/')" -ge 12 ]
}
# A hard precondition before every row: <n> pods Ready (distinct uids), the custom resource Ready and, with a prober (default), 15 s of
# clean answers. If it is not met the row is NOT measured and the run fails.
precond() { # <label> <n> [noprobe]
  local label=$1 n=$2 i ok=0 what=", 15 s of clean answers"
  [ "${3:-}" = noprobe ] && what=""
  for i in $(seq 1 90); do
    if ready_n "$n" && [ "$(uids | grep -c .)" = "$n" ] && cr_ready && { [ "${3:-}" = noprobe ] || probe_clean; }; then ok=1; break; fi
    sleep 5
  done
  [ "$ok" = 1 ] && { pass "[$label] precondition: $n pod(s) Ready, the custom resource Ready$what"; return 0; }
  fail "[$label] precondition NOT met, the row is not measured: $(pod_nodes)"; diag; return 1
}
pstart() { # <label>: open a sign-in that stays in progress across the change
  pe python3 /s/probe.py start > "$WK/start.out" 2>&1 && { pass "[$1] a sign-in is open (started before the change)"; return 0; }
  fail "[$1] could not open a sign-in: $(head -c 200 "$WK/start.out")"; return 1
}
verdict() { # <label> <roll|recreate|any> <report line> <finish line>
  case "$2" in
    roll) echo "$3" | grep -q 'token_failed=0 page_down_s=0 ' && echo "$4" | grep -q 'RESULT SIGNED-IN' \
            && pass "[$1] rolling as expected: no failed request, the sign-in in progress completed" || fail "[$1] expected a rolling change, got: $3 / $4";;
    recreate) local nums samples down
            nums=$(echo "$3" | sed -n 's/^ROW .*: samples=\([0-9][0-9]*\) token_failed=[0-9][0-9]* page_down_s=\([0-9][0-9]*\) longest_stretch_s=[0-9][0-9]*$/\1 \2/p')
            samples=${nums% *}; down=${nums#* }
            if [ -n "$nums" ] && [ "$samples" -ge 12 ] && [ "$down" -gt 0 ]; then pass "[$1] recreate as expected: the sign-in page was down $down s ($samples samples)"
            else fail "[$1] expected a recreate: needs a report with at least 12 samples and page_down_s above 0, got: '$3'"; fi;;
  esac
}
image_is() { pods_json | jq -e --arg i "$1" '[.items[]|select(.metadata.deletionTimestamp==null)|.spec.containers[0].image]|length>0 and all(.==$i)' >/dev/null; }

# one change: <label> <instances expected> <roll|recreate|any> <helm upgrade extra args...>; hard precondition first, carries a sign-in in
# progress across, asserts the expected outcome, records the phases of the update Job pod
change() {
  local label=$1 n=$2 expect=$3; shift 3
  local t0 t1 rep fin i jobs=""
  precond "$label" "$n" || return 1
  uids > "$WK/old.uids"; : > "$WK/jobph-$label.txt"
  pstart "$label" || true
  t0=$(date -u +%s)
  upgrade "$@" || { fail "[$label] helm upgrade"; return 1; }
  for i in $(seq 1 ${CHANGE_WAIT:-240}); do
    all_replaced "$n" "$WK/old.uids" && break
    jobs=$(kc -n "$NS" get pods -l app=keycloak-update-job -o json 2>/dev/null | jq -c --arg since "$(date -u -d "@$t0" +%Y-%m-%dT%H:%M:%SZ)" '[.items[]|select(.metadata.creationTimestamp>=$since)|{pod:.metadata.name,init:[.status.initContainerStatuses[]?|{n:.name,exit:.state.terminated.exitCode}],c:[.status.containerStatuses[]?|{n:.name,exit:.state.terminated.exitCode}]}]' 2>/dev/null)
    [ -n "$jobs" ] && [ "$jobs" != "[]" ] && echo "$jobs" > "$WK/job-$label.json"
    kc -n "$NS" get pods -l app=keycloak-update-job -o json 2>/dev/null | jq -r --arg t "$(( $(date -u +%s) - t0 ))" --arg since "$(date -u -d "@$t0" +%Y-%m-%dT%H:%M:%SZ)" '.items[]|select(.metadata.creationTimestamp>=$since)|"+\($t)s \(.metadata.name) \(.status.phase) \([.status.conditions[]?|select(.type=="PodScheduled" and .status=="False")|.reason]|join(","))"' >> "$WK/jobph-$label.txt" 2>/dev/null
    sleep 5
  done
  t1=$(date -u +%s)
  all_replaced "$n" "$WK/old.uids" && pass "[$label] all $n pods replaced and Ready" || { fail "[$label] the pods were not replaced and Ready in $(( ${CHANGE_WAIT:-240} * 5 / 60 )) minutes"; diag; }
  sleep 20
  rep=$(probe_report "$t0" "$(date -u +%s)" "$label"); echo "$rep"
  fin=$(pe python3 /s/probe.py finish); echo "[$label] $fin"
  verdict "$label" "$expect" "$rep" "$fin"
  echo "[$label] $(cond)"
  [ -s "$WK/job-$label.json" ] && echo "[$label] update Job pod exit codes: $(cat "$WK/job-$label.json")"
  [ -s "$WK/jobph-$label.txt" ] && echo "[$label] update Job pod phases (first sight of each): $(sort -u -k2,3 "$WK/jobph-$label.txt" | tr '\n' ';')"
  echo "[$label] seconds from the upgrade to all pods replaced and Ready: $((t1 - t0))"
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
pstart control || true
T0=$(date -u +%s); sleep 60; T1=$(date -u +%s)
probe_report "$T0" "$T1" "control, no change" | tee "$WK/ctl.txt"
grep -q 'token_failed=0 page_down_s=0 ' "$WK/ctl.txt" && pass "control: a quiet minute, every answer 200" || fail "control: the prober saw failures in a quiet minute"
pe python3 /s/probe.py finish | tee "$WK/fin.txt"
grep -q 'RESULT SIGNED-IN' "$WK/fin.txt" && pass "control: a sign-in started a minute earlier completes" || fail "control: a sign-in started a minute earlier did not complete"

# ---- a. scheduling ----------------------------------------------------------------------------------------------------------------
LABELS='app: keycloak
            app.kubernetes.io/managed-by: keycloak-operator
            app.kubernetes.io/instance: keycloak
            app.kubernetes.io/component: server'
hard_values() { # a required spread over nodes (and a soft one over zones); every later upgrade carries it, so rows b to g run with it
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
}
wait_replaced() { # <n> : after a change of the pod template, wait until every pod is new and Ready
  local i; for i in $(seq 1 120); do all_replaced "$1" "$WK/old.uids" && return 0; sleep 5; done; return 1
}
step "a. scheduling"
if want a; then
  precond "a" 2 || true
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
  hard_values
  uids > "$WK/old.uids"
  upgrade && pass "upgrade with the required spread over nodes" || fail "upgrade with the required spread"
  # a changed pod template rolls the pods; the constraint only applies to the NEW pods, so look only after both are replaced
  wait_replaced 2 && pass "a3: both pods replaced and Ready after the scheduling change" || fail "a3: the pods were not replaced after the scheduling change"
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
  upgrade && pass "a4: back to 2 instances" || fail "a4: back to 2 instances"
  precond "a4 back" 2 || true
else
  hard_values; uids > "$WK/old.uids"; upgrade && wait_replaced 2 && pass "hard placement applied (row a not run)" || fail "hard placement not applied"
fi
echo "pods: $(pod_nodes)"

# ---- b. default strategy -----------------------------------------------------------------------------------------------------------
if want b; then
  step "b. update: default strategy, image $IMAGE_NEW -> $IMAGE_OLD (hard placement from row a)"
  KC_ARGS=(--set keycloak.image="$IMAGE_OLD")
  change "b default, image change" 2 recreate
  echo "MEASURED b: the StatefulSet's update annotations: $(kc -n "$NS" get sts keycloak -o json | jq -c '.metadata.annotations|with_entries(select(.key|test("recreate|revision";"i")))')"
else KC_ARGS=(--set keycloak.image="$IMAGE_OLD"); fi

# ---- c. Auto ---------------------------------------------------------------------------------------------------------------------------
if want c; then
  step "c. update: Auto"
  echo "operator may create Jobs: $(kc auth can-i create jobs.batch --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1), may list pods: $(kc auth can-i list pods --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1)"
  [ "$(kc auth can-i create jobs.batch --as=system:serviceaccount:$NS:keycloak-operator -n "$NS" 2>&1)" = yes ] && pass "c: the operator's service account may create Jobs in the namespace (same namespace as Keycloak)" || fail "c: the operator's service account may not create Jobs"
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW")
  change "c Auto set in the same step as the image change" 2 roll
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_OLD")
  change "c2 Auto already set, only the image changes" 2 roll
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW")
  change "c2b Auto already set, only the image changes back" 2 roll
  echo "c: lines with \"forbidden\" in the operator log: $(kc -n "$NS" logs deploy/keycloak-operator 2>&1 | grep -ci forbidden)"
  echo "MEASURED c: update Jobs seen: $(kc -n "$NS" get jobs -l app=keycloak-update-job --no-headers 2>&1 | head -3)"
else KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW"); fi

# ---- c3. Auto with the required placement on as many machines as instances ----------------------------------------------------------
if want c3; then
  step "c3. update: Auto, required spread, 3 instances on 3 machines"
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW" --set keycloak.instances=3)
  uids > "$WK/old.uids"; upgrade && pass "c3: 3 instances" || fail "c3: upgrade to 3 instances"
  waitfor 60 ready_n 3; echo "c3 placement: $(pod_nodes)"
  CHANGE_WAIT=120 change "c3 Auto, 3 instances on 3 machines (required spread), image change" 3 any --set keycloak.image="$IMAGE_OLD"
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW")
  upgrade && pass "c3: back to 2 instances and the default image" || fail "c3: restore"
  waitfor 120 image_is "$IMAGE_NEW"; precond "c3 restore" 2 || true
fi

# ---- e. Explicit --------------------------------------------------------------------------------------------------------------------------
if want e; then
  step "e. update: Explicit"
  KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r1 --set keycloak.image="$IMAGE_OLD")
  change "e1 Explicit r1, first use, image change" 2 recreate
  KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r1 --set keycloak.image="$IMAGE_NEW")
  change "e2 Explicit r1, same revision, image change" 2 roll
  KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=r2 --set keycloak.image="$IMAGE_OLD")
  change "e3 Explicit r2, new revision, image change" 2 recreate
fi

# ---- r. the moment a pod closes -------------------------------------------------------------------------------------------------------------
# Kubernetes sends the stop signal to a pod at the same moment as it takes the pod out of the Service, so for a while other nodes still open
# connections to a pod that is closing. The prober of the other rows asks once a second and rarely hits that moment: 2 misses in 29
# rolling changes. Here every node opens new connections all the time, so the gap shows in a few changes, and the times are written down.
ROLL_CHANGES=${ROLL_CHANGES:-12}; ROLL_CONTROL_CHANGES=${ROLL_CONTROL_CHANGES:-3}; BURST_RATE=${BURST_RATE:-20}
read -ra ROLL_DEFAULT <<< "${ROLL_SET:-}"                                             # empty: the chart's default
read -ra ROLL_NO_DELAY <<< "${ROLL_CONTROL_SET:---set keycloak.shutdown.delaySeconds=0}"   # the control: the pod closes at once
read -ra ROLL_ALONE <<< "${ROLL_ALONE_SET:---set keycloak.shutdown.delaySeconds=6}"        # the change of the delay alone
BURST_PODS=""
burst_pods() { # one more prober on every worker node, so that the connections go through every node's own rules; removed after the row
  local n ip; ip=$(kc -n "$NS" get svc keycloak-service -o jsonpath='{.spec.clusterIP}')
  for n in $(kc get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].metadata.name}'); do
    kc -n "$NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: burst-$n
spec:
  nodeName: $n
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
    - name: probe
      image: $PY_IMAGE
      command: ["sleep", "infinity"]
      env:
        - name: BASE
          value: http://$ip:8080
      volumeMounts:
        - name: s
          mountPath: /s
  volumes:
    - name: s
      configMap:
        name: probe-script
YAML
    BURST_PODS="$BURST_PODS burst-$n"
  done
  for n in $BURST_PODS; do kc -n "$NS" wait --for=condition=Ready "pod/$n" --timeout=300s >/dev/null || return 1; done
}
# What each node chose: a node keeps the pod address it chose for a client's address and port, and an attempt that got no answer (the pod's
# address was already gone) keeps it for 120 seconds more. The control without a delay leaves such entries; a later connection from the same
# port would then fail because of the control. So the choices are written down, and a series starts only when none is left.
NODES=$(kc get nodes -o jsonpath='{.items[*].metadata.name}'); NAT_PIDS=""
nat_start() {
  local n; SVC_IP=$(kc -n "$NS" get svc keycloak-service -o jsonpath='{.spec.clusterIP}'); mkdir -p "$OUT/burst"
  for n in $NODES; do
    docker exec "$n" sh -c 'command -v conntrack && command -v pkill' >/dev/null || return 1
    python3 "$ROOT/hack/e2e/availability-probe.py" watch-nat "$OUT/burst/$n.nat" -- docker exec "$n" conntrack -E -e NEW -b 8388608 -p tcp -d "$SVC_IP" --orig-port-dst 8080 2>>"$OUT/burst/watch.err" & NAT_PIDS="$NAT_PIDS $!"
  done
}
# shellcheck disable=SC2086 # a list of process ids
nat_stop() { local n; for n in $NODES; do docker exec "$n" pkill -x conntrack; done; wait $NAT_PIDS 2>/dev/null; }
nat_left() { # how many open or unanswered entries for the Service point to an address that is no pod of it any more
  local n live; live=" $(pods_json | jq -r '.items[]|select(.metadata.deletionTimestamp==null)|.status.podIP' | tr '\n' ' ')"
  for n in $NODES; do docker exec "$n" conntrack -L -p tcp -d "$SVC_IP" --orig-port-dst 8080 2>/dev/null || echo "unreadable $n"; done | awk -v live="$live" '
    /^unreadable/ {k++; next}
    $4 != "TIME_WAIT" && $4 != "CLOSE" { c = 0; for (i = 5; i <= NF; i++) if ($i ~ /^src=/ && ++c == 2 && !index(live, " " substr($i, 5) " ")) k++ }
    END {print k + 0}'
}
nat_clean() { [ "$(nat_left)" = 0 ]; }
burst_start() { # <file name>
  local f=$1 p ips; BURST_PIDS=""; WATCH_PIDS=""; mkdir -p "$OUT/burst"
  ips=$(pods_json | jq -r '.items[]|select(.metadata.deletionTimestamp==null)|.status.podIP' | tr '\n' ' ')
  python3 "$ROOT/hack/e2e/availability-probe.py" watch "$OUT/burst/$f.pods" -- kubectl --kubeconfig "$KCFG" -n "$NS" get pods -l "$SEL" -w \
    -o jsonpath='{.metadata.name}|{.metadata.uid}|{.status.podIP}|{.metadata.deletionTimestamp}{"\n"}' 2>>"$OUT/burst/watch.err" & WATCH_PIDS="$WATCH_PIDS $!"
  python3 "$ROOT/hack/e2e/availability-probe.py" watch "$OUT/burst/$f.slices" -- kubectl --kubeconfig "$KCFG" -n "$NS" get endpointslices -l kubernetes.io/service-name=keycloak-service -w \
    -o jsonpath='{.endpoints[*].targetRef.uid}|{.endpoints[*].conditions.ready}{"\n"}' 2>>"$OUT/burst/watch.err" & WATCH_PIDS="$WATCH_PIDS $!"
  # shellcheck disable=SC2086 # the addresses and the pods are lists
  { pe env BURST_RATE="$BURST_RATE" python3 /s/probe.py burst /work/burst "$f" token,page,kept $ips > "$WK/burst-probe.txt" 2>&1 & BURST_PIDS="$BURST_PIDS $!"
    for p in $BURST_PODS; do kc -n "$NS" exec "$p" -- env BURST_RATE="$BURST_RATE" python3 /s/probe.py burst /tmp/burst "$f" discovery > "$WK/burst-$p.txt" 2>&1 & BURST_PIDS="$BURST_PIDS $!"; done; }
}
burst_stop() { # <file name>: stops the probers, brings the logs to OUT/burst and prints the analysis; BURST_OUT is its text
  local f=$1 p
  pe touch /work/burst/stop; for p in $BURST_PODS; do kc -n "$NS" exec "$p" -- touch /tmp/burst/stop; done
  # shellcheck disable=SC2086
  { wait $BURST_PIDS; kill $WATCH_PIDS; wait $WATCH_PIDS; } 2>/dev/null
  pe cat "/work/burst/$f.log" > "$OUT/burst/$f.probe.log"; pe rm -rf /work/burst
  for p in $BURST_PODS; do kc -n "$NS" exec "$p" -- cat "/tmp/burst/$f.log" > "$OUT/burst/$f.$p.log"; kc -n "$NS" exec "$p" -- rm -rf /tmp/burst; done
  BURST_OUT=$(python3 "$ROOT/hack/e2e/availability-probe.py" analyse "$OUT/burst" "$f" 2>&1); echo "$BURST_OUT"
}
burst_n() { echo "$BURST_OUT" | sed -n "s/^BURST .*[: ]$1=\([0-9][0-9]*\).*/\1/p" | head -1; }
burst_enough() { # the load was really there: at least 80 % of the wanted new connections a second (token and page here, one kind per worker)
  local want=$(( BURST_RATE * (2 + $(echo "$BURST_PODS" | wc -w)) * 8 / 10 )) got; got=$(burst_n per_second); [ "${got:-0}" -ge "$want" ]
}
roll_one() { # <label> <helm upgrade args...>: one change under the burst; BURST_OUT and ROLL_FAILED (every failed request, - when not measured)
  local label=$1 f; shift; f=${label// /_}; ROLL_FAILED=-
  precond "$label" 2 || return 1
  uids > "$WK/old.uids"
  burst_start "$f"; sleep 10
  upgrade "$@" || { fail "[$label] helm upgrade"; burst_stop "$f" >/dev/null; return 1; }
  wait_replaced 2 || { fail "[$label] the pods were not replaced and Ready"; diag; burst_stop "$f"; return 1; }
  sleep 10; burst_stop "$f"
  [ "$(echo "$BURST_OUT" | grep -c '^CLOSE ')" = 2 ] || { fail "[$label] the watches did not see two pods deleted"; return 1; }
  burst_enough || { fail "[$label] too few connections: $(burst_n per_second) a second"; return 1; }
  ROLL_FAILED=$(( $(burst_n failed_new) + $(burst_n failed_kept_busy) + $(burst_n failed_kept_idle) ))
}
roll_series() { # <label> <changes> <helm args...>: SERIES_SEEN (changes with a failure), SERIES_DONE (changes measured), SERIES_FAILED (failed requests)
  local label=$1 n=$2 k im; shift 2; SERIES_SEEN=0; SERIES_DONE=0; SERIES_FAILED=0
  # the settings first, outside the burst: the pods that are replaced below must already run with them
  KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=roll --set keycloak.image="$IMAGE_NEW" "$@")
  uids > "$WK/old.uids"; upgrade && pass "[$label] settings applied" || { fail "[$label] settings"; return 1; }
  sleep 30; waitfor 120 image_is "$IMAGE_NEW"; precond "$label" 2 || return 1
  echo "MEASURED [$label] entries on the nodes that still point to a pod that is gone: $(nat_left)"
  waitfor 72 nat_clean || { fail "[$label] entries that point to a pod that is gone are still there after 6 minutes"; return 1; }
  echo "MEASURED [$label] shutdown options of the pod: $(pods_json | jq -c '[.items[0].spec.containers[0].env[]|select(.name|test("SHUTDOWN"))|{(.name):.value}]|add // "none (Keycloak default)"'), grace period $(pods_json | jq '.items[0].spec.terminationGracePeriodSeconds') s"
  for k in $(seq 1 "$n"); do
    [ $((k % 2)) = 1 ] && im=$IMAGE_OLD || im=$IMAGE_NEW
    KC_ARGS=(--set keycloak.update.strategy=Explicit --set keycloak.update.revision=roll --set keycloak.image="$im" "$@")
    roll_one "$label $k" || continue
    SERIES_DONE=$((SERIES_DONE+1)); SERIES_FAILED=$((SERIES_FAILED+ROLL_FAILED)); [ "$ROLL_FAILED" -gt 0 ] && SERIES_SEEN=$((SERIES_SEEN+1))
  done
  echo "SERIES [$label] changes=$SERIES_DONE of $n, with a failed request=$SERIES_SEEN, failed requests=$SERIES_FAILED"
  [ "$SERIES_DONE" = "$n" ]
}
if want r; then
  step "r. the moment a pod closes"
  echo "MEASURED r: kube-proxy: $(kc -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep -E '^mode:|minSyncPeriod' | tr -s ' \n' ' ')"
  burst_pods && pass "r: a prober on every worker node" || fail "r: the probers on the worker nodes are not Ready"
  nat_start && pass "r: every node writes down which pod it chooses" || fail "r: no conntrack on a node"
  if precond r 2; then
    burst_start quiet; sleep 60; burst_stop quiet
    if burst_enough && [ "$(burst_n failed_new)" = 0 ] && [ "$(burst_n failed_kept_busy)" = 0 ] && [ "$(burst_n failed_kept_idle)" = 0 ] && [ "$(burst_n closing_answers)" = 0 ]; then
      pass "r control: a minute without a change, $(burst_n new_connections) new connections, no failure and no closing answer"
      if roll_series "r no delay" "$ROLL_CONTROL_CHANGES" "${ROLL_NO_DELAY[@]}" && [ "$SERIES_SEEN" -gt 0 ]; then pass "r control: without a shutdown delay the probe sees the gap ($SERIES_FAILED failed requests in $SERIES_DONE changes)"
      else fail "r control: without a shutdown delay the probe saw no gap, or not every change was measured: the rows below prove nothing"; fi
      if roll_series "r default" "$ROLL_CHANGES" "${ROLL_DEFAULT[@]}" && [ "$SERIES_FAILED" = 0 ]; then pass "r: $SERIES_DONE rolling changes with the chart's default, no failed request"
      else fail "r: with the chart's default $SERIES_FAILED requests failed, in $SERIES_SEEN of $SERIES_DONE measured changes ($ROLL_CHANGES wanted)"; fi
      KC_ARGS=(--set keycloak.image="$(pods_json | jq -r '.items[0].spec.containers[0].image')" "${ROLL_ALONE[@]}")
      if roll_one "r delay changed alone"; then
        [ "$ROLL_FAILED" = 0 ] && kc -n "$NS" get sts keycloak -o json | jq -e '.metadata.annotations["operator.keycloak.org/recreate-update"]=="false"' >/dev/null \
          && pass "r: a change of the delay alone is a rolling change with the operator's default strategy, no failed request" || fail "r: a change of the delay alone: $ROLL_FAILED failed requests; $(cond)"
      fi
    else fail "r control: failures, closing answers or too few connections in a minute WITHOUT a change: the row is not measured"; fi
  fi
  nat_stop
  # shellcheck disable=SC2086
  [ -n "$BURST_PODS" ] && kc -n "$NS" delete pod $BURST_PODS --wait=true >/dev/null
fi

# ---- h. an option from a Secret --------------------------------------------------------------------------------------------------------------
if want h; then
  step "h. keycloak.additionalOptions[].secret: log-level from a Secret"
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW")
  uids > "$WK/old.uids"; upgrade && pass "h: default strategy and image again" || fail "h: upgrade"
  waitfor 120 image_is "$IMAGE_NEW"; precond "h start" 2 noprobe || true
  dbg() { local n=0 p; for p in $(pods_json | jq -r '.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name'); do n=$((n + $(kc -n "$NS" logs "$p" 2>/dev/null | grep -c ' DEBUG '))); done; echo "$n"; }
  kc -n "$NS" create secret generic kc-opts --from-literal=log-level=DEBUG >/dev/null && pass "h: Secret kc-opts created (log-level, not sensitive)" || fail "h: Secret not created"
  c0=$(dbg); echo "h control: DEBUG lines in the pod logs without the option: $c0"
  [ "$c0" = 0 ] && pass "h control: no DEBUG line without the option" || fail "h control: DEBUG lines are there without the option, the row proves nothing"
  OPT=(--set 'keycloak.additionalOptions[0].name=log-level' --set 'keycloak.additionalOptions[0].secret.name=kc-opts' --set 'keycloak.additionalOptions[0].secret.key=log-level')
  uids > "$WK/old.uids"; upgrade "${OPT[@]}" && pass "h: upgrade with the option from the Secret" || fail "h: upgrade with the option"
  wait_replaced 2 && pass "h: pods replaced and Ready" || fail "h: pods not replaced"
  kc -n "$NS" get keycloak keycloak -o json | jq -e '.spec.additionalOptions|any(.name=="log-level" and .secret.name=="kc-opts" and .secret.key=="log-level" and (has("value")|not))' >/dev/null \
    && pass "h: the CR carries the secret reference and no value" || fail "h: the CR does not carry the secret reference"
  kc -n "$NS" get pod keycloak-0 -o json | jq -e '[.spec.containers[0].env[]|select(.name=="KC_LOG_LEVEL")|.valueFrom.secretKeyRef.name]==["kc-opts"]' >/dev/null \
    && pass "h: the pod reads KC_LOG_LEVEL from the Secret" || fail "h: KC_LOG_LEVEL does not come from the Secret"
  sleep 20; c1=$(dbg); echo "h: DEBUG lines with the option from the Secret: $c1"
  [ "$c1" -gt 0 ] && pass "h: the option from the Secret took effect (DEBUG lines in the logs)" || fail "h: no DEBUG line, the option from the Secret did not take effect"
  uids > "$WK/old.uids"; kc -n "$NS" create secret generic kc-opts --from-literal=log-level=INFO --dry-run=client -o yaml | kc apply -f - >/dev/null
  wait_replaced 2 && pass "h: a changed Secret replaced both pods (the operator restarts them)" || fail "h: the pods were not replaced after the Secret changed"
  sleep 20; c2=$(dbg); echo "h: DEBUG lines after the Secret says INFO: $c2"
  [ "$c2" = 0 ] && pass "h: the new value took effect (no DEBUG line)" || fail "h: DEBUG lines remain after the Secret changed"
  uids > "$WK/old.uids"; upgrade && wait_replaced 2 && pass "h: option removed again" || fail "h: option not removed"
fi

# ---- f. certificate renewal ---------------------------------------------------------------------------------------------------------------------
CERT_ARGS=(--set keycloak.http.certificate.enabled=true --set keycloak.http.tlsSecretName=kc-tls --set keycloak.http.certificate.issuerRef.name=kc-test-ca --set keycloak.image="$IMAGE_NEW")
F_OK=0
if want f; then
  step "f. the serving certificate"
  # f0 measures switching the certificate on ALONE: same image and default strategy before and after
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW")
  uids > "$WK/old.uids"; upgrade; waitfor 120 image_is "$IMAGE_NEW"; sleep 60; precond "f0 setup" 2 noprobe || true
  KC_ARGS=("${CERT_ARGS[@]}")
  CHANGE_WAIT=72 change "f0 certificate switched on, image and strategy unchanged" 2 any
  F_OK=1; ready_n 2 && cr_ready || F_OK=0
  if [ "$F_OK" = 0 ]; then
    fail "f: with the certificate on the pods are not Ready; the renewal rows are skipped"
    CERT_ARGS=(--set keycloak.image="$IMAGE_NEW"); KC_ARGS=("${CERT_ARGS[@]}"); upgrade; waitfor 120 ready_n 2
  else
    waitfor 24 kc -n "$NS" wait --for=condition=Ready certificate/keycloak-tls --timeout=5s && pass "f: Certificate keycloak-tls Ready" || fail "f: the Certificate is not Ready"
  fi
fi
renew() { # <label> <strategy args...>
  local label=$1; shift
  KC_ARGS=("${CERT_ARGS[@]}" "$@")
  upgrade && pass "[$label] strategy set" || fail "[$label] upgrade"
  sleep 75
  precond "$label" 2 || return 1
  local t0 sum0 rep fin
  uids > "$WK/old.uids"
  sum0=$(kc -n "$NS" get secret kc-tls -o jsonpath='{.data.tls\.crt}' | sha256sum | cut -c1-16)
  pstart "$label" || true
  t0=$(date -u +%s)
  cmctl renew keycloak-tls -n "$NS" --kubeconfig "$KCFG" >/dev/null 2>&1 && pass "[$label] cmctl renew" || fail "[$label] cmctl renew"
  SUM0=$sum0
  secret_changed() { [ "$(kc -n "$NS" get secret kc-tls -o jsonpath='{.data.tls\.crt}' | sha256sum | cut -c1-16)" != "$SUM0" ]; }
  waitfor 24 secret_changed && pass "[$label] a new certificate is in the Secret" || fail "[$label] the Secret did not change"
  wait_replaced 2 && pass "[$label] both pods replaced and Ready after the renewal" || { fail "[$label] the pods were not replaced after the renewal"; diag; }
  sleep 20
  rep=$(probe_report "$t0" "$(date -u +%s)" "$label"); echo "$rep"
  fin=$(pe python3 /s/probe.py finish); echo "[$label] $fin"
  verdict "$label" roll "$rep" "$fin"
}
if [ "$F_OK" = 1 ]; then
  renew "f1 renewal, default strategy" --set keycloak.update.strategy=
  renew "f2 renewal, Auto" --set keycloak.update.strategy=Auto
  renew "f3 renewal, Explicit" --set keycloak.update.strategy=Explicit --set keycloak.update.revision=r2
fi

# ---- g. disruption budget -------------------------------------------------------------------------------------------------------------------
evict_one() { # <pod>: ACCEPTED (Status Success), REFUSED (429, "disruption budget"), anything else is ERROR with the text
  local o
  o=$(kc create --raw "/api/v1/namespaces/$NS/pods/$1/eviction" -f - 2>&1 <<JSON
{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"$1","namespace":"$NS"}}
JSON
)
  if echo "$o" | grep -q '"status":"Success"'; then echo ACCEPTED
  elif echo "$o" | grep -q 'TooManyRequests' && echo "$o" | grep -qi 'disruption budget'; then echo REFUSED
  else echo "ERROR: $(echo "$o" | tr '\n' ' ' | cut -c1-200)"; fi
}
drain_node() { # <node> <timeout>: DRAIN_RC and DRAIN_S (seconds)
  local s; s=$(date +%s)
  kc drain "$1" --ignore-daemonsets --delete-emptydir-data --timeout="$2" > "$WK/drain.log" 2>&1; DRAIN_RC=$?
  DRAIN_S=$(( $(date +%s) - s ))
}
pdb_status() { kc -n "$NS" get pdb "${1:-keycloak}" -o json | jq -c '{currentHealthy:.status.currentHealthy,desiredHealthy:.status.desiredHealthy,disruptionsAllowed:.status.disruptionsAllowed,expectedPods:.status.expectedPods}'; }
g_pair() { # <label> <yes: the second eviction must be refused | no: both accepted> <roll|any>
  local label=$1 refuse=$2 expect=$3 p0 p1 r0 r1 t0 rep fin
  precond "$label" 2 || return 1
  p0=$(pods_json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name]|sort|.[0]'); p1=$(pods_json | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name]|sort|.[1]')
  uids > "$WK/old.uids"; pstart "$label" || true; t0=$(date -u +%s)
  r0=$(evict_one "$p0"); r1=$(evict_one "$p1")
  echo "[$label] eviction of $p0: $r0"; echo "[$label] eviction of $p1 right after: $r1"
  [ "$r0" = ACCEPTED ] && pass "[$label] the first eviction was accepted" || fail "[$label] the first eviction was not accepted: $r0"
  if [ "$refuse" = yes ]; then
    [ "$r1" = REFUSED ] && pass "[$label] the second eviction was refused by the budget (429)" || fail "[$label] the second eviction was not refused by the budget: $r1"
  else
    [ "$r1" = ACCEPTED ] && pass "[$label] without a budget the second eviction was accepted too" || fail "[$label] the second eviction was not accepted: $r1"
  fi
  for i in $(seq 1 120); do ready_n 2 && cr_ready && break; sleep 5; done
  ready_n 2 && pass "[$label] two pods Ready again" || fail "[$label] two pods not Ready after the evictions"
  sleep 20
  rep=$(probe_report "$t0" "$(date -u +%s)" "$label"); echo "$rep"; echo "$rep" > "$WK/g-last.txt"
  fin=$(pe python3 /s/probe.py finish); echo "[$label] $fin"
  verdict "$label" "$expect" "$rep" "$fin"
}
if want g; then
  step "g. PodDisruptionBudget, two instances"
  KC_ARGS=("${CERT_ARGS[@]}")
  upgrade && pass "g: strategy back to the default" || fail "g: upgrade"
  sleep 60
  rm -f "$WK/g-last.txt"
  g_pair "g1 two evictions, no budget" no any
  if [ ! -s "$WK/g-last.txt" ]; then fail "control: g1 was not measured, so the control is not either"
  elif grep -q 'page_down_s=0 ' "$WK/g-last.txt"; then fail "control: two evictions without a budget showed NO outage, the prober cannot see one"
  else pass "control: the prober sees the outage of two simultaneous evictions"; fi
  KC_ARGS=("${CERT_ARGS[@]}" --set keycloak.podDisruptionBudget.enabled=true)
  upgrade && pass "g: keycloak.podDisruptionBudget.enabled=true" || fail "g: upgrade with the budget"
  sleep 15
  kc -n "$NS" get pdb keycloak -o json | jq -e '.spec.maxUnavailable==1 and .spec.unhealthyPodEvictionPolicy=="AlwaysAllow"' >/dev/null && pass "g: the budget has maxUnavailable 1 and AlwaysAllow" || fail "g: the budget is not as rendered"
  precond "g budget" 2 || true
  echo "MEASURED g: budget status with two Ready pods: $(pdb_status)"
  g_pair "g2 two evictions, with the budget" yes roll
  # a drain of a node that holds a Keycloak pod and NOT the database
  if precond "g3" 2; then
    DBNODES=$(kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db -o jsonpath='{.items[*].spec.nodeName}')
    echo "database pod node(s): $DBNODES; Keycloak: $(pod_nodes)"
    DRAIN=""
    for p in keycloak-0 keycloak-1; do n=$(node_of "$p"); case " $DBNODES " in *" $n "*) ;; *) DRAIN=$n; break;; esac; done
    if [ -n "$DRAIN" ]; then
      pass "g3: node $DRAIN holds a Keycloak pod and no database pod"
      uids > "$WK/old.uids"; pstart g3 || true; T0=$(date -u +%s)
      drain_node "$DRAIN" 420s
      [ "$DRAIN_RC" = 0 ] && pass "g3: the drain finished in $DRAIN_S s" || { fail "g3: the drain did not finish ($DRAIN_S s)"; tail -8 "$WK/drain.log"; }
      for i in $(seq 1 120); do ready_n 2 && cr_ready && break; sleep 5; done
      ready_n 2 && pass "g3: two Keycloak pods Ready after the drain, on $(pod_nodes)" || fail "g3: two pods not Ready after the drain"
      sleep 20
      rep=$(probe_report "$T0" "$(date -u +%s)" "g3 drain of one node, with the budget"); echo "$rep"
      fin=$(pe python3 /s/probe.py finish); echo "[g3] $fin"
      verdict g3 roll "$rep" "$fin"
      echo "MEASURED g3: lines in the drain log about the budget: $(grep -c 'cannot evict\|disruption budget' "$WK/drain.log")"
      kc uncordon "$DRAIN" >/dev/null
    else fail "g3: every node with a Keycloak pod also holds the database pod, the drain would measure the wrong thing"; fi
  fi
fi

# ---- m. resources: what the pods carry when only requests are set -------------------------------------------------------------------
if want m; then
  step "m. keycloak.resources and db.cloudnativepg.resources, only requests"
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW" --set keycloak.resources.requests.cpu=400m --set db.cloudnativepg.resources.requests.cpu=100m --set db.cloudnativepg.resources.requests.memory=512Mi)
  upgrade && pass "m: upgrade with requests only" || fail "m: upgrade"
  sleep 60; waitfor 120 ready_n 2; precond "m" 2 noprobe || true
  kcres=$(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.spec.containers[0].resources}'); dbres=$(kc -n "$NS" get pod keycloak-db-1 -o jsonpath='{.spec.containers[?(@.name=="postgres")].resources}')
  echo "MEASURED m: Keycloak pod resources: $kcres"; echo "MEASURED m: database pod resources: $dbres"
  echo "$kcres" | jq -e '.requests.cpu=="400m" and .requests.memory=="1700Mi" and .limits.memory=="2Gi" and (.limits|has("cpu")|not)' >/dev/null \
    && pass "m: Keycloak has the CPU request, keeps the operator's memory request and limit, and no CPU limit" || fail "m: Keycloak pod resources are not as expected"
  echo "$dbres" | jq -e '.requests.cpu=="100m" and .requests.memory=="512Mi" and (has("limits")|not)' >/dev/null \
    && pass "m: the database has its requests and NO limit" || fail "m: the database pod has a limit or lacks a request"
fi

# ---- s. one instance: what a change costs -----------------------------------------------------------------------------------------------
if want s; then
  step "s. one instance: image change, Auto, switching the certificate on"
  S_IMG_ARGS=(--set keycloak.instances=1 --set keycloak.http.certificate.allowSingleInstance=true)
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW" "${S_IMG_ARGS[@]}")
  upgrade && pass "s: one instance, default strategy, default image" || fail "s: upgrade"
  sleep 60; waitfor 120 image_is "$IMAGE_NEW"; waitfor 90 ready_n 1
  KC_ARGS=(--set keycloak.image="$IMAGE_OLD" "${S_IMG_ARGS[@]}")
  change "s1 one instance, default strategy, image change" 1 any
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW" "${S_IMG_ARGS[@]}")
  change "s2 one instance, Auto, image change" 1 any
  KC_ARGS=(--set keycloak.update.strategy=Auto --set keycloak.image="$IMAGE_NEW" "${S_IMG_ARGS[@]}" --set keycloak.http.certificate.enabled=true --set keycloak.http.tlsSecretName=kc-tls --set keycloak.http.certificate.issuerRef.name=kc-test-ca)
  change "s3 one instance, certificate switched on alone" 1 any
fi

# ---- g4. one instance with the budget ------------------------------------------------------------------------------------------------------
# A drain can move the pod of the database operator too: its admission webhook then refuses the write for some seconds, so hib is tried again.
hib() { kc -n "$NS" annotate cluster.postgresql.cnpg.io keycloak-db "cnpg.io/hibernation=$1" --overwrite >/dev/null; }
kc_notready() { kc -n "$NS" get pod keycloak-0 -o json | jq -e '.status.conditions|any(.type=="Ready" and .status!="True")' >/dev/null; }
db_ready() { kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s; }
make_unready() { # the database goes away (hibernation), so Keycloak's readiness fails; returns 0 when the pod is not Ready
  waitfor 24 hib on || return 1
  waitfor 48 kc_notready
}
undo_unready() { # the database pod needs its own node (local storage), so it is uncordoned; a crash-looping pod waits out a backoff, so it is replaced
  kc uncordon "$DBNODE" >/dev/null; waitfor 24 hib off || return 1
  waitfor 60 db_ready || return 1
  kc -n "$NS" delete pod keycloak-0 --wait=false >/dev/null; waitfor 90 ready_n 1
}
off_db() { # make sure the only Keycloak pod is NOT on the database node before a drain
  if [ "$(node_of keycloak-0)" = "$DBNODE" ]; then
    kc cordon "$DBNODE" >/dev/null; kc -n "$NS" delete pod keycloak-0 --wait=false >/dev/null; sleep 5; waitfor 90 ready_n 1; kc uncordon "$DBNODE" >/dev/null
  fi
  [ "$(node_of keycloak-0)" != "$DBNODE" ]
}
if want g4; then
  step "g4. one instance with the budget (a drain must not hang)"
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW" --set keycloak.instances=1 --set keycloak.podDisruptionBudget.enabled=true)
  upgrade && pass "g4: instances=1, budget on" || fail "g4: upgrade"
  sleep 60; waitfor 90 ready_n 1; precond "g4" 1 noprobe || true
  DBNODE=$(kc -n "$NS" get pods -l cnpg.io/cluster=keycloak-db -o jsonpath='{.items[0].spec.nodeName}')
  kc cordon "$DBNODE" >/dev/null && echo "g4: the database node $DBNODE is cordoned until the pod has left it; every drain is of a node WITHOUT the database pod"
  echo "MEASURED g4: budget status, one Ready pod: $(pdb_status)"
  kc -n "$NS" get pdb keycloak -o json | jq -e '.status.disruptionsAllowed==1' >/dev/null && pass "g4: disruptionsAllowed is 1 with one instance" || fail "g4: disruptionsAllowed is not 1 with one instance"
  r=$(evict_one keycloak-0)
  [ "$r" = ACCEPTED ] && pass "g4: one eviction of the only pod is ACCEPTED" || fail "g4: the eviction of the only pod was not accepted: $r"
  waitfor 90 ready_n 1; precond "g4 after the eviction" 1 noprobe || true
  kc uncordon "$DBNODE" >/dev/null
  N=$(node_of keycloak-0); echo "g4: Keycloak on $N, database on $DBNODE"
  if off_db; then N=$(node_of keycloak-0)
    drain_node "$N" 120s
    [ "$DRAIN_RC" = 0 ] && pass "g4a: with the pod Ready the drain finished in $DRAIN_S s" || { fail "g4a: with the pod Ready the drain did NOT finish ($DRAIN_S s)"; tail -5 "$WK/drain.log"; }
    kc uncordon "$N" >/dev/null; waitfor 90 ready_n 1; precond "g4a after" 1 noprobe || true
  else fail "g4a: the Keycloak pod is on the database node, the drain would measure the wrong thing"; fi
  N=$(node_of keycloak-0)
  if off_db && make_unready; then
    pass "g4b: the pod is not Ready (database hibernated)"
    echo "MEASURED g4b: budget status, pod not Ready: $(pdb_status)"
    drain_node "$N" 120s
    [ "$DRAIN_RC" = 0 ] && pass "g4b: with the pod NOT Ready the drain finished in $DRAIN_S s" || { fail "g4b: with the pod not Ready the drain did NOT finish ($DRAIN_S s)"; tail -5 "$WK/drain.log"; }
    kc uncordon "$N" >/dev/null
  else fail "g4b: could not make the pod not Ready, row not measured"; fi
  undo_unready && pass "g4: the database is back and the pod is Ready" || fail "g4: the pod is not Ready again after the database is back"
  CONTROLS=1; precond "g4 before the controls" 1 noprobe || CONTROLS=0
  # controls: the same drain with a budget of minAvailable 1 and the default policy must hang
  [ "$CONTROLS" = 1 ] || fail "g4 control: the pod is not Ready, the controls are NOT run"
  if [ "$CONTROLS" = 1 ]; then
  KC_ARGS=(--set keycloak.image="$IMAGE_NEW" --set keycloak.instances=1)
  upgrade && pass "g4 control: the chart's budget is off" || fail "g4 control: upgrade"
  no_pdb() { ! kc -n "$NS" get pdb keycloak; }
  waitfor 30 no_pdb && pass "g4 control: no chart budget left" || fail "g4 control: the chart's budget is still there"
  sleep 60; waitfor 90 ready_n 1
  kc -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: control-min-available
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: keycloak
      app.kubernetes.io/managed-by: keycloak-operator
      app.kubernetes.io/instance: keycloak
      app.kubernetes.io/component: server
YAML
  sleep 10; off_db; N=$(node_of keycloak-0)
  echo "MEASURED g4 control: status of minAvailable 1: $(pdb_status control-min-available)"
  kc -n "$NS" get pdb control-min-available -o json | jq -e '.status.currentHealthy==1 and .status.disruptionsAllowed==0' >/dev/null \
    && pass "g4 control: the pod is Ready (currentHealthy 1) and the control budget allows 0 disruptions" || fail "g4 control: the pod is not healthy under the control budget, the control proves nothing"
  drain_node "$N" 60s
  if [ "$DRAIN_RC" != 0 ]; then pass "g4 control: with minAvailable 1 and the pod Ready the drain HUNG (stopped after $DRAIN_S s)"
  else fail "g4 control: with minAvailable 1 the drain finished in $DRAIN_S s, the row proves nothing"; fi
  kc uncordon "$N" >/dev/null
  if make_unready; then
    echo "MEASURED g4 control: status of minAvailable 1, pod not Ready: $(pdb_status control-min-available)"
    drain_node "$N" 60s
    echo "MEASURED g4 control: with minAvailable 1 (default policy) and the pod NOT Ready the drain $([ "$DRAIN_RC" = 0 ] && echo "finished in $DRAIN_S s" || echo "hung (stopped after $DRAIN_S s)")"
    kc uncordon "$N" >/dev/null
  else fail "g4 control: could not make the pod not Ready"; fi
  undo_unready || fail "g4: the pod is not Ready again after the database is back"
  kc -n "$NS" delete pdb control-min-available >/dev/null
  fi
  kc uncordon "$DBNODE" >/dev/null
fi

FINISHED=1
echo; echo "RESULT fails=$FAILS"
exit $FAILS
