#!/usr/bin/env bash
# SPIKE: Keycloak behind a proxy that forwards ONLY /realms/<platform realm>/ and /resources/ for the public host name.
# The admin console and the master realm are reachable inside the cluster only. Questions (see the numbered phases):
#   A  set a permanent password for a platform-realm user with kcadm.sh inside the pod (kubectl exec -it), no console, no port-forward,
#      neither password on a command line / in history / in logs / left in a file (kcadm prompts for both); then sign in through the proxy.
#   B  through the proxy with a real headless browser: sign-in page (theme), account page, changing a password there, "Forgot password?",
#      an emailed set-password link (execute-actions-email); every path the proxy refused.
#   C  (settled by run 3, removed from this script) hostname.admin = http://localhost:8080 + port-forward: the console works only with the master realm's frontendUrl too.
#   D  another pod on the internal address uses the admin API and execute-actions-email.
#   A6 delete the temporary admin, get back in with kc.sh bootstrap-admin.
# Plain Ubuntu 24.04 with Docker (a GitHub Actions ubuntu-24.04 runner). Needs sudo or root for the browser's system libraries.
#   hack/spike/public-prefix.sh          env: OUT (artifact dir, ./out)
# Stack: released charts keycloak-operator and keycloak 0.12.0 (the Krateo Keycloak image with the `krateo` theme) + CloudNativePG; a PLAIN realm
# `platform` (loginTheme/emailTheme krateo, three users without passwords, SMTP to mailpit) instead of krateo-keycloak-realm 0.22.0: the full realm
# chart needs the config KOG, oasgen, authn... none of which these questions involve.
# Every generated password lives in a mode-600 file and is never printed; transcripts are checked for it before they are written.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME=${CLUSTER_NAME:-kc-public-prefix}
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$WK/kubeconfig; mkdir -p "$WK/pw"; chmod 700 "$WK/pw"
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
KC_VERSION=${KC_CHARTS_VERSION:-0.12.0}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.28.3}
KIND_VERSION=${KIND_VERSION:-v0.30.0}
NS=krateo-system
REALM=krateo
PUBLIC_HOST=keycloak.example.test
PUBLIC=https://$PUBLIC_HOST
PF=8443            # host port the proxy Service is forwarded to; the browser and curl map $PUBLIC_HOST:443 to it
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
note() { echo "NOTE  $*"; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
SUDO=""; [ "$(id -u)" != 0 ] && SUDO=sudo
BG_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${BG_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  [ -s "$KCFG" ] && kc -n $NS exec keycloak-0 -- sh -c 'rm -f "$HOME/.keycloak/kcadm.config" /tmp/kcadm.config' >/dev/null 2>&1   # kcadm login file removed also when a step failed
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc -n $NS get keycloak -o yaml > "$OUT/keycloak-cr.yaml" 2>&1
    kc -n $NS logs deploy/proxy > "$OUT/proxy.log" 2>&1
    kc -n $NS logs keycloak-0 --tail=400 2>&1 | grep -v -i password > "$OUT/keycloak.log"
    kc -n $NS logs deploy/keycloak-operator --tail=100 2>&1 | grep -v -i password > "$OUT/operator.log"
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -1
  fi
  rm -rf "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

# ------------------------------------------------------------------------------------------------ tools
step "tools"
command -v docker >/dev/null || { echo "docker is required"; exit 1; }
if ! command -v kind >/dev/null; then
  curl -fsSL -o "$WK/kind" "https://kind.sigs.k8s.io/dl/$KIND_VERSION/kind-linux-amd64" && chmod +x "$WK/kind" && $SUDO mv "$WK/kind" /usr/local/bin/kind || exit 1
fi
if ! command -v kubectl >/dev/null; then
  V=$(curl -fsSL https://dl.k8s.io/release/stable.txt) && curl -fsSL -o "$WK/kubectl" "https://dl.k8s.io/release/$V/bin/linux/amd64/kubectl" && chmod +x "$WK/kubectl" && $SUDO mv "$WK/kubectl" /usr/local/bin/kubectl || exit 1
fi
command -v helm >/dev/null || { curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | $SUDO bash >/dev/null 2>&1 || exit 1; }
command -v jq >/dev/null || $SUDO apt-get install -y -qq jq >/dev/null 2>&1
command -v openssl >/dev/null || $SUDO apt-get install -y -qq openssl >/dev/null 2>&1
echo "kind $(kind version | head -1); kubectl $(kubectl version --client -o json | jq -r .clientVersion.gitVersion); helm $(helm version --short)"
python3 -m venv "$WK/venv" && "$WK/venv/bin/pip" install -q playwright requests > "$WK/pip.log" 2>&1 || { tail "$WK/pip.log"; exit 1; }
# system libraries as root, the browsers for THIS user (installing both as root put them in root's cache, where this user's Playwright did not look)
$SUDO "$WK/venv/bin/playwright" install-deps chromium > "$WK/pw-deps.log" 2>&1 || { tail -5 "$WK/pw-deps.log"; exit 1; }
"$WK/venv/bin/playwright" install chromium chromium-headless-shell > "$WK/pw-install.log" 2>&1 || { tail -5 "$WK/pw-install.log"; exit 1; }
"$WK/venv/bin/python" -I - > "$WK/pw-probe.log" 2>&1 <<'PY' && pass "tools and headless Chromium installed and it starts" || { echo "FAIL  the headless browser cannot start: $(tail -3 "$WK/pw-probe.log" | tr '\n' ' ')"; exit 1; }
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    b = p.chromium.launch(); pg = b.new_page(); pg.goto("data:text/html,<title>ok</title>"); assert pg.title() == "ok"; b.close()
PY

# ------------------------------------------------------------------------------------------------ cluster and stack
step "kind cluster"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
# API server audit log of pods/exec (level Request keeps the request URI, i.e. the command line), to the apiserver's stdout
NODE=$NAME-control-plane
cat > "$WK/audit-policy.yaml" <<YAML
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: [RequestReceived]
rules:
  - level: Request
    resources: [{group: "", resources: ["pods/exec"]}]
  - level: None
YAML
docker cp "$WK/audit-policy.yaml" $NODE:/etc/kubernetes/pki/audit-policy.yaml
docker exec $NODE sh -c "sed -i 's|^\\( *\\)- kube-apiserver\$|&\\n\\1- --audit-policy-file=/etc/kubernetes/pki/audit-policy.yaml\\n\\1- --audit-log-path=-|' /etc/kubernetes/manifests/kube-apiserver.yaml && grep -c audit /etc/kubernetes/manifests/kube-apiserver.yaml"
sleep 20; waitfor 60 kc get --raw /readyz && pass "API server back with the exec audit policy" || { fail "API server not back"; exit 1; }

step "CloudNativePG $CNPG_CHART_VERSION, keycloak-operator and keycloak $KC_VERSION (released charts)"
hm install cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
  && pass "cloudnative-pg" || { tail -20 "$WK/cnpg.log"; exit 1; }
hm install keycloak-operator oci://ghcr.io/krateo-blueprints/charts/keycloak-operator --version "$KC_VERSION" -n $NS --create-namespace \
  --set watchNamespaces=$NS --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 && pass "keycloak-operator $KC_VERSION" || { tail -20 "$WK/op.log"; exit 1; }
kc -n $NS rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator Ready" || { fail "operator not Ready"; exit 1; }
hm install keycloak oci://ghcr.io/krateo-blueprints/charts/keycloak --version "$KC_VERSION" -n $NS \
  --set keycloak.ingress.enabled=false --set keycloak.hostname=$PUBLIC --set keycloak.proxyHeaders=xforwarded > "$WK/kc.log" 2>&1 \
  && pass "keycloak chart $KC_VERSION (hostname $PUBLIC, proxy headers xforwarded, no Ingress)" || { tail -20 "$WK/kc.log"; exit 1; }
waitfor 90 kc -n $NS wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db --timeout=5s && pass "CNPG cluster Ready" || { fail "CNPG not Ready"; exit 1; }
waitfor 240 kc -n $NS wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak CR not Ready"; kc -n $NS get pods; exit 1; }
sleep 30; waitfor 120 kc -n $NS wait --for=condition=Ready pod/keycloak-0 --timeout=5s
kc -n $NS get pod keycloak-0 -o json | jq -r '"image: "+.status.containerStatuses[0].imageID'

step "mail sink, the realm (plain, theme krateo), the proxy"
kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: mailpit}
spec:
  replicas: 1
  selector: {matchLabels: {app: mailpit}}
  template:
    metadata: {labels: {app: mailpit}}
    spec:
      containers:
        - name: mailpit
          image: axllent/mailpit:v1.21
          ports: [{containerPort: 1025}, {containerPort: 8025}]
---
apiVersion: v1
kind: Service
metadata: {name: mailpit}
spec:
  selector: {app: mailpit}
  ports: [{name: smtp, port: 1025}, {name: http, port: 8025}]
YAML
kc -n $NS rollout status deploy/mailpit --timeout=300s >/dev/null && pass "mailpit" || { fail "mailpit"; exit 1; }
kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: k8s.keycloak.org/v2alpha1
kind: KeycloakRealmImport
metadata: {name: $REALM}
spec:
  keycloakCRName: keycloak
  realm:
    realm: $REALM
    enabled: true
    loginTheme: krateo
    emailTheme: krateo
    resetPasswordAllowed: true
    smtpServer: {host: mailpit.$NS.svc.cluster.local, port: "1025", from: keycloak@example.test, auth: "false", starttls: "false", ssl: "false"}
    users:
      - {username: erin, email: erin@example.test, firstName: Erin, lastName: Example, enabled: true, emailVerified: true}
YAML
waitfor 120 bash -c "kubectl --kubeconfig $KCFG -n $NS get keycloakrealmimport $REALM -o json | jq -e '.status.conditions[]?|select(.type==\"Done\" and .status==\"True\")'" \
  && pass "realm $REALM imported" || { fail "realm import not Done"; kc -n $NS get keycloakrealmimport $REALM -o yaml | tail -30; exit 1; }

# the proxy: TLS, forwards ONLY the two prefixes, 404 for the rest, every refused path logged (path only, no query)
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$PUBLIC_HOST" -addext "subjectAltName=DNS:$PUBLIC_HOST" -keyout "$WK/tls.key" -out "$WK/tls.crt" 2>/dev/null
kc -n $NS create secret tls proxy-tls --cert="$WK/tls.crt" --key="$WK/tls.key" >/dev/null
kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: proxy-conf}
data:
  nginx.conf: |
    events {}
    http {
      log_format seen 'SEEN refused=\$refused status=\$status \$request_method \$uri';
      access_log /dev/stdout seen;
      server {
        listen 443 ssl;
        server_name $PUBLIC_HOST;
        ssl_certificate /tls/tls.crt;
        ssl_certificate_key /tls/tls.key;
        set \$refused 0;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_buffer_size 16k;
        proxy_buffers 8 16k;
        location ^~ /realms/$REALM/ { proxy_pass http://keycloak-service.$NS.svc.cluster.local:8080; }
        location ^~ /resources/ { proxy_pass http://keycloak-service.$NS.svc.cluster.local:8080; }
        # exact: nginx would otherwise answer /realms/$REALM (no slash) with a 301 to the prefix
        location = /realms/$REALM { set \$refused 1; return 404; }
        location / { set \$refused 1; return 404; }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: proxy}
spec:
  replicas: 1
  selector: {matchLabels: {app: proxy}}
  template:
    metadata: {labels: {app: proxy}}
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          args: [nginx, -c, /conf/nginx.conf, -g, "daemon off;"]
          ports: [{containerPort: 443}]
          volumeMounts: [{name: conf, mountPath: /conf}, {name: tls, mountPath: /tls}]
      volumes:
        - {name: conf, configMap: {name: proxy-conf}}
        - {name: tls, secret: {secretName: proxy-tls}}
---
apiVersion: v1
kind: Service
metadata: {name: proxy}
spec:
  selector: {app: proxy}
  ports: [{name: https, port: 443}]
YAML
kc -n $NS rollout status deploy/proxy --timeout=300s >/dev/null && pass "proxy" || { fail "proxy"; kc -n $NS logs deploy/proxy | tail; exit 1; }
( while true; do kc -n $NS port-forward svc/proxy $PF:443 >/dev/null 2>&1; sleep 1; done ) & BG_PIDS+=($!)
( while true; do kc -n $NS port-forward svc/mailpit 18025:8025 >/dev/null 2>&1; sleep 1; done ) & BG_PIDS+=($!)
sleep 5
cu() { curl -sk --connect-to "$PUBLIC_HOST:443:127.0.0.1:$PF" "$@"; }
code() { cu -o /dev/null -w '%{http_code}' "$@"; }
[ "$(code $PUBLIC/realms/$REALM/.well-known/openid-configuration)" = 200 ] && pass "proxy forwards /realms/$REALM/ (discovery 200)" || fail "discovery not 200"
for p in /realms/master/.well-known/openid-configuration /admin/master/console/ /admin/ /metrics /health /realms/$REALM /; do
  [ "$(code $PUBLIC$p)" = 404 ] && pass "refused $p -> 404" || fail "$p not refused"
done
echo "--- what Keycloak itself answers to /realms/$REALM (no trailing slash), asked from inside the cluster through the proxy pod"
kc -n $NS exec deploy/proxy -- wget -S -O /dev/null http://keycloak-service.$NS.svc.cluster.local:8080/realms/$REALM 2>&1 | grep -E "HTTP/|Content-Type|Location" | sed 's/^ *//' | sed 's/^/keycloak: /'
kc -n $NS exec deploy/proxy -- wget -qO- http://keycloak-service.$NS.svc.cluster.local:8080/realms/$REALM 2>/dev/null | jq -c 'keys' | sed 's/^/keycloak body keys: /'
ISS0=$(cu $PUBLIC/realms/$REALM/.well-known/openid-configuration | jq -r .issuer)
echo "issuer (before): $ISS0"; [ "$ISS0" = "$PUBLIC/realms/$REALM" ] && pass "issuer is the public address" || fail "issuer is $ISS0"

# ------------------------------------------------------------------------------------------------ the pty driver (kubectl exec -it)
cat > "$WK/drive.py" <<'PY'
"""drive.py REDACT_FILE_OR_- ANSWER_FILES... -- command...
Runs command on a pty (like a person's terminal) and, whenever the output ends in a password prompt, types the next answer file's
content. The transcript is written to stdout with every answer redacted; if an answer appeared in the raw transcript (an echo) it is reported."""
import os, pty, re, select, sys, time
args = sys.argv[1:]
i = args.index("--")
answers = [open(p).read().strip() for p in args[:i]]
cmd = args[i + 1:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
buf = b""; raw = b""; used = 0; end = time.time() + 180
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 1)
    if r:
        try:
            d = os.read(fd, 4096)
        except OSError:
            break
        if not d:
            break
        raw += d; buf += d
        if used < len(answers) and re.search(rb"(?i)password[^\n]*[:?]\s*$", buf.decode(errors="replace").encode()):
            time.sleep(0.3)
            os.write(fd, (answers[used] + "\n").encode()); used += 1; buf = b""
_, st = os.waitpid(pid, 0)
text = raw.decode(errors="replace")
leak = [k for k, a in enumerate(answers) if a and a in text]
for a in answers:
    if a:
        text = text.replace(a, "***")
sys.stdout.write(text)
if leak:
    sys.stderr.write(f"LEAK: answer(s) {leak} appeared in the transcript (echoed)\n"); sys.exit(97)
if used < len(answers):
    sys.stderr.write(f"only {used} of {len(answers)} prompts were seen\n"); sys.exit(98)
sys.exit(os.waitstatus_to_exitcode(st))
PY
gen() { openssl rand -hex 16 > "$WK/pw/$1"; chmod 600 "$WK/pw/$1"; }
for u in alice1 alice2 bob1 carol1 dave1 dave2 erin1 rec1 rec2; do gen $u; done
KCADM=/opt/keycloak/bin/kcadm.sh
ADMIN_USER=$(kc -n $NS get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d)
kc -n $NS get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d > "$WK/pw/admin"; chmod 600 "$WK/pw/admin"
ex() { kc -n $NS exec keycloak-0 -- "$@"; }
tty_exec() { # <answer files> -- <command in pod>
  local a=(); while [ "$1" != "--" ]; do a+=("$1"); shift; done; shift
  python3 -I "$WK/drive.py" "${a[@]}" -- kubectl --kubeconfig "$KCFG" -n $NS exec -it keycloak-0 -- "$@"
}

# users of the platform realm created through the ADMIN API (kcadm, admin password prompted): unlike the users of a KeycloakRealmImport
# (imported WITHOUT the realm's default roles) they get default-roles-$REALM, hence the account audience in their tokens. erin stays the imported control.
step "users through the admin API (alice, bob, carol, dave); erin is the imported control"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" --config /tmp/kcadm.config > /dev/null 2>&1 || { fail "kcadm credentials to create users"; exit 1; }
for u in alice bob carol dave; do
  ex $KCADM create users -r $REALM -s username=$u -s email=$u@example.test -s firstName=${u^} -s lastName=Example -s enabled=true -s emailVerified=true --config /tmp/kcadm.config >/dev/null 2>&1 \
    && pass "user $u created through the admin API" || fail "could not create user $u"
done
ex sh -c 'rm -f /tmp/kcadm.config'
# ------------------------------------------------------------------------------------------------ A
step "A: kcadm.sh inside the pod"
{ echo "--- pod facts"; ex sh -c 'id; echo "HOME=$HOME"; ls -ld "$HOME" /tmp /opt/keycloak 2>&1; echo "--- mounts of the root file system"; grep " / " /proc/mounts; (touch /rootfs-probe && echo "root fs writable" && rm -f /rootfs-probe) 2>&1; (touch "$HOME/.probe" && echo "HOME writable" && rm -f "$HOME/.probe") 2>&1; (touch /tmp/.probe && echo "/tmp writable" && rm -f /tmp/.probe) 2>&1; echo "--- shells"; command -v bash sh'; } 2>&1 | tee "$OUT/a-pod-facts.txt"
echo "--- sign in (the password is prompted for, never given)"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" > "$OUT/a-credentials.txt" 2>"$OUT/a-credentials.err"; RC1=$?
sed 's/\r$//' "$OUT/a-credentials.txt"; cat "$OUT/a-credentials.err"
CFG=""
if [ $RC1 = 0 ]; then pass "A1 kcadm config credentials works with the default config location, no --config"; else
  note "A1 the default config location failed (rc=$RC1); retrying with --config /tmp/kcadm.config"
  CFG="--config /tmp/kcadm.config"
  tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" $CFG > "$OUT/a-credentials2.txt" 2>"$OUT/a-credentials2.err" && pass "A1b works with --config /tmp/kcadm.config" || { fail "A1b credentials failed"; cat "$OUT/a-credentials2.err"; }
fi
echo "--- where the config file is"; ex sh -c 'ls -la "$HOME/.keycloak" /tmp/kcadm.config 2>&1' | tee "$OUT/a-config-location.txt"
echo "--- set the permanent password of alice (prompted)"
tty_exec "$WK/pw/alice1" -- $KCADM set-password -r $REALM --username alice $CFG > "$OUT/a-setpassword.txt" 2>"$OUT/a-setpassword.err"; RC2=$?
sed 's/\r$//' "$OUT/a-setpassword.txt"; cat "$OUT/a-setpassword.err"
if [ $RC2 = 0 ]; then pass "A2 set-password with ONE prompt (the new password)"; else
  note "A2 with one answer failed (rc=$RC2); trying two answers (password and confirmation)"
  tty_exec "$WK/pw/alice1" "$WK/pw/alice1" -- $KCADM set-password -r $REALM --username alice $CFG > "$OUT/a-setpassword2.txt" 2>"$OUT/a-setpassword2.err" && pass "A2b set-password needs password + confirmation" || { fail "A2b set-password failed"; sed 's/\r$//' "$OUT/a-setpassword2.txt"; cat "$OUT/a-setpassword2.err"; }
fi
echo "--- the TEMPORARY variant: dave must change the password at the first sign-in (prompted)"
tty_exec "$WK/pw/dave1" -- $KCADM set-password -r $REALM --username dave --temporary $CFG > "$OUT/a-setpassword-temporary.txt" 2>"$OUT/a-setpassword-temporary.err" \
  && pass "A2t set-password --temporary (one prompt)" || { fail "A2t set-password --temporary"; sed 's/\r$//' "$OUT/a-setpassword-temporary.txt"; cat "$OUT/a-setpassword-temporary.err"; }
echo "--- the control user (imported, no default roles): a password for erin"
tty_exec "$WK/pw/erin1" -- $KCADM set-password -r $REALM --username erin $CFG > /dev/null 2>&1 && pass "erin password set" || fail "erin password"
echo "--- remove the config"
FILES=$(ex sh -c 'ls "$HOME/.keycloak/kcadm.config" /tmp/kcadm.config 2>/dev/null' | tr '\n' ' ')
echo "config files present: $FILES"
ex sh -c 'rm -f "$HOME/.keycloak/kcadm.config" /tmp/kcadm.config; rmdir "$HOME/.keycloak" 2>/dev/null; ls -la "$HOME/.keycloak" /tmp/kcadm.config 2>&1 | head -3' | tee "$OUT/a-config-removed.txt"
ex sh -c 'test ! -e "$HOME/.keycloak/kcadm.config" && test ! -e /tmp/kcadm.config' && pass "A3 the config file is gone" || fail "A3 a config file remains"
echo "--- leak checks (the passwords are read from stdin or a file, never an argument)"
LEAKS=0
for pw in admin alice1; do
  n=$(ex sh -c 'grep -rlsF -f /dev/stdin /tmp /home /root /opt/keycloak/data /opt/keycloak/conf "$HOME" 2>/dev/null | head -5' < "$WK/pw/$pw" | wc -l | tr -d ' ')
  [ "$n" = 0 ] && pass "A4 no file in the pod holds the $pw password (/tmp, home, data, conf)" || { fail "A4 $n file(s) in the pod hold the $pw password"; LEAKS=1; }
  n=$(kc -n $NS logs keycloak-0 --tail=-1 2>/dev/null | grep -cF -f "$WK/pw/$pw")
  [ "$n" = 0 ] && pass "A4 the pod log has no occurrence of the $pw password" || fail "A4 the pod log has $n line(s) with the $pw password"
done
echo "--- the audit log of the API server: the exec command lines it recorded (what an auditor can read)"
sleep 3
AUD=$(kc -n kube-system logs kube-apiserver-$NAME-control-plane 2>/dev/null | grep '"resource":"pods"' | grep '"subresource":"exec"' | grep -o '"requestURI":"[^"]*"' | sed 's/"requestURI":"//; s/"$//')
echo "$AUD" | python3 -I -c 'import sys,urllib.parse as u
for l in sys.stdin:
    q=u.urlparse(l.strip()).query
    c=[v for k,v in u.parse_qsl(q) if k=="command"]
    print("exec:", " ".join(c))' | sed 's/^/  /' | tee "$OUT/a-audit-exec.txt" | head -40
echo "(audited exec requests: $(echo "$AUD" | grep -c .))"
[ "$(echo "$AUD" | grep -c .)" -gt 0 ] && pass "A4 the audit log recorded the exec requests (the check below is meaningful)" || fail "A4 no exec request in the audit log (policy not active?)"
for pw in admin alice1 dave1; do
  n=$(echo "$AUD" | python3 -I -c 'import sys,urllib.parse as u; sys.stdout.write(u.unquote(sys.stdin.read()))' | grep -cF -f "$WK/pw/$pw")
  [ "$n" = 0 ] && pass "A4 no audited exec command line contains the $pw password" || fail "A4 an audited exec command line contains the $pw password"
done
ex sh -c 'ls -la "$HOME"/.bash_history "$HOME"/.sh_history 2>&1 | head -3' | sed 's/^/history: /'
kc -n $NS get pod keycloak-0 -o json | jq -r '"securityContext: "+(.spec.securityContext|tojson)+" container: "+(.spec.containers[0].securityContext|tojson)'

# ------------------------------------------------------------------------------------------------ B (and the A sign-in proof)
step "B: headless browser through the proxy"
# carol's emailed set-password link, by execute-actions-email, from inside the pod (kcadm, prompted for the admin password)
ADMIN_CFG="--config /tmp/kcadm.config"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" $ADMIN_CFG > /dev/null 2>&1 || fail "kcadm credentials for execute-actions-email"
ex $KCADM get users -r $REALM -q username=carol --fields id --format csv --noquotes $ADMIN_CFG > "$WK/carol.id" 2>/dev/null
CID=$(tr -d '\r\n ' < "$WK/carol.id")
if [ -n "$CID" ]; then
  ex $KCADM update users/$CID/execute-actions-email -r $REALM -b '["UPDATE_PASSWORD"]' -q client_id=account-console -q redirect_uri=$PUBLIC/realms/$REALM/account/ $ADMIN_CFG > "$OUT/b-execute-actions.txt" 2>&1 \
    && pass "B execute-actions-email sent for carol (UPDATE_PASSWORD)" || { fail "execute-actions-email failed"; cat "$OUT/b-execute-actions.txt"; }
else fail "could not read carol's id"; fi
ex sh -c 'rm -f /tmp/kcadm.config'
export PUBLIC_HOST PUBLIC REALM PF OUT PWDIR="$WK/pw"
"$WK/venv/bin/python" -I - <<'PY' 2>&1 | tee "$OUT/b-browser.txt"
import json, os, re, sys, time, urllib.request, urllib.parse
from playwright.sync_api import sync_playwright
HOST, PUBLIC, REALM, PF, OUT, PWD = (os.environ[k] for k in ("PUBLIC_HOST", "PUBLIC", "REALM", "PF", "OUT", "PWDIR"))
pw = lambda n: open(f"{PWD}/{n}").read().strip()
results = []; seen = {}; consoleerrs = []; failed = []; posts = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(("PASS  " if ok else "FAIL  ") + name + (f" ({detail})" if detail else "")); sys.stdout.flush()
def mails(to):
    for _ in range(40):
        try:
            d = json.load(urllib.request.urlopen(f"http://127.0.0.1:18025/api/v1/search?query={urllib.parse.quote('to:' + to)}"))
            if d.get("messages"):
                return d["messages"]
        except Exception: pass
        time.sleep(2)
    return []
def link_of(to, n=0):
    ms = mails(to)
    if not ms: return None
    m = json.load(urllib.request.urlopen(f"http://127.0.0.1:18025/api/v1/message/{ms[n]['ID']}"))
    t = m.get("Text") or ""
    f = re.findall(r"https://" + re.escape(HOST) + r"[^\s<>\"]+", t)
    return f[0] if f else None
def fill_new(page, new):
    page.wait_for_selector("input[type=password]", timeout=30000)
    for sel in ("input[name=password-new]", "input#password-new"):
        if page.locator(sel).count(): page.fill(sel, new); break
    else:
        page.locator("input[type=password]").first.fill(new)
    for sel in ("input[name=password-confirm]", "input#password-confirm"):
        if page.locator(sel).count(): page.fill(sel, new); break
    btn = page.get_by_role("button", name=re.compile(r"set password|submit|save|continue|update", re.I))
    if btn.count(): btn.first.click()
    else: page.keyboard.press("Enter")
def after(page, label):
    """what the page says after a submit: screenshot, error texts, the status of the POSTs"""
    page.wait_for_load_state("networkidle"); time.sleep(3)
    page.screenshot(path=f"{OUT}/{label}.png")
    errs = [t.strip()[:160] for t in page.locator("[class*=error], [class*=danger], [role=alert], #input-error, .kc-feedback-text, .pf-m-danger").all_inner_texts() if t.strip()]
    print(f"   [{label}] url={page.url.split('?')[0]} posts={posts[-3:]} errors={errs[:3]}"); sys.stdout.flush()
    return errs
def on_account(page, timeout=30000):
    """True once the browser is really on the account page (waits for the URL, not for network idleness)"""
    try:
        page.wait_for_url(lambda u: f"/realms/{REALM}/account" in u and "login-actions" not in u and "/protocol/" not in u, timeout=timeout)
        return True
    except Exception:
        return False
def open_link(page, url, label):
    """open an emailed link; an interstitial ('Click here to proceed') is clicked through; returns once the password form shows"""
    page.goto(url, wait_until="networkidle"); page.screenshot(path=f"{OUT}/{label}-1-opened.png")
    if not page.locator("input[type=password]").count():
        nxt = page.get_by_role("link", name=re.compile(r"proceed|continue|click here", re.I))
        if not nxt.count(): nxt = page.get_by_role("button", name=re.compile(r"proceed|continue|click here", re.I))
        print(f"   [{label}] interstitial page: {page.inner_text('body')[:120]!r}; proceed link/button found: {nxt.count() > 0}")
        if nxt.count(): nxt.first.click(); page.wait_for_load_state("networkidle")
        page.screenshot(path=f"{OUT}/{label}-2-after-proceed.png")
    return page.locator("input[type=password]").count() > 0
def login(page, user, password):
    page.wait_for_selector("input[name=username], input#username, input[type=text]", timeout=30000)
    page.locator("input[name=username], input#username, input[type=text]").first.fill(user)
    page.locator("input[type=password]").first.fill(password)
    page.keyboard.press("Enter")
with sync_playwright() as p:
    b = p.chromium.launch(args=[f"--host-resolver-rules=MAP {HOST} 127.0.0.1:{PF}"])
    def ctx():
        c = b.new_context(ignore_https_errors=True, viewport={"width": 1280, "height": 900})
        def rec(r):
            u = urllib.parse.urlparse(r.url)
            if u.hostname == HOST: seen[(u.path, r.status)] = seen.get((u.path, r.status), 0) + 1
            if u.hostname == HOST and r.request.method == "POST": posts.append((u.path, r.status))
        c.on("response", rec)
        c.on("requestfailed", lambda r: failed.append((r.url[:120], r.failure)))
        return c
    # A5 + B1: sign in as alice with the password set by kcadm; theme; account page
    c = ctx(); page = c.new_page(); page.on("console", lambda m: consoleerrs.append(m.text[:160]) if m.type == "error" else None)
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle")
    page.screenshot(path=f"{OUT}/b1-login.png")
    themed = any("/login/krateo/" in u for (u, s) in seen) or any("krateo" in u for (u, s) in seen)
    check("B1 the sign-in page loads from the public prefix and uses the krateo theme", "/realms/" in page.url and themed, page.url.split("?")[0])
    login(page, "alice", pw("alice1")); ok5 = on_account(page); page.wait_for_load_state("networkidle"); time.sleep(3)
    page.screenshot(path=f"{OUT}/b2-account.png")
    check("A5 alice signs in through the proxy with the password set by kcadm", ok5, page.url.split("?")[0])
    body = page.inner_text("body")
    check("B2 the account page rendered (Personal info / alice)", re.search(r"(?i)personal info|alice", body) is not None)
    # B3 change the password with the account page's own Account security > Signing in > Update (the console starts the Update password action itself)
    page.goto(f"{PUBLIC}/realms/{REALM}/account/#/security/signing-in", wait_until="networkidle"); time.sleep(2)
    page.screenshot(path=f"{OUT}/b3-signing-in.png")
    upd = page.get_by_role("button", name=re.compile(r"^(update|set up)$", re.I))
    print(f"   [b3] Signing in page: Update button(s) found: {upd.count()}; text: {page.inner_text('body')[:150]!r}")
    if upd.count():
        upd.first.click(); page.wait_for_load_state("networkidle"); time.sleep(2)
        page.screenshot(path=f"{OUT}/b3-update-password.png")
        if page.locator("input[type=password]").count():
            if page.locator("input[name=password]").count() and page.locator("input[name=password-new]").count():
                page.fill("input[name=password]", pw("alice1"))
            fill_new(page, pw("alice2")); after(page, "b3-after-update")
            check("B3 the Update password form of the account side was submitted and Keycloak returned to the account page", on_account(page), page.url.split("?")[0])
        else:
            check("B3 the Update button leads to a password form", False, page.url.split("?")[0])
    else:
        check("B3 the Signing in page offers the password Update button", False)
    c.close()
    c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "alice", pw("alice2"))
    new_ok = on_account(page)
    check("B3 after changing it on the account side, the NEW password signs in", new_ok, page.url.split("?")[0])
    c.close()
    c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "alice", pw("alice1"))
    old_ok = on_account(page, timeout=8000); time.sleep(1)
    bodytxt = page.inner_text("body")
    check("B3 control: the OLD password is refused by the login page with its own error message (and the browser never reaches the account page)",
          (not old_ok) and re.search(r"(?i)invalid (username|password)|incorrect|wrong", bodytxt) is not None and page.locator("input[type=password]").count() > 0 and new_ok, page.url.split("?")[0])
    page.screenshot(path=f"{OUT}/b3-old-password.png")
    c.close()
    # control: an IMPORTED user (no default roles, so no "account" audience in the token): the account page fails with a 401
    c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "erin", pw("erin1")); page.wait_for_load_state("networkidle"); time.sleep(3)
    page.screenshot(path=f"{OUT}/b2-control-erin.png")
    st = sorted({s for (u, s) in seen if u.startswith(f"/realms/{REALM}/account") and s in (401, 403)})
    check("B2 control: the imported user (no default roles) gets the account error, with a 401/403 from /realms/%s/account" % REALM, re.search(r"(?i)something went wrong", page.inner_text("body")) is not None and bool(st), f"statuses {st}")
    c.close()
    # A2t: dave, whose password was set with --temporary, is forced to change it at the first sign-in; the change works through the proxy
    c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "dave", pw("dave1")); page.wait_for_load_state("networkidle"); time.sleep(1)
    page.screenshot(path=f"{OUT}/a2t-forced-update.png")
    forced = page.locator("input[name=password-new], input#password-new").count() > 0
    check("A2t the temporary password sends dave to the Update password page at the first sign-in", forced, page.url.split("?")[0])
    if forced:
        fill_new(page, pw("dave2")); after(page, "a2t-after-update")
        check("A2t after the change dave lands in the account page", on_account(page), page.url.split("?")[0])
    c.close(); c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "dave", pw("dave2"))
    check("A2t dave signs in with the new password and is not asked again", on_account(page) and page.locator("input[name=password-new]").count() == 0, page.url.split("?")[0])
    c.close()
    # B4 Forgot password? (bob)
    c = ctx(); page = c.new_page()
    page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle")
    page.get_by_text(re.compile(r"forgot", re.I)).first.click(); page.wait_for_load_state("networkidle")
    page.screenshot(path=f"{OUT}/b4-forgot.png")
    page.locator("input[name=username], input#username, input[type=text]").first.fill("bob"); page.keyboard.press("Enter"); page.wait_for_load_state("networkidle")
    l = link_of("bob@example.test")
    check("B4 the Forgot password? mail arrived with a link on the public host", l is not None and l.startswith(PUBLIC + "/realms/" + REALM + "/"), (l or "none").split("?")[0])
    if l:
        form = open_link(page, l, "b4")
        check("B4 the mailed link leads to the set-password form", form)
        if form:
            fill_new(page, pw("bob1")); after(page, "b4-after-set")
        c.close(); c = ctx(); page = c.new_page()
        page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "bob", pw("bob1"))
        check("B4 bob signs in with the password set through the mailed link", on_account(page), page.url.split("?")[0])
    c.close()
    # B5 the emailed set-password link of execute-actions-email (carol)
    c = ctx(); page = c.new_page()
    l = link_of("carol@example.test")
    check("B5 the execute-actions-email mail arrived with a link on the public host", l is not None and l.startswith(PUBLIC + "/realms/" + REALM + "/"), (l or "none").split("?")[0])
    if l:
        form = open_link(page, l, "b5")
        check("B5 the emailed link (through its confirmation page) leads to the set-password form", form)
        if form:
            fill_new(page, pw("carol1")); after(page, "b5-after-set")
        c.close(); c = ctx(); page = c.new_page()
        page.goto(f"{PUBLIC}/realms/{REALM}/account", wait_until="networkidle"); login(page, "carol", pw("carol1"))
        check("B5 carol signs in with the password set through the emailed link", on_account(page), page.url.split("?")[0])
    c.close(); b.close()
