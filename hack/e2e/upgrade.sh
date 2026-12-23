#!/usr/bin/env bash
# Kind end-to-end of a Keycloak UPGRADE: the RELEASED stack (blueprint charts 0.14.0 from oci://ghcr.io/krateo-blueprints/charts:
# operator 26.8.3, Keycloak 26.8.3-0.2.0) is installed with CloudNativePG, cert-manager, the barman-cloud plugin and an in-cluster
# S3-compatible store (RustFS), object-store backups ENABLED; state is seeded; then BOTH charts are upgraded from THIS working tree
# with `helm upgrade` (operator first, then keycloak; explicit values, never --reuse-values) and everything is read back.
#
#   released stack -> seed (realm, sessions, policy, brute force, client, group, user, a LIVE session) -> base backup
#   -> RECORD (realm fields, user id, group, server version, migration_model) -> restore point T -> UPGRADE
#   -> Keycloak Ready on the new server, realm fields identical, user/group intact, sign-in, password policy enforced,
#      brute force on, the OLD refresh token (reported, not asserted), archiving, a NEW base backup
#   -> ROLLBACK (Keycloak DB migrations are one-way, so rollback is restore + serve + the old image): BOTH charts back to the
#      released ones, with db.cloudnativepg.recovery (target.time=T) and serve: recovery; the recovery Cluster's migration_model is
#      the OLD one, the old Keycloak serves from it, realm fields equal the pre-upgrade record, the original password signs in,
#      a person with a code app signs in with the password AND the code of that app (removed from the main database in the meantime),
#      the upgraded main Cluster is kept and untouched. Prints the exact values as a ROLLBACK-RECIPE block.
#
# Seeding is TEST-ONLY out-of-band setup through the Keycloak admin REST API. Why not the config KOG: it needs oasgen-provider, the
# Krateo CRDs and the KOG chart on top of a runner that already runs CNPG, the plugin, RustFS and Keycloak, and what is under
# test is that DATA SURVIVES A SERVER UPGRADE, not the KOG. The KOG writes the same objects through the same API.
#
#   hack/e2e/upgrade.sh   (repo root; needs kind, kubectl, helm, jq, curl, python3)
# Env: OUT (artifact dir, ./out); PREV_CHART_VERSION (0.14.0; CI also runs 0.9.0); REQUIRE_OPERATOR_CHANGE (1 = the operator version must change, a hard check; the 0.9.0 leg); TARGET_IMAGE (default: the working tree chart's keycloak.image);
#      PREV_IMAGE (default: the released chart's keycloak.image); CNPG_CHART_VERSION (0.29.1).
# Credentials are generated, kept in files of mode 600 and never printed.
# Output: PASS/FAIL/CHECK/EVIDENCE lines, then SUMMARY FAILS=n. Exit status: the number of FAILed lines (non-zero on a setup error).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-upgrade-e2e}
PREV_CHART_VERSION=${PREV_CHART_VERSION:-0.14.0}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.29.1}          # CloudNativePG 1.30.1
PLUGIN_CHART_VERSION=${PLUGIN_CHART_VERSION:-0.9.0}       # plugin-barman-cloud Helm chart (appVersion v0.16.0)
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.4}
RUSTFS_IMAGE=${RUSTFS_IMAGE:-rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620}
REG=oci://ghcr.io/krateo-blueprints/charts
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
check() { local ok=$1; shift; if [ "$ok" = 0 ]; then echo "CHECK PASS  $*"; else echo "CHECK FAIL  $*"; FAILS=$((FAILS+1)); fi; }
NS=keycloak-system
DB=keycloak-db
PF_PID= WATCH_PID=
PORT=$((18000 + RANDOM % 900)); U=http://127.0.0.1:$PORT

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/pods.txt" 2>&1
    kc get cluster,backup,scheduledbackup,objectstore,keycloak -A -o yaml 2>&1 | grep -v '^\s*\(data\|ACCESS\)' > "$OUT/objects.yaml"
    if [ $rc != 0 ] || [ $FAILS != 0 ]; then
      kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -200 > "$OUT/events.txt"
      kc -n "$NS" logs deploy/keycloak-operator --tail=200 > "$OUT/keycloak-operator.log" 2>&1
      kc -n "$NS" logs keycloak-0 --tail=300 > "$OUT/keycloak.log" 2>&1
      kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=150 > "$OUT/plugin.log" 2>&1
      kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=3000 > "$OUT/cnpg-operator.log" 2>&1
      for p in $(kc -n "$NS" get pods -o name 2>/dev/null | grep "$DB"); do
        kc -n "$NS" logs "$p" --all-containers --tail=120 > "$OUT/$(basename "$p").log" 2>&1
      done
    fi
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# psql as the postgres superuser on the primary pod of cluster $1, database keycloak
sql() { local c=$1; shift; kc -n "$NS" exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
die() { fail "$*"; exit 1; }
stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }
source "$ROOT/hack/e2e/lib.sh"