json.dump({"paths": [[p, s, n] for (p, s), n in sorted(seen.items())], "console_errors": consoleerrs[:20], "request_failed": failed[:20]}, open(f"{OUT}/b-paths.json", "w"), indent=1)
print("RESULT", sum(1 for _, o in results if not o), "failed")
sys.exit(1 if any(not o for _, o in results) else 0)
PY
[ ${PIPESTATUS[0]} = 0 ] || FAILS=$((FAILS+1))
echo "--- paths the browser saw on the public host (path, status, count)"; jq -r '.paths[]|"\(.[1]) \(.[2])x \(.[0])"' "$OUT/b-paths.json" | sed 's#/resources/[^/]*/#/resources/<hash>/#' | sort | uniq -c | sort -rn | head -60
echo "--- console errors / failed requests"; jq -c '{console_errors, request_failed}' "$OUT/b-paths.json"
echo "--- second witness: the sign-in related requests as the PROXY saw them, in order (method status path)"
kc -n $NS logs deploy/proxy | grep -E "login-actions|openid-connect/(token|auth)|account" | awk '{print $2,$3,$4,$5}' | sed 's/refused=0 //' | grep -vE "/resources/" | head -120 | tee "$OUT/b-proxy-sequence.txt" | awk '{print "  "$0}' | head -120
echo "--- paths the proxy REFUSED (404 from the catch-all), with counts"
kc -n $NS logs deploy/proxy | grep "refused=1" | awk '{print $3,$4,$5}' | sed 's#^status=##' | sort | uniq -c | sort -rn | tee "$OUT/b-refused.txt"
[ -s "$OUT/b-refused.txt" ] || echo "(none refused during phase B)"

# ------------------------------------------------------------------------------------------------ D
step "D: another pod uses the INTERNAL address (chart defaults: no hostname-backchannel-dynamic) while /admin and master are closed outside"
kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: internal-client}
spec:
  restartPolicy: Never
  containers:
    - name: py
      image: python:3.12-alpine
      command: [sleep, "3600"]
      env:
        - {name: CLIENT_ID, valueFrom: {secretKeyRef: {name: keycloak-bootstrap-service, key: client-id}}}
        - {name: CLIENT_SECRET, valueFrom: {secretKeyRef: {name: keycloak-bootstrap-service, key: client-secret}}}
YAML
waitfor 60 kc -n $NS wait --for=condition=Ready pod/internal-client --timeout=5s && pass "D pod internal-client running" || { fail "D pod not Ready"; }
cat > "$WK/d.py" <<'PY'
import base64, json, os, re, socket, sys, time, urllib.parse, urllib.request
INT = "http://keycloak-service.krateo-system.svc.cluster.local:8080"
PUBLIC, REALM = os.environ["PUBLIC"], os.environ["REALM"]
def call(method, url, data=None, headers=None):
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        r = urllib.request.urlopen(req, timeout=30); return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
print("pod address:", socket.gethostbyname(socket.gethostname()))
code, body = call("POST", INT + "/realms/master/protocol/openid-connect/token", urllib.parse.urlencode(
    {"grant_type": "client_credentials", "client_id": os.environ["CLIENT_ID"], "client_secret": os.environ["CLIENT_SECRET"]}).encode(),
    {"Content-Type": "application/x-www-form-urlencoded"})