# ---- Keycloak admin REST API, over a port-forward to the pod. Secrets live in files of mode 600 and are never printed.
umask 077
pf_stop() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null; PF_PID=; }
pf_start() {
  pf_stop
  kc -n "$NS" port-forward pod/keycloak-0 "$PORT":8080 > "$WK/pf.log" 2>&1 & PF_PID=$!
  # -f: an error answer of a server that is still starting is not "up"
  waitfor 24 curl -fs -o /dev/null "$U/realms/master"
}
admin_cred() { kc -n "$NS" get secret keycloak-bootstrap-admin -o json | jq -j '"client_id=admin-cli&grant_type=password&username=\(.data.username|@base64d)&password=\(.data.password|@base64d)"' > "$WK/admin-cred"; }
admin_login() { curl -s -d @"$WK/admin-cred" "$U/realms/master/protocol/openid-connect/token" | jq -r '"Authorization: Bearer \(.access_token)"' > "$WK/hdr"; }
# api METHOD PATH [curl args]: prints the HTTP status, the body is in $WK/body
api() { local m=$1 p=$2; shift 2; admin_login; curl -s -o "$WK/body" -w '%{http_code}' -X "$m" -H @"$WK/hdr" -H 'Content-Type: application/json' "$@" "$U$p"; }
server_version() { local c; c=$(api GET /admin/serverinfo); jq -r --arg c "$c" '.systemInfo.version // "no version, HTTP \($c)"' "$WK/body"; }
# the realm fields the upgrade must not change
realm_fields() { api GET /admin/realms/upg >/dev/null; jq -S '{ssoSessionMaxLifespan,ssoSessionIdleTimeout,accessTokenLifespan,rememberMe,passwordPolicy,bruteForceProtected,failureFactor,waitIncrementSeconds,maxFailureWaitSeconds,permanentLockout}' "$WK/body"; }
# user password grant for realm upg; refresh token (if any) to the file $1. Prints the HTTP status.
user_login() {
  curl -s -o "$WK/login.json" -w '%{http_code}' "$U/realms/upg/protocol/openid-connect/token" \
    --data-urlencode "grant_type=password" --data-urlencode "client_id=upg-app" --data-urlencode "client_secret@$WK/client-secret" \
    --data-urlencode "username=upg-user" --data-urlencode "password@$2" --data-urlencode "scope=openid"
  [ -n "${1:-}" ] && jq -j '.refresh_token // empty' "$WK/login.json" > "$1"
}
# otp_code: the code of the seeded app for the current 30 s step, one this run has not sent yet (Keycloak refuses a code twice)
otp_code() {
  python3 - "$WK/otp-seed" "$WK/otp-step" <<'PY'
import hashlib, hmac, os, struct, sys, time
seed, last = open(sys.argv[1], "rb").read(), sys.argv[2]
while True:
    step = int(time.time() // 30)
    if not os.path.exists(last) or open(last).read() != str(step): break
    time.sleep(1)
open(last, "w").write(str(step))
h = hmac.new(seed, struct.pack(">Q", step), hashlib.sha1).digest(); o = h[-1] & 15
print("%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 10 ** 6), end="")
PY
}
# otp_login [code]: password grant of the person with the code app. Prints the HTTP status.
otp_login() {
  local a=(); if [ "${1:-}" = code ]; then otp_code > "$WK/otp-code"; a=(--data-urlencode "totp@$WK/otp-code"); fi
  curl -s -o "$WK/otp-login.json" -w '%{http_code}' "$U/realms/upg/protocol/openid-connect/token" \
    --data-urlencode "grant_type=password" --data-urlencode "client_id=upg-app" --data-urlencode "client_secret@$WK/client-secret" \
    --data-urlencode "username=upg-otp" --data-urlencode "password@$WK/user-pw" --data-urlencode "scope=openid" "${a[@]}"
  rm -f "$WK/otp-code"
}
# otp_refused: the password alone, without the code. "refused" only for Keycloak's answer to wrong or missing credentials (400 invalid_grant for a
# missing code, 401 for a wrong password; an unfinished account is also a 400, with another text) and without a token; else the status and the text.
otp_refused() {
  local c; c=$(otp_login)
  jq -r --arg c "$c" 'if .error == "invalid_grant" and .error_description == "Invalid user credentials" and (has("access_token") | not) then "refused" else "\($c) \(.error // "") \(.error_description // "")" end' "$WK/otp-login.json"
}
otp_apps() { api GET "/admin/realms/upg/users/$OTPID/credentials" >/dev/null; jq -c '[.[]|select(.type=="otp")|.id]' "$WK/body"; }
migration() { sql "$1" "select id||' '||version from migration_model order by update_time desc limit 1"; }
vlt() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }   # $1 <= $2 as versions
cr_ready() { kc -n "$NS" get keycloak keycloak -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1'; }
# the Keycloak pod runs image reference $1 (tag or digest part) and the StatefulSet has finished rolling
rolled() {
  kc -n "$NS" get sts keycloak -o json | jq -e --arg i "$1" '.spec.template.spec.containers[0].image|contains($i)' \
    && kc -n "$NS" get sts keycloak -o json | jq -e '.status.currentRevision==.status.updateRevision and .status.readyReplicas==1 and .status.updatedReplicas==1' \
    && kc -n "$NS" get pod keycloak-0 -o json | jq -e --arg i "$1" '.spec.containers[0].image|contains($i)' && cr_ready
}
newsecret() { openssl rand -hex "$1"; }

step "kind cluster"
stack_kind
step "cert-manager $CERT_MANAGER_VERSION"; stack_certmanager
step "CloudNativePG chart $CNPG_CHART_VERSION"; stack_cnpg
step "barman-cloud plugin Helm chart $PLUGIN_CHART_VERSION"; stack_plugin
step "S3-compatible store (RustFS) and test credentials"; stack_rustfs

# ---------------------------------------------------------------------------------------------------------------------------
step "the working tree charts and the images"
stamp_chart "$ROOT/helm/keycloak-operator" "$WK/operator"
stamp_chart "$ROOT/helm/keycloak" "$WK/keycloak"
PREV_IMAGE=${PREV_IMAGE:-$(hm show values "$REG/keycloak" --version "$PREV_CHART_VERSION" | awk '/^  image: /{print $2}')}
TARGET_IMAGE=${TARGET_IMAGE:-$(hm show values "$WK/keycloak" | awk '/^  image: /{print $2}')}
# the Keycloak version a Krateo image carries is the tag up to the first dash: ...krateo-keycloak:26.8.3-0.1.0@sha256:...
imgver() { local t=${1%@*}; t=${t##*:}; echo "${t%%-*}"; }
PREV_VER=$(imgver "$PREV_IMAGE"); TARGET_VER=$(imgver "$TARGET_IMAGE")
PREV_OP=$(hm show chart "$REG/keycloak-operator" --version "$PREV_CHART_VERSION" | awk '/^appVersion:/{print $2}' | tr -d '"')
TARGET_OP=$(awk '/^appVersion:/{print $2}' "$WK/operator/Chart.yaml" | tr -d '"')
echo "EVIDENCE released: charts $PREV_CHART_VERSION, operator $PREV_OP, server image $PREV_IMAGE (Keycloak $PREV_VER)"
echo "EVIDENCE target:   working tree charts, operator $TARGET_OP, server image $TARGET_IMAGE (Keycloak $TARGET_VER)"
case "$PREV_IMAGE$TARGET_IMAGE" in *@sha256:*@sha256:*) pass "both images are tag@digest";; *) fail "an image is not pinned by digest"; exit 1;; esac
[ "$PREV_OP" != "$TARGET_OP" ] && pass "the operator version changes ($PREV_OP -> $TARGET_OP)" || { [ "${REQUIRE_OPERATOR_CHANGE:-0}" = 1 ] && fail "operator version does not change ($PREV_OP) and this leg requires it to" || echo "EVIDENCE the operator version does not change ($PREV_OP): this upgrade moves the server image and the charts, not the operator"; }
[ "$PREV_IMAGE" != "$TARGET_IMAGE" ] && echo "EVIDENCE the server image changes too" || echo "NOTE the server image is unchanged: this run tests the operator upgrade alone"

# Values are the SAME for the install and the upgrade (explicit, not --reuse-values); only the keys in both charts' schemas.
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
        retentionPolicy: 30d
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

step "RELEASED stack: keycloak-operator $PREV_CHART_VERSION and keycloak $PREV_CHART_VERSION from the registry"
hm install keycloak-operator "$REG/keycloak-operator" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op1.log" 2>&1 \
  && pass "released keycloak-operator chart $PREV_CHART_VERSION installed" || { tail -20 "$WK/op1.log"; die "released operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator $PREV_OP Ready" || die "operator not Ready"
hm install keycloak "$REG/keycloak" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/values.yaml" > "$WK/kc1.log" 2>&1 \
  && pass "released keycloak chart $PREV_CHART_VERSION installed (objectStore enabled)" || { tail -20 "$WK/kc1.log"; die "released keycloak chart"; }
waitfor 120 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "CNPG cluster Ready" || { kc -n "$NS" get cluster,pods; die "CNPG cluster not Ready"; }
waitfor 240 cr_ready && pass "Keycloak CR Ready on the released stack" || { kc -n "$NS" get keycloak,pods; die "Keycloak CR not Ready"; }
admin_cred
pf_start || { cat "$WK/pf.log"; die "port-forward"; }
V0=$(server_version); echo "EVIDENCE server version before: $V0"
[ "$V0" = "$PREV_VER" ] && pass "the released server reports Keycloak $PREV_VER" || fail "released server reports '$V0', want $PREV_VER"

# ---------------------------------------------------------------------------------------------------------------------------
step "seed (TEST-ONLY out-of-band setup through the admin API): realm upg, client, group, user, a live session"
USERPW=$(newsecret 10)Aa1!; printf %s "$USERPW" > "$WK/user-pw"; unset USERPW
jq -n '{realm:"upg",enabled:true,ssoSessionMaxLifespan:3600,ssoSessionIdleTimeout:1800,accessTokenLifespan:300,rememberMe:false,
  passwordPolicy:"length(12) and notUsername and notEmail and passwordHistory(5)",
  bruteForceProtected:true,failureFactor:5,waitIncrementSeconds:900,maxFailureWaitSeconds:43200,permanentLockout:false}' > "$WK/realm.json"
c=$(api POST /admin/realms --data-binary @"$WK/realm.json"); [ "$c" = 201 ] && pass "realm upg created" || die "create realm -> $c"
jq -n '{clientId:"upg-app",enabled:true,publicClient:false,directAccessGrantsEnabled:true,standardFlowEnabled:false,serviceAccountsEnabled:false}' > "$WK/client.json"
c=$(api POST /admin/realms/upg/clients --data-binary @"$WK/client.json"); [ "$c" = 201 ] && pass "confidential client upg-app created" || die "create client -> $c"
api GET "/admin/realms/upg/clients?clientId=upg-app" >/dev/null; CID=$(jq -r '.[0].id' "$WK/body")
api GET /admin/realms/upg/clients/$CID/client-secret >/dev/null; jq -j '.value' "$WK/body" > "$WK/client-secret"
c=$(api POST /admin/realms/upg/groups -d '{"name":"team-a"}'); [ "$c" = 201 ] && pass "group /team-a created" || die "create group -> $c"
api GET "/admin/realms/upg/groups?search=team-a" >/dev/null; GID=$(jq -r '.[0].id' "$WK/body")
jq -n --rawfile pw "$WK/user-pw" '{username:"upg-user",enabled:true,email:"upg-user@example.invalid",emailVerified:true,firstName:"Upg",lastName:"User",credentials:[{type:"password",value:$pw,temporary:false}]}' > "$WK/user.json"
c=$(api POST /admin/realms/upg/users --data-binary @"$WK/user.json"); rm -f "$WK/user.json"
[ "$c" = 201 ] && pass "user upg-user created with a policy-compliant password" || { jq -c . "$WK/body" | cut -c1-300; die "create user -> $c"; }
api GET "/admin/realms/upg/users?username=upg-user&exact=true" >/dev/null; UID_=$(jq -r '.[0].id' "$WK/body")
c=$(api PUT /admin/realms/upg/users/$UID_/groups/$GID); [ "$c" = 204 ] && pass "user added to /team-a" || die "group membership -> $c"
c=$(user_login "$WK/refresh-token" "$WK/user-pw"); [ "$c" = 200 ] && [ -s "$WK/refresh-token" ] && pass "user signed in (password grant): a LIVE session, refresh token kept" || die "user sign-in -> $c"

# a second person with the same password and a code app
printf %s "$(newsecret 10)" > "$WK/otp-seed"
jq -n --rawfile pw "$WK/user-pw" --rawfile seed "$WK/otp-seed" '{username:"upg-otp",enabled:true,email:"upg-otp@example.invalid",emailVerified:true,firstName:"Upg",lastName:"Otp",
  credentials:[{type:"password",value:$pw,temporary:false},{type:"otp",userLabel:"app",secretData:({value:$seed}|tojson),credentialData:({subType:"totp",digits:6,period:30,algorithm:"HmacSHA1",counter:0}|tojson)}]}' > "$WK/user.json"