print("1. token in the master realm (client credentials):", code)
tok = json.loads(body).get("access_token") if code == 200 else None
if not tok: sys.exit(1)
pl = json.loads(base64.urlsafe_b64decode(tok.split(".")[1] + "=="))
print("   token iss claim:", pl.get("iss"), "| azp:", pl.get("azp"))
H = {"Authorization": "Bearer " + tok}
code, body = call("GET", f"{INT}/admin/realms/{REALM}/users", None, H)
print(f"1. GET /admin/realms/{REALM}/users:", code, "| users:", len(json.loads(body)) if code == 200 else "-")
uid = next(u["id"] for u in json.loads(body) if u["username"] == "alice")
before = {m["ID"] for m in json.load(urllib.request.urlopen("http://mailpit.krateo-system.svc.cluster.local:8025/api/v1/messages"))["messages"]}
code, _ = call("PUT", f"{INT}/admin/realms/{REALM}/users/{uid}/execute-actions-email?" + urllib.parse.urlencode(
    {"client_id": "account-console", "redirect_uri": PUBLIC + "/realms/" + REALM + "/account/"}), json.dumps(["UPDATE_PASSWORD"]).encode(), {**H, "Content-Type": "application/json"})
print("2. PUT execute-actions-email (alice):", code)
for _ in range(30):
    ms = json.load(urllib.request.urlopen("http://mailpit.krateo-system.svc.cluster.local:8025/api/v1/messages"))["messages"]
    new = [m for m in ms if m["ID"] not in before and any(t["Address"] == "alice@example.test" for t in m["To"])]
    if new: break
    time.sleep(2)