c=$(api POST /admin/realms/upg/users --data-binary @"$WK/user.json"); rm -f "$WK/user.json"; [ "$c" = 201 ] && pass "user upg-otp created with a password and a code app" || die "create upg-otp -> $c"
api GET "/admin/realms/upg/users?username=upg-otp&exact=true" >/dev/null; OTPID=$(jq -r '.[0].id' "$WK/body")
OTP_PRE=$(otp_apps); [ "$(jq length <<<"$OTP_PRE")" = 1 ] && pass "control: Keycloak holds exactly one code app of upg-otp" || die "code apps of upg-otp: $OTP_PRE"
c=$(otp_refused); [ "$c" = refused ] && pass "control: without the code upg-otp is refused (invalid credentials)" || fail "upg-otp without the code -> $c, want refused"
c=$(otp_login code); [ "$c" = 200 ] && pass "upg-otp signs in with the password and the code" || die "upg-otp with the code -> $c"

# ---------------------------------------------------------------------------------------------------------------------------
step "base backup before the upgrade"
if waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s; then pass "ContinuousArchiving True"; else die "ContinuousArchiving not True"; fi
backup_named() { kc -n "$NS" get backup "$1" -o jsonpath='{.status.phase}' | grep -qx completed; }
take_backup() {
  kc -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $1
spec:
  method: plugin
  cluster:
    name: $2
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
YAML
}
# The documented pre-upgrade step, THROUGH VALUES (released chart, onDemandBackups): one more entry, the same values otherwise.
cat > "$WK/ondemand.yaml" <<YAML
db:
  cloudnativepg:
    backup:
      objectStore:
        onDemandBackups:
          - pre-26-8-3
YAML
hm upgrade keycloak "$REG/keycloak" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/values.yaml" -f "$WK/ondemand.yaml" > "$WK/kc-od.log" 2>&1 \
  && pass "helm upgrade of the released chart with onDemandBackups: [pre-26-8-3]" || { tail -20 "$WK/kc-od.log"; die "onDemandBackups upgrade"; }
waitfor 120 backup_named $DB-pre-26-8-3 && pass "base backup $DB-pre-26-8-3 (from values) completed, method plugin" || { kc -n "$NS" get backup -o wide; die "pre-upgrade on-demand backup not completed"; }

step "RECORD the state before the upgrade"
realm_fields > "$WK/realm-pre.json"; echo "EVIDENCE realm fields before: $(jq -c . "$WK/realm-pre.json")"
api GET /admin/realms/upg/users/$UID_/groups >/dev/null; GRP_PRE=$(jq -c '[.[].path]' "$WK/body"); echo "EVIDENCE user $UID_ groups before: $GRP_PRE"
api GET /admin/realms/upg/users/$UID_/sessions >/dev/null; SESS_PRE=$(jq 'length' "$WK/body"); echo "EVIDENCE user sessions before: $SESS_PRE"
PG_IMAGE=$(kc -n "$NS" get cluster.postgresql.cnpg.io $DB -o jsonpath='{.status.image}'); echo "EVIDENCE main Cluster status.image before: $PG_IMAGE"
MIG_PRE=$(migration $DB); echo "EVIDENCE migration_model before (id version): $MIG_PRE"
[ "$(jq -r .passwordPolicy "$WK/realm-pre.json")" = "length(12) and notUsername and notEmail and passwordHistory(5)" ] && [ "$(jq -r .failureFactor "$WK/realm-pre.json")" = 5 ] \
  && pass "control: the seeded realm fields read back as seeded" || fail "control: seeded realm fields read back differently"
[ "$GRP_PRE" = '["/team-a"]' ] && [ "$SESS_PRE" -ge 1 ] && pass "control: group membership and a live session are present" || fail "control: group/session missing before the upgrade"
# restore point: after the completed base backup and the seed, its WAL archived
sleep 3
T_PRE=$(sql $DB "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
W=$(sql $DB "select pg_walfile_name(pg_current_wal_lsn())"); sql $DB "select pg_switch_wal()" >/dev/null
archived() { local last; last=$(sql $DB "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$W" || "$last" == "$W" ]]; }
waitfor 60 archived && pass "WAL up to the restore point archived" || die "WAL not archived"
echo "EVIDENCE restore point T_PRE=$T_PRE"
echo "EVIDENCE operator before: $(kc -n "$NS" get deploy keycloak-operator -o jsonpath='{.spec.template.spec.containers[0].image}')"
pf_stop

# ---------------------------------------------------------------------------------------------------------------------------
step "UPGRADE 1/2: keycloak-operator from the working tree (CRDs, then the Deployment)"
UP0=$(now)
hm upgrade keycloak-operator "$WK/operator" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op2.log" 2>&1 && pass "helm upgrade keycloak-operator (working tree)" || { tail -20 "$WK/op2.log"; die "operator upgrade"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "operator rollout complete" || die "operator rollout"
OPIMG=$(kc -n "$NS" get deploy keycloak-operator -o jsonpath='{.spec.template.spec.containers[0].image}'); echo "EVIDENCE operator after: $OPIMG"
case "$OPIMG" in *":$TARGET_OP") pass "operator runs $TARGET_OP";; *) fail "operator image $OPIMG, want $TARGET_OP";; esac
for crd in keycloaks keycloakrealmimports keycloakoidcclients keycloaksamlclients; do
  kc get crd $crd.k8s.keycloak.org >/dev/null 2>&1 && pass "CRD $crd.k8s.keycloak.org served" || fail "CRD $crd.k8s.keycloak.org missing"