else:
    print("2. no mail arrived"); sys.exit(1)
text = json.load(urllib.request.urlopen("http://mailpit.krateo-system.svc.cluster.local:8025/api/v1/message/" + new[0]["ID"])).get("Text", "")
hosts = sorted({urllib.parse.urlparse(u).netloc for u in re.findall(r"https?://[^\s<>\"]+", text)})
print("2. host(s) of the link(s) in the mail:", hosts)
sys.exit(0 if hosts == [os.environ["PUBLIC"].split("//")[1]] else 2)
PY
kc -n $NS exec -i internal-client -- env PUBLIC=$PUBLIC REALM=$REALM python - < "$WK/d.py" 2>&1 | tee "$OUT/d-internal.txt"; [ ${PIPESTATUS[0]} = 0 ] && pass "D platform components reach /admin and master on the internal address; mail links carry the public host" || fail "D internal-address check failed"
echo "--- the same calls from outside, through the proxy (must be refused)"
for pth in /realms/master/protocol/openid-connect/token /admin/realms/$REALM/users; do echo "outside $pth -> $(code $PUBLIC$pth)"; done

# ------------------------------------------------------------------------------------------------ A6: the temporary admin is gone; the way back in
step "A6: delete the temporary admin, then get back in with kc.sh bootstrap-admin"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" $ADMIN_CFG > /dev/null 2>&1 || fail "A6 admin login before deleting"
AID=$(ex $KCADM get users -r master -q username=$ADMIN_USER -q exact=true --fields id --format csv --noquotes $ADMIN_CFG 2>/dev/null | tr -d '\r\n ')
echo "--- does kc.sh bootstrap-admin still work while the admin EXISTS (someone who lost the password runs it)?"
tty_exec -- env KC_HTTP_MANAGEMENT_PORT=9001 KC_LOG_CONSOLE_COLOR=false /opt/keycloak/bin/kc.sh bootstrap-admin user --username "$ADMIN_USER" --password:env KC_BOOTSTRAP_ADMIN_PASSWORD --no-prompt > "$OUT/a6-exists-same.txt" 2>&1; RCX=$?
echo "same username as the existing admin: rc=$RCX"; sed 's/\r$//' "$OUT/a6-exists-same.txt" | sed -E "s/\x1b\[[0-9;]*m//g" | grep -iE "exist|already|error|created|success" | head -4 | cut -c1-200
tty_exec "$WK/pw/rec2" "$WK/pw/rec2" -- env KC_HTTP_MANAGEMENT_PORT=9001 KC_LOG_CONSOLE_COLOR=false /opt/keycloak/bin/kc.sh bootstrap-admin user --username recovery-admin0 > "$OUT/a6-exists-other.txt" 2>&1; RCY=$?
echo "another username while admin exists: rc=$RCY"; sed 's/\r$//' "$OUT/a6-exists-other.txt" | sed -E "s/\x1b\[[0-9;]*m//g" | grep -iE "exist|already|error|created|success" | head -4 | cut -c1-200
[ $RCY = 0 ] && pass "A6 bootstrap-admin adds a second admin while the first exists (a different username works)" || fail "A6 bootstrap-admin with another username failed while admin exists"
[ $RCX = 0 ] && note "A6 bootstrap-admin with the EXISTING username succeeded (rc=0)" || note "A6 bootstrap-admin with the EXISTING username is refused (rc=$RCX)"
tty_exec "$WK/pw/rec2" -- $KCADM config credentials --server http://localhost:8080 --realm master --user recovery-admin0 $ADMIN_CFG > /dev/null 2>&1 && pass "A6 recovery-admin0 signs in" || fail "A6 recovery-admin0 does not sign in"
r0=$(ex $KCADM get users -r master -q username=recovery-admin0 -q exact=true --fields id --format csv --noquotes $ADMIN_CFG 2>/dev/null | tr -d '\r\n ')
[ -n "$r0" ] && ex $KCADM delete users/$r0 -r master $ADMIN_CFG >/dev/null 2>&1 && pass "A6 recovery-admin0 removed" || fail "A6 recovery-admin0 not removed"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" $ADMIN_CFG > /dev/null 2>&1 || fail "A6 admin login after the test"
ex $KCADM delete users/$AID -r master $ADMIN_CFG > "$OUT/a6-delete.txt" 2>&1 && pass "A6 the temporary admin user was deleted (kcadm delete users/<id> -r master)" || { fail "A6 delete"; cat "$OUT/a6-delete.txt"; }
ex sh -c 'rm -f /tmp/kcadm.config'
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user "$ADMIN_USER" $ADMIN_CFG > "$OUT/a6-login-gone.txt" 2>&1 \
  && fail "A6 the deleted admin still signs in" || pass "A6 the deleted admin can no longer sign in (no admin left)"