done
sleep 30
R=$(kc -n "$NS" get pod -l app.kubernetes.io/name=keycloak-operator -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')
[ "$R" = 0 ] && pass "the new operator has not restarted" || { fail "the new operator restarted $R times"; kc -n "$NS" logs deploy/keycloak-operator --tail=40 | cut -c1-300; }
kc -n "$NS" logs deploy/keycloak-operator --tail=300 | grep -iE 'forbidden|cannot (list|watch)|CRD.*not found' | head -3 | cut -c1-300 | sed 's/^/EVIDENCE operator log: /'
waitfor 120 cr_ready && pass "Keycloak CR still Ready under the new operator" || { fail "Keycloak CR not Ready under the new operator"; kc -n "$NS" get keycloak,pods; }

step "UPGRADE 2/2: keycloak chart from the working tree, keycloak.image=$TARGET_IMAGE"
hm upgrade keycloak "$WK/keycloak" -n "$NS" -f "$WK/values.yaml" -f "$WK/ondemand.yaml" --set keycloak.image="$TARGET_IMAGE" > "$WK/kc2.log" 2>&1 \
  && pass "helm upgrade keycloak (working tree, explicit values)" || { tail -20 "$WK/kc2.log"; die "keycloak chart upgrade"; }
TARGET_DIGEST=${TARGET_IMAGE##*@}
waitfor 240 rolled "$TARGET_DIGEST" && pass "the StatefulSet rolled to the target image and the Keycloak CR is Ready" || { kc -n "$NS" get keycloak,sts,pods; die "Keycloak did not roll to the target image Ready"; }
echo "EVIDENCE upgrade took $(( $(date -u +%s) - $(date -u -d "$UP0" +%s) ))s from the operator upgrade to Ready"
pf_start || { cat "$WK/pf.log"; die "port-forward after the upgrade"; }

# ---------------------------------------------------------------------------------------------------------------------------
step "AFTER the upgrade"
V1=$(server_version); echo "EVIDENCE server version after: $V1"
[ "$V1" = "$TARGET_VER" ] && check 0 "server version is $TARGET_VER" || check 1 "server version is '$V1', want $TARGET_VER"
MIG_POST=$(migration $DB); echo "EVIDENCE migration_model after (id version): $MIG_POST (before: $MIG_PRE)"
if vlt "${MIG_PRE##* }" "${MIG_POST##* }"; then
  [ "$MIG_PRE" = "$MIG_POST" ] && echo "EVIDENCE migration_model unchanged: no new migration step between $PREV_VER and $TARGET_VER" || echo "EVIDENCE migration_model advanced"
  check 0 "migration_model did not go backwards"
else check 1 "migration_model went backwards: $MIG_PRE -> $MIG_POST"; fi
realm_fields > "$WK/realm-post.json"; echo "EVIDENCE realm fields after: $(jq -c . "$WK/realm-post.json")"
cmp -s "$WK/realm-pre.json" "$WK/realm-post.json" && check 0 "realm fields IDENTICAL (sessions settings, password policy, brute force)" || { check 1 "realm fields differ"; diff "$WK/realm-pre.json" "$WK/realm-post.json"; }
api GET "/admin/realms/upg/users?username=upg-user&exact=true" >/dev/null; UID2=$(jq -r '.[0].id' "$WK/body")
[ "$UID2" = "$UID_" ] && check 0 "user intact, same id" || check 1 "user id is '$UID2', want $UID_"
api GET /admin/realms/upg/users/$UID_/groups >/dev/null; GRP_POST=$(jq -c '[.[].path]' "$WK/body")
[ "$GRP_POST" = "$GRP_PRE" ] && check 0 "group membership intact $GRP_POST" || check 1 "groups are $GRP_POST, want $GRP_PRE"
api GET "/admin/realms/upg/clients?clientId=upg-app" >/dev/null; [ "$(jq -r '.[0].id' "$WK/body")" = "$CID" ] && check 0 "confidential client intact" || check 1 "client changed or gone"
c=$(user_login "$WK/refresh-token-2" "$WK/user-pw"); [ "$c" = 200 ] && check 0 "the user signs in on the upgraded server (password grant)" || check 1 "user sign-in -> $c"
# the live session of before the upgrade: report, do not assert (depends on persistent sessions)
c=$(curl -s -o "$WK/refresh.json" -w '%{http_code}' "$U/realms/upg/protocol/openid-connect/token" \
  --data-urlencode "grant_type=refresh_token" --data-urlencode "client_id=upg-app" --data-urlencode "client_secret@$WK/client-secret" --data-urlencode "refresh_token@$WK/refresh-token")
echo "EVIDENCE the OLD refresh token (a live session from before the upgrade) -> HTTP $c $(jq -r '.error // "token issued"' "$WK/refresh.json")"
api GET /admin/realms/upg/users/$UID_/sessions >/dev/null; echo "EVIDENCE user sessions after: $(jq 'length' "$WK/body") (before: $SESS_PRE)"
# password policy: a weak password is refused, then a compliant one accepted (positive control)
printf '{"type":"password","value":"weak","temporary":false}' > "$WK/weak.json"
c=$(api PUT /admin/realms/upg/users/$UID_/reset-password --data-binary @"$WK/weak.json"); rm -f "$WK/weak.json"
[ "$c" = 400 ] && check 0 "password policy still enforced: a weak password is refused ($(jq -r '.error_description // .errorMessage // .error' "$WK/body" | cut -c1-80))" || check 1 "weak password answered $c, want 400"
jq -n --arg v "$(newsecret 12)Bb2#" '{type:"password",value:$v,temporary:false}' > "$WK/ok.json"
c=$(api PUT /admin/realms/upg/users/$UID_/reset-password --data-binary @"$WK/ok.json"); rm -f "$WK/ok.json"
[ "$c" = 204 ] && check 0 "control: a policy-compliant password is accepted" || check 1 "compliant password answered $c"
[ "$(otp_apps)" = "$OTP_PRE" ] && check 0 "the code app of upg-otp is the same one" || check 1 "the code apps of upg-otp changed"
c=$(otp_refused); c2=$(otp_login code); [ "$c/$c2" = refused/200 ] && check 0 "upg-otp: refused without the code, signed in with it" || check 1 "upg-otp without/with the code -> $c/$c2, want refused/200"
# the main database loses the app now, so that after the restore it can only come from the backup
c=$(api DELETE "/admin/realms/upg/users/$OTPID/credentials/$(jq -r '.[0]' <<<"$OTP_PRE")"); c2=$(otp_login)
[ "$c/$c2/$(otp_apps)" = "204/200/[]" ] && check 0 "control: the app is removed after the restore point: the password alone is enough now" || check 1 "removing the app -> $c, sign-in without a code -> $c2"
jq -e '.bruteForceProtected==true and .failureFactor==5 and .waitIncrementSeconds==900 and .maxFailureWaitSeconds==43200 and .permanentLockout==false' "$WK/realm-post.json" >/dev/null \
  && check 0 "brute force protection still on (read back: failureFactor 5, wait 900, max 43200, no permanent lockout)" || check 1 "brute force settings changed"
api GET /admin/realms/upg/attack-detection/brute-force/users/$UID_ >/dev/null; echo "EVIDENCE brute-force status of the user: $(jq -c . "$WK/body" | cut -c1-120)"
waitfor 60 kc -n "$NS" wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && check 0 "ContinuousArchiving True after the upgrade" || check 1 "ContinuousArchiving not True after the upgrade"
take_backup post-upgrade $DB
waitfor 120 backup_named post-upgrade && check 0 "a NEW base backup completed after the upgrade" || { kc -n "$NS" get backup -o wide; check 1 "no completed base backup after the upgrade"; }
pf_stop

# ---------------------------------------------------------------------------------------------------------------------------
if [ "$PREV_VER" = "$TARGET_VER" ] && [ "$MIG_PRE" = "$MIG_POST" ]; then
  step "THE SHORT WAY BACK (same Keycloak version, no migration): the released $PREV_CHART_VERSION on the SAME database, no restore, and forward again"
  pf_start || { cat "$WK/pf.log"; die "port-forward before the short way back"; }
  c=$(otp_login); jq -r .refresh_token "$WK/otp-login.json" | tr -d '\n' > "$WK/refresh-token-3"; [ "$c" = 200 ] && pass "a live session before going back" || fail "sign-in before going back -> $c"
  pf_stop
  still_signed_in() { curl -s -o "$WK/refresh.json" -w '%{http_code}' "$U/realms/upg/protocol/openid-connect/token" --data-urlencode "grant_type=refresh_token" --data-urlencode "client_id=upg-app" \
    --data-urlencode "client_secret@$WK/client-secret" --data-urlencode "refresh_token@$WK/refresh-token-3"; jq -j '.refresh_token // empty' "$WK/refresh.json" > "$WK/refresh-token-4"; [ -s "$WK/refresh-token-4" ] && mv "$WK/refresh-token-4" "$WK/refresh-token-3"; }
  same_db() { # same_db TEXT: what holds after each of the two rolls
    local c m
    [ "$(kc -n "$NS" get keycloak keycloak -o jsonpath='{.spec.db.host}')" = "$DB_HOST" ] && check 0 "$1: Keycloak still uses the main database" || check 1 "$1: Keycloak's database host changed"
    m=$(migration $DB); [ "$m" = "$MIG_POST" ] && check 0 "$1: migration_model unchanged ($m)" || check 1 "$1: migration_model is $m, want $MIG_POST"
    pf_start || { cat "$WK/pf.log"; die "$1: port-forward"; }
    realm_fields > "$WK/realm-back.json"; cmp -s "$WK/realm-post.json" "$WK/realm-back.json" && check 0 "$1: realm fields IDENTICAL" || check 1 "$1: realm fields differ"
    c=$(still_signed_in); [ "$c" = 200 ] && check 0 "$1: the person from before is still signed in" || check 1 "$1: the live session -> $c"
    c=$(otp_login); [ "$c" = 200 ] && check 0 "$1: a new sign-in works" || check 1 "$1: a new sign-in -> $c"
    pf_stop
  }
  DB_HOST=$(kc -n "$NS" get keycloak keycloak -o jsonpath='{.spec.db.host}')
  hm upgrade keycloak-operator "$REG/keycloak-operator" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op-sb.log" 2>&1 && pass "operator chart back to $PREV_CHART_VERSION" || { tail -20 "$WK/op-sb.log"; die "operator, short way back"; }
  kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "operator rollout, short way back"
  hm upgrade keycloak "$REG/keycloak" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/values.yaml" -f "$WK/ondemand.yaml" > "$WK/kc-sb.log" 2>&1 && pass "keycloak chart back to $PREV_CHART_VERSION with the same values" || { tail -20 "$WK/kc-sb.log"; die "keycloak, short way back"; }
  waitfor 240 rolled "${PREV_IMAGE##*@}" && check 0 "back: the old image runs on the database the new one has used, Ready" || { kc -n "$NS" get keycloak,sts,pods; die "short way back: not Ready"; }
  same_db back
  hm upgrade keycloak-operator "$WK/operator" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op-sf.log" 2>&1 && kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "operator, forward again"
  hm upgrade keycloak "$WK/keycloak" -n "$NS" -f "$WK/values.yaml" -f "$WK/ondemand.yaml" --set keycloak.image="$TARGET_IMAGE" > "$WK/kc-sf.log" 2>&1 || { tail -20 "$WK/kc-sf.log"; die "keycloak, forward again"; }
  waitfor 240 rolled "$TARGET_DIGEST" && check 0 "forward again: the new image is Ready" || { kc -n "$NS" get keycloak,sts,pods; die "forward again: not Ready"; }
  same_db "forward again"
else
  echo "EVIDENCE short way back not tried: Keycloak $PREV_VER -> $TARGET_VER, migration_model $MIG_PRE -> $MIG_POST; only the restore below leads back"
fi

# ---------------------------------------------------------------------------------------------------------------------------
step "ROLLBACK (mandatory): both charts back to the RELEASED $PREV_CHART_VERSION from the registry, with recovery.* (target T_PRE) and serve: recovery"
# Exactly the path an operator takes: the same explicit values plus the recovery block, no keycloak.image (the released chart's own
# image is the old server), the recovery Cluster is a SECOND Cluster next to the upgraded main one, which is kept.
cat > "$WK/rollback-values.yaml" <<YAML
db:
  cloudnativepg:
    recovery:
      enabled: true
      clusterName: keycloak-db-restored
      target:
        time: "$T_PRE"
      imageName: "$PG_IMAGE"
    serve: recovery
YAML
echo "ROLLBACK-RECIPE begin"
echo "ROLLBACK-RECIPE # 0. before upgrading: a fresh base backup through values, then wait for it to complete (kubectl get backup $DB-pre-26-8-3):"
echo "ROLLBACK-RECIPE #    db.cloudnativepg.backup.objectStore.onDemandBackups: [..., pre-26-8-3]   (keep the entry in your values afterwards)"
echo "ROLLBACK-RECIPE # 1. operator first, the same values as the upgrade:"
echo "ROLLBACK-RECIPE helm upgrade keycloak-operator $REG/keycloak-operator --version $PREV_CHART_VERSION -n $NS -f op-values.yaml   # op-values.yaml: watchNamespaces: $NS, startupProbe.failureThreshold: 60"
echo "ROLLBACK-RECIPE # 2. the keycloak chart: the values you already use (values.yaml, with the onDemandBackups entry) plus rollback-values.yaml, no --reuse-values, no keycloak.image override:"
echo "ROLLBACK-RECIPE helm upgrade keycloak $REG/keycloak --version $PREV_CHART_VERSION -n $NS -f values.yaml -f rollback-values.yaml"
echo "ROLLBACK-RECIPE # rollback-values.yaml (the whole difference):"
sed 's/^/ROLLBACK-RECIPE   /' "$WK/rollback-values.yaml"
echo "ROLLBACK-RECIPE # T_PRE is a time AFTER a completed base backup and BEFORE the upgrade; the source defaults to the chart's own ObjectStore and serverName ($DB)."
echo "ROLLBACK-RECIPE # imageName is REQUIRED: the main Cluster's status.image read BEFORE the upgrade (kubectl get cluster $DB -o jsonpath='{.status.image}'), so the restore cannot cross a PostgreSQL major version."
echo "ROLLBACK-RECIPE end"
hm upgrade keycloak-operator "$REG/keycloak-operator" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/op-values.yaml" > "$WK/op3.log" 2>&1 \
  && pass "helm upgrade keycloak-operator back to the released $PREV_CHART_VERSION" || { tail -20 "$WK/op3.log"; die "operator downgrade"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "downgraded operator rollout complete" || die "operator downgrade rollout"
OPIMG=$(kc -n "$NS" get deploy keycloak-operator -o jsonpath='{.spec.template.spec.containers[0].image}'); echo "EVIDENCE operator after the downgrade: $OPIMG"
case "$OPIMG" in *":$PREV_OP") pass "operator runs $PREV_OP again";; *) fail "operator image $OPIMG, want $PREV_OP";; esac
# CRDs are cluster-scoped and the released chart ships two; report exactly what is left (a finding for the recipe, not an assertion)
for crd in keycloaks keycloakrealmimports keycloakoidcclients keycloaksamlclients; do
  if kc get crd $crd.k8s.keycloak.org >/dev/null 2>&1; then
    echo "EVIDENCE CRD $crd.k8s.keycloak.org after the downgrade: present, served versions $(kc get crd $crd.k8s.keycloak.org -o jsonpath='{.spec.versions[*].name}'), schemaFields new-in-$TARGET_OP: schedulingGroup=$(kc get crd $crd.k8s.keycloak.org -o json | jq '[..|objects|select(has("schedulingGroup"))]|length>0')"
  else echo "EVIDENCE CRD $crd.k8s.keycloak.org after the downgrade: ABSENT"; fi
done
sleep 20
R=$(kc -n "$NS" get pod -l app.kubernetes.io/name=keycloak-operator -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')
[ "$R" = 0 ] && check 0 "the previous release's operator runs next to the CRDs the downgrade left (no restart)" || check 1 "the old operator restarted $R times against the CRDs left by the downgrade"
T_RB=$(date +%s)
# While the restore runs: a sign-in every few seconds through the Service (each try with its own port-forward, so a replaced pod does not end it), and the
# definition of the recovered database's pod, once per pod: CloudNativePG replaces it after Keycloak has connected.
signin_watch() {
  local c p uid seen=""
  while [ ! -f "$WK/watch-stop" ]; do
    kc -n "$NS" port-forward svc/keycloak-service $((PORT + 1)):8080 > /dev/null 2>&1 & p=$!
    sleep 1.5; c=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -d @"$WK/admin-cred" "http://127.0.0.1:$((PORT + 1))/realms/master/protocol/openid-connect/token" || true)
    kill $p 2>/dev/null || true; wait $p 2>/dev/null || true
    echo "$(date +%s) $c $(kc -n "$NS" get pod keycloak-0 -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type == "Ready").status][0] // "none"') $(kc -n "$NS" get pod keycloak-0 -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8)" >> "$WK/signins.log"
    uid=$(kc -n "$NS" get pod keycloak-db-restored-1 -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    if [ -n "$uid" ] && [ "$uid" != "$seen" ]; then seen=$uid; kc -n "$NS" get pod keycloak-db-restored-1 -o json | jq -S '{annotations: .metadata.annotations, labels: .metadata.labels, spec: .spec}' > "$WK/dbpod-$(date +%s).json"; fi
    sleep 1
  done; }
rm -f "$WK/watch-stop" "$WK/signins.log" "$WK"/dbpod-*.json; signin_watch & WATCH_PID=$!
hm upgrade keycloak "$REG/keycloak" --version "$PREV_CHART_VERSION" -n "$NS" -f "$WK/values.yaml" -f "$WK/ondemand.yaml" -f "$WK/rollback-values.yaml" > "$WK/kc3.log" 2>&1 \
  && pass "helm upgrade keycloak back to the released $PREV_CHART_VERSION with recovery.* and serve: recovery" || { tail -20 "$WK/kc3.log"; die "keycloak chart rollback upgrade"; }
waitfor 240 kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && check 0 "the recovery Cluster is Ready" || { kc -n "$NS" get cluster,pods; die "recovery Cluster not Ready"; }
MIG_REST=$(migration keycloak-db-restored); echo "EVIDENCE migration_model of the recovery DB: $MIG_REST (pre-upgrade: $MIG_PRE, upgraded main: $MIG_POST)"
[ "$MIG_REST" = "$MIG_PRE" ] && check 0 "the recovery DB's migration_model is the pre-upgrade one ($MIG_PRE)" || check 1 "recovery migration_model is '$MIG_REST', want '$MIG_PRE'"
kc_db() { kc -n "$NS" get keycloak keycloak -o json | jq -r '[.spec.db.host,.spec.db.usernameSecret.name,.spec.db.passwordSecret.name]|join(" ")'; }
[ "$(kc_db)" = "keycloak-db-restored-rw keycloak-db-restored-app keycloak-db-restored-app" ] && check 0 "the Keycloak CR serves FROM the recovery Cluster (db host and Secret)" || check 1 "Keycloak CR db is [$(kc_db)]"
if waitfor 240 rolled "${PREV_IMAGE##*@}"; then
  check 0 "Keycloak $PREV_VER (the released image) is Ready on the recovery Cluster"
  pf_start || die "port-forward (rolled back)"
  # The recovered database restarts once by itself after Keycloak has connected (CloudNativePG, "Upgrading instance"): Keycloak is Ready, but a connection it
  # still holds is dead, so a first request can be refused. Counted, not hidden: more than a few would be a fault.
  REFUSED=0; until [ "$(curl -s -o /dev/null -w '%{http_code}' -d @"$WK/admin-cred" "$U/realms/master/protocol/openid-connect/token")" = 200 ]; do REFUSED=$((REFUSED + 1)); [ "$REFUSED" -ge 10 ] && break; sleep 2; done
  echo "EVIDENCE after the rollback: $(($(date +%s) - T_RB)) s from helm upgrade to the first answered sign-in, $REFUSED sign-in(s) refused before it although Keycloak was Ready"
  echo "EVIDENCE why the recovered database restarted: $(kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=-1 2>/dev/null | grep keycloak-db-restored | jq -rR 'fromjson? | select(.reason) | "\(.msg): \(.reason)"' | sort | uniq -c | tr '\n' ';' | cut -c1-600)"
  touch "$WK/watch-stop"; wait "$WATCH_PID" 2>/dev/null || true
  echo "EVIDENCE sign-ins during the restore (seconds after helm upgrade, answer, Keycloak pod Ready, pod), one line per change:"
  awk -v t="$T_RB" '{k = $2 " " $3 " " $4} k != l {printf "EVIDENCE   +%ds %s\n", $1 - t, k; l = k}' "$WK/signins.log"
  set -- "$WK"/dbpod-*.json
  echo "EVIDENCE the recovered database's pod was created $# time(s); what changed in its definition:"
  while [ $# -ge 2 ]; do diff "$1" "$2" | grep '^[<>]' | cut -c1-900 | sed 's/^/EVIDENCE   /' | sed -n 1,30p || true; shift; done
  [ "$REFUSED" -le 3 ] && check 0 "Keycloak answers sign-ins on the recovered database" || check 1 "$REFUSED sign-ins refused on the recovered database"
  V2=$(server_version); echo "EVIDENCE server version after the rollback: $V2"
  [ "$V2" = "$PREV_VER" ] && check 0 "the server reports $PREV_VER" || check 1 "server reports $V2, want $PREV_VER"
  realm_fields > "$WK/realm-rb.json"; echo "EVIDENCE realm fields after the rollback: $(jq -c . "$WK/realm-rb.json")"
  cmp -s "$WK/realm-pre.json" "$WK/realm-rb.json" && check 0 "realm upg fields equal the PRE-upgrade record" || { check 1 "realm upg fields differ from the pre-upgrade record"; diff "$WK/realm-pre.json" "$WK/realm-rb.json"; }
  c=$(user_login "" "$WK/user-pw"); [ "$c" = 200 ] && check 0 "the user signs in with the PRE-upgrade password" || check 1 "sign-in after the rollback -> $c"
  [ "$(otp_apps)" = "$OTP_PRE" ] && check 0 "restored: the code app of upg-otp is back, the same one" || check 1 "restored: the code apps of upg-otp are not the ones from before"
  c=$(otp_refused); c2=$(otp_login code); [ "$c/$c2" = refused/200 ] && check 0 "restored: upg-otp is refused without the code and signs in with the password and the code of the same app" || check 1 "restored: upg-otp without/with the code -> $c/$c2, want refused/200"
  pf_stop
else
  check 1 "Keycloak $PREV_VER did not come Ready on the recovery Cluster"; kc -n "$NS" get keycloak,sts,pods; kc -n "$NS" logs keycloak-0 --tail=60 | cut -c1-300
fi
kc -n "$NS" get cluster.postgresql.cnpg.io $DB >/dev/null 2>&1 && check 0 "the upgraded main Cluster still exists (kept)" || check 1 "the upgraded main Cluster is gone"
[ "$(migration $DB)" = "$MIG_POST" ] && check 0 "the upgraded main Cluster is untouched (migration_model $MIG_POST)" || check 1 "the main Cluster's migration_model changed"
[ "$(sql $DB "select count(*) from user_entity where username='upg-user'")" = 1 ] && check 0 "the main Cluster still has the user" || check 1 "the main Cluster lost the user"

echo; echo "SUMMARY FAILS=$FAILS"
exit $FAILS