ex sh -c 'rm -f /tmp/kcadm.config'
echo "--- kc.sh bootstrap-admin user --help"
ex /opt/keycloak/bin/kc.sh bootstrap-admin user --help 2>&1 | head -40 | tee "$OUT/a6-help.txt"
P0=$(kc -n $NS get pod keycloak-0 -o jsonpath='{.metadata.uid}/{.status.containerStatuses[0].restartCount}')
echo "--- (prompt variant) kc.sh bootstrap-admin user --username recovery-admin   [password + confirmation prompted]"
t0=$(date +%s)
tty_exec "$WK/pw/rec1" "$WK/pw/rec1" -- env KC_HTTP_MANAGEMENT_PORT=9001 KC_LOG_CONSOLE_COLOR=false /opt/keycloak/bin/kc.sh bootstrap-admin user --username recovery-admin > "$OUT/a6-bootstrap1.txt" 2>"$OUT/a6-bootstrap1.err"; RCB=$?
echo "rc=$RCB, $(( $(date +%s) - t0 ))s"; sed 's/\r$//' "$OUT/a6-bootstrap1.txt" | sed -E "s/\x1b\[[0-9;]*m//g" | tail -12 | cut -c1-220; tail -3 "$OUT/a6-bootstrap1.err"
if [ $RCB != 0 ]; then
  note "A6 retry with --optimized"
  tty_exec "$WK/pw/rec1" "$WK/pw/rec1" -- env KC_HTTP_MANAGEMENT_PORT=9001 KC_LOG_CONSOLE_COLOR=false /opt/keycloak/bin/kc.sh bootstrap-admin user --username recovery-admin --optimized > "$OUT/a6-bootstrap1b.txt" 2>"$OUT/a6-bootstrap1b.err"; RCB=$?
  echo "rc=$RCB"; sed 's/\r$//' "$OUT/a6-bootstrap1b.txt" | tail -15; tail -5 "$OUT/a6-bootstrap1b.err"
fi
[ $RCB = 0 ] && pass "A6 kc.sh bootstrap-admin user ran in the pod while the server was running" || fail "A6 bootstrap-admin failed (rc=$RCB)"
P1=$(kc -n $NS get pod keycloak-0 -o jsonpath='{.metadata.uid}/{.status.containerStatuses[0].restartCount}')
[ "$P0" = "$P1" ] && pass "A6 the server was not restarted (pod $P0 unchanged)" || fail "A6 the pod changed: $P0 -> $P1"
tty_exec "$WK/pw/rec1" -- $KCADM config credentials --server http://localhost:8080 --realm master --user recovery-admin $ADMIN_CFG > "$OUT/a6-login-rec.txt" 2>&1 \
  && pass "A6 the running server accepts the new admin at once (no restart)" || { fail "A6 the new admin does not sign in"; sed 's/\r$//' "$OUT/a6-login-rec.txt" | tail -5; }
echo "--- (environment variable variant) the variable is read INSIDE the pod; names only:"
ex sh -c 'env | grep "^KC_BOOTSTRAP" | sed "s/=.*//"'
tty_exec -- env KC_HTTP_MANAGEMENT_PORT=9001 KC_LOG_CONSOLE_COLOR=false /opt/keycloak/bin/kc.sh bootstrap-admin user --username recovery-admin2 --password:env KC_BOOTSTRAP_ADMIN_PASSWORD --no-prompt > "$OUT/a6-bootstrap2.txt" 2>"$OUT/a6-bootstrap2.err"; RCE=$?
echo "rc=$RCE"; sed 's/\r$//' "$OUT/a6-bootstrap2.txt" | tail -8; tail -5 "$OUT/a6-bootstrap2.err"
[ $RCE = 0 ] && pass "A6 --password:env VAR works (the variable stays in the pod)" || fail "A6 the env variant failed (rc=$RCE)"
tty_exec "$WK/pw/admin" -- $KCADM config credentials --server http://localhost:8080 --realm master --user recovery-admin2 $ADMIN_CFG > /dev/null 2>&1 \
  && pass "A6 recovery-admin2 signs in with the password the env variable held" || fail "A6 recovery-admin2 does not sign in"
echo "--- how the recovery admins are removed"
tty_exec "$WK/pw/rec1" -- $KCADM config credentials --server http://localhost:8080 --realm master --user recovery-admin $ADMIN_CFG > /dev/null 2>&1
for u in recovery-admin recovery-admin2; do
  id=$(ex $KCADM get users -r master -q username=$u -q exact=true --fields id --format csv --noquotes $ADMIN_CFG 2>/dev/null | tr -d '\r\n ')
  [ -n "$id" ] && ex $KCADM delete users/$id -r master $ADMIN_CFG >/dev/null 2>&1 && pass "A6 $u removed (kcadm delete users/<id> -r master)" || fail "A6 could not remove $u"
done
ex sh -c 'rm -f /tmp/kcadm.config'; ex sh -c 'ls /tmp/kcadm.config "$HOME/.keycloak/kcadm.config" 2>&1 | head -2'
for pw in rec1 admin; do n=$(kc -n $NS logs keycloak-0 --tail=-1 | grep -cF -f "$WK/pw/$pw"); [ "$n" = 0 ] && pass "A6 the pod log has no occurrence of the $pw password" || fail "A6 the pod log holds the $pw password"; done
echo; echo "FAILS=$FAILS"; exit $FAILS
