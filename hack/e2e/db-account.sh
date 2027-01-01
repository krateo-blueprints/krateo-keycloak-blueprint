#!/usr/bin/env bash
# End-to-end on kind: db.cloudnativepg.serviceAccount (operator | existing | create) with a real CloudNativePG operator, one Keycloak with its
# database and object-store backups. Usage: ARM=<arm> CNPG_CHART_VERSION=0.29.1|0.30.0 OUT=dir hack/e2e/db-account.sh
#
#   ARM               what it does
#   new               a NEW database with create; back to the published chart PREV, which does not know the key, with the values left as they are; forward
#   back              a NEW database with create on the operator CNPG_CHART_VERSION, then the operator goes back to CNPG_BACK and forward again.
#                     CONTROL: a database without the word does not start on CNPG_BACK
#   existing          an EXISTING database: existing restarts nothing, the pod is deleted and comes back; PREV, forward; operator; then create takes the
#                     operator's account over (plain Helm asks for --take-ownership), existing, operator, create: the same pod, data and account
#   words             a NEW database with create, then existing, create, operator, existing, operator, create: does a pod restart
#   waits             existing on a NEW database: what the operator says; create repairs it
#   promote-existing  a restore with recovery.serviceAccount: create, promoted with existing; then operator, then create
#   promote-operator  the same, promoted with operator; then create
#   forgotten         an EXISTING database whose word nobody set before the operator's update: stuck after the way back. The operator forward again
#                     does not get it out; its pod deleted once does, on 1.31 as it is, on 1.30 after create
#   image             no imageName: PREV on CNPG_BACK, then the operator CNPG_UP, this chart with a changed value of the Cluster, PREV again: the image
#                     must stay. Then the same image is written in (no restart) and taken out again: the operator puts in its own default
#   promote-noimage   a restore (recovery.imageName is required) on CNPG_UP, promoted without db.cloudnativepg.imageName: refused; with it PostgreSQL
#                     18 stays. CONTROL: with recovery.clusterName gone from the values the chart cannot see it, and the operator upgrades to 19
#
# EXPECTED (READ in the operator's source): the operator's RoleBinding <cluster> and the barman-cloud plugin's <cluster>-barman-cloud name the account
# <cluster> from the start. With every word it is the same account (same uid), so a changed word restarts no pod. CloudNativePG 1.31 closes the
# account (automountServiceAccountToken: false) while the word is operator, and leaves it alone with the two others.
# Every refusal is checked by its text AND by nothing having changed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ARM=${ARM:?set ARM, see the table above}
case "$ARM" in new|back|existing|words|waits|promote-existing|promote-operator|image|promote-noimage|forgotten) ;; *) echo "unknown ARM $ARM"; exit 2;; esac
NAME=${CLUSTER_NAME:-kc-db-account}
PREV=${PREV:-0.21.0}
CNPG_CHART_VERSION=${CNPG_CHART_VERSION:-0.29.1}
CNPG_BACK=${CNPG_BACK:-0.29.1}; BACK_APP=${BACK_APP:-1.30.1}
CNPG_UP=${CNPG_UP:-0.30.0}; UP_APP=${UP_APP:-1.31.0}
CNPG_CHART=oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg
PLUGIN_CHART_VERSION=${PLUGIN_CHART_VERSION:-0.9.0}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.4}
RUSTFS_IMAGE=${RUSTFS_IMAGE:-rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620}
IMG=${POSTGRES_IMAGE:-ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie}
PUBLISHED=oci://ghcr.io/krateo-blueprints/charts/keycloak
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
    kc -n cnpg-system logs deploy/cnpg-cloudnative-pg --tail=-1 > "$OUT/operator.log" 2>&1
    for p in $(kc -n "$NS" get pods -o name 2>/dev/null); do kc -n "$NS" logs "$p" --all-containers --tail=400 > "$OUT/$(basename "$p").log" 2>&1; done
    kind delete cluster --name "$NAME" --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# shellcheck source=hack/e2e/lib.sh
source "$ROOT/hack/e2e/lib.sh"

# ---- the same readers as cnpg-downgrade.sh
prim() { kc -n "$NS" get pod -l "cnpg.io/cluster=${1:-$DB},cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
sqlc() { local p; p=$(prim "$1"); [ -n "$p" ] || return 1; kc -n "$NS" exec "$p" -c postgres -- psql -U postgres -d "$2" -v ON_ERROR_STOP=1 -At -c "$3"; }
sql() { sqlc "$DB" keycloak "$1"; }
mark() { sql "insert into way_back_marker(id) values ('$1')" >/dev/null && echo "marker $1 written $(now)" || fail "marker $1 not written"; }
rows() { sqlc "$1" keycloak "select coalesce(string_agg(id, ',' order by id collate \"C\"),'') from way_back_marker" 2>/dev/null; }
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
report() { # <label> <from ms> <to ms>: both probes for one window; sets DB_GAP (longest, s) and KC_FAILED
  local d k
  d=$(python3 "$PROBE" gaps "$OUT/dbwatch.log" "$2" "$3"); k=$(python3 "$PROBE" gaps "$OUT/token.log" "$2" "$3")
  ev "WINDOW $1 ($(( ($3 - $2) / 1000 )) s) database without a ready primary: $d"
  ev "WINDOW $1 ($(( ($3 - $2) / 1000 )) s) Keycloak token request: $k"
  DB_GAP=$(sed 's/.*longest_s=\([0-9]*\).*/\1/' <<<"$d")
  KC_FAILED=$(sed 's/.* failed=\([0-9]*\).*/\1/' <<<"$k")
}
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
kc_write() { # <label>: Keycloak answers and writes a user that is then found in the database
  local tok code n u=$1-user
  tok=$(curl -s -m 20 "$KURL/realms/master/protocol/openid-connect/token" -d grant_type=password -d client_id=admin-cli --data-urlencode "username@$WK/un" --data-urlencode "password@$WK/pw" | jq -r '.access_token // empty')
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" | curl -s -m 20 -K - -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "{\"username\":\"$u\"}" "$KURL/admin/realms/master/users"); unset tok
  n=$(sql "select count(*) from user_entity where username='$u'")
  [ "$code" = 201 ] && [ "$n" = 1 ] && pass "$1: Keycloak serves and writes (user created, found in the database)" || fail "$1: Keycloak: create user -> $code, rows in the database: $n"
}

ALL=""
put() { mark "$1"; ALL=${ALL:+$ALL,}$1; }
chart_dir() { rm -rf "$2"; cp -r "$1" "$2"; sed -i "s/CHART_VERSION/0.0.0-ci/g" "$2/Chart.yaml"; }
# values: <word of the main database, "" = no key at all> [<word of the restored database>] [promoted]
word() {
  { printf 'db:\n  cloudnativepg:\n    instances: 1\n'
    [ -n "$1" ] && printf '    serviceAccount: %s\n' "$1"
    if [ "${3:-}" = promoted ]; then printf '    clusterName: keycloak-db-restored\n    serve: main\n'
    elif [ -n "${2:-}" ]; then printf '    serve: recovery\n    recovery:\n      enabled: true\n      clusterName: keycloak-db-restored\n      imageName: "%s"\n      archive:\n        enabled: true\n      serviceAccount: %s\n' "$IMG" "$2"; fi
  } > "$WK/acct.yaml"
}
up() { # <label> <chart> [helm arguments]: must succeed
  local l=$1 c=$2; shift 2
  hm upgrade keycloak "$c" -n "$NS" -f "$WK/base.yaml" -f "$WK/acct.yaml" "$@" > "$WK/up.log" 2>&1 && pass "$l: helm upgrade" || { tail -5 "$WK/up.log" | cut -c1-700; fail "$l: helm upgrade refused"; return 1; }
}
state() { kc -n "$NS" get "$CL",rolebindings,serviceaccounts -o json | jq -rS '.items[]|[.kind,.metadata.name,.metadata.uid,(.automountServiceAccountToken|tostring),(.subjects//[]|map(.name)|join("+")),(.spec.serviceAccountName//"-")]|join(" ")' | sort; hm -n "$NS" list -o json | jq -r '.[]|select(.name=="keycloak")|.revision'; }
refused() { # <label> <text> <chart> [helm arguments]: refused with this text, and nothing changed
  local l=$1 w=$2 c=$3 s0 s1; shift 3
  s0=$(state)
  if hm upgrade keycloak "$c" -n "$NS" -f "$WK/base.yaml" -f "$WK/acct.yaml" "$@" > "$WK/up.log" 2>&1; then fail "$l: NOT refused"; return 1; fi
  s1=$(state)
  grep -qF -- "$w" "$WK/up.log" && pass "$l: refused: $(grep -F -- "$w" "$WK/up.log" | head -1 | cut -c1-330)" || { tail -5 "$WK/up.log" | cut -c1-700; fail "$l: refused, but not with [$w]"; }
  [ -n "$s0" ] && [ "$s0" = "$s1" ] && pass "$l: nothing changed (accounts, RoleBindings, Cluster, release)" || { diff <(echo "$s0") <(echo "$s1"); fail "$l: something changed"; }
}
live() { kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.spec.serviceAccountName}'; }
live_is() { [ "$(live)" = "$2" ] && pass "$1: the live Cluster has serviceAccountName [$2]" || fail "$1: the live Cluster has [$(live)], expected [$2]"; }
pod_uid() { kc -n "$NS" get pod "$(prim)" -o jsonpath='{.metadata.uid}'; }
pod_acct() { kc -n "$NS" get pod "$DB-1" -o json 2>/dev/null | jq -r 'select(.metadata.deletionTimestamp==null)|.spec.serviceAccountName'; }
subjects() { kc -n "$NS" get rolebinding "$1" -o jsonpath='{.subjects[*].name}' 2>/dev/null; }
may() { kc auth can-i get "clusters.postgresql.cnpg.io/$DB" -n "$NS" --as="system:serviceaccount:$NS:$1" 2>/dev/null; } # yes or no
ready_on() { # <label> <account> <from ms>: the pod runs with this account, the database is healthy, Keycloak writes, nothing is lost
  local a; on() { a=$(pod_acct); [ "$a" = "$WANT" ]; }; WANT=$2
  waitfor 120 on && pass "$1: the pod runs with the account $2" || { snap; fail "$1: the pod runs with [$(pod_acct)], expected $2"; }
  settled "$DB" "$OP" 1 900 && pass "$1: the database is healthy" || { snap; fail "$1: the database is not healthy"; return 1; }
  [ -n "${3:-}" ] && report "$1" "$3" "$(ms)"
  waitfor 180 tok_ok || fail "$1: Keycloak gives no token"
  [ -n "$ALL" ] && markers "$1" "$ALL"
}
same_pod() { # <label> <uid before> <from ms>: 90 s later the same pod, no failed request
  sleep 90; report "$1" "$3" "$(ms)"
  [ "$(pod_uid)" = "$2" ] && pass "$1: the same database pod" || fail "$1: the database pod was replaced"
  [ "$DB_GAP" = 0 ] && [ "$KC_FAILED" = 0 ] && pass "$1: no second without a ready primary, no failed request" || fail "$1: database gap $DB_GAP s, failed requests $KC_FAILED"
}
works() { # <label without spaces>: archiving, a new base backup, Keycloak writes
  archiving "$1"; put "$1-1"; backup "backup-$1"; put "$1-2"; switch_wal "$1"; markers "$1" "$ALL"; kc_write "$1"
}
sa_json() { kc -n "$NS" get sa "$DB" -o json 2>/dev/null; }
token() { sa_json | jq -r '.automountServiceAccountToken|tostring'; } # true, false, or null (not set, which means true)
token_is() { # <label> open|closed
  local t; t=$(token)
  case "$2,$t" in open,true|open,null|closed,false) pass "$1: the account $DB is $2 ($t)";; *) fail "$1: the account $DB is [$t], expected $2";; esac
}
settle_token() { # the operator has seen the change: it closes the account of the word operator from 1.31 on
  [ "$OP" = "$BACK_APP" ] && { token_is "$1" open; return; }
  closed() { [ "$(token)" = false ]; }
  waitfor 24 closed; token_is "$1" closed
}
same_account() { local u; u=$(sa_json | jq -r .metadata.uid); [ -n "$u" ] && [ "$u" = "$SAU" ] && pass "$1: it is still the same account" || fail "$1: another account: [$u], was [$SAU]"; }
owner() { sa_json | jq -r '[.metadata.ownerReferences[]?|.kind+"/"+.name]|join(",")'; }
rights() { # <label>: both RoleBindings name the account <cluster> alone, were made before the first pod, and never changed
  local b f
  for b in "$DB" "$DB-barman-cloud"; do
    f=$(kc -n "$NS" get rolebinding "$b" -o json 2>/dev/null)
    [ "$(jq -r '[.subjects[]?|.kind+"/"+.name]|join(",")' <<<"$f")" = "ServiceAccount/$DB" ] && pass "$1: RoleBinding $b names the account $DB and no other (made $(jq -r .metadata.creationTimestamp <<<"$f"))" || fail "$1: RoleBinding $b names [$(jq -c '.subjects' <<<"$f")]"
  done
  ev "$1: first pod of the database made $(kc -n "$NS" get pod "$DB-1" -o jsonpath='{.metadata.creationTimestamp}'); the ServiceAccount $(sa_json | jq -r .metadata.creationTimestamp)"
  [ "$(may "$DB")" = yes ] && pass "$1: the API server: $DB may read its Cluster" || fail "$1: the API server: $DB may not read its Cluster"
}
plain_helm() { # <label>: without --take-ownership Helm itself stops, and nothing changes
  refused "$1" 'exists and cannot be imported into the current release: invalid ownership metadata' "$NOW"
}
acc() { sa_json | jq -c '{token:.automountServiceAccountToken,owner:[.metadata.ownerReferences[]?|.kind+"/"+.name],by:.metadata.labels["app.kubernetes.io/managed-by"],release:.metadata.annotations["meta.helm.sh/release-name"],keep:.metadata.annotations["helm.sh/resource-policy"]}'; }
turn() { # <label> <word> [helm arguments]: the word is changed on the running database
  local p t l=$1 w=$2; shift 2; p=$(pod_uid); t=$(ms); set -- "$l" "$w" "$@"
  word "$2" "" "${PROM:-}"; up "$1" "$NOW" "${@:3}" || return 1
  case "$2" in operator|"") live_is "$1" "";; *) live_is "$1" "$DB";; esac
  same_pod "$1" "$p" "$t"; same_account "$1"
  case "$2" in operator|"") settle_token "$1";; create) token_is "$1" open;; *) ev "$1: the account is [$(token)]";; esac
}
new_pod() { # <label>: the pod is deleted; a new one comes up with the account, everything works
  local p t; p=$(pod_uid); t=$(ms)
  kc -n "$NS" delete pod "$(prim)" --wait=true --timeout=600s >/dev/null || fail "$1: pod not deleted"
  ready_on "$1" "$DB" "$t"; [ "$(pod_uid)" != "$p" ] && pass "$1: it is a new pod" || fail "$1: the pod was not replaced"
}
to_operator() { # <chart version> <app version>: the way the operator's version is changed, values of the new chart
  hm upgrade cnpg "$CNPG_CHART" --version "$1" --reset-values -n cnpg-system --wait --timeout 8m > "$WK/cnpg-up.log" 2>&1 || { tail -5 "$WK/cnpg-up.log"; fail "operator chart $1"; }
  OP=$2; case "$(op_image)" in *":$2"|*":$2@"*) pass "the operator runs $2";; *) fail "the operator is $(op_image), expected $2";; esac
}
no_account() { # <label>: the operator says that the account does not exist
  nf() { kc -n "$NS" get events -o json | jq -e --arg d "$DB" '[.items[]|select(.reason=="ServiceAccountNotFound" and .involvedObject.name==$d)]|length>0' >/dev/null; }
  waitfor 36 nf && pass "$1: the operator says ServiceAccountNotFound, phase: $(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.status.phase}')" || fail "$1: no event ServiceAccountNotFound"
}
watch_db() { [ -n "${WATCH:-}" ] && kill "$WATCH" 2>/dev/null; : > "$OUT/dbwatch.log"; dbwatch & WATCH=$!; BG+=("$WATCH"); }

echo "ARM $ARM; CloudNativePG chart $CNPG_CHART_VERSION; previous chart $PREV"
step "kind, cert-manager, CloudNativePG, barman plugin, object store, Keycloak operator"
stack_kind; stack_certmanager; stack_cnpg; stack_plugin; stack_rustfs; OP=$CNPG_APP
chart_dir "$ROOT/helm/keycloak-operator" "$WK/operator"; chart_dir "$ROOT/helm/keycloak" "$WK/now"; NOW=$WK/now
hm install keycloak-operator "$WK/operator" -n "$NS" --set watchNamespaces="$NS" --set startupProbe.failureThreshold=60 > "$WK/op.log" 2>&1 || { tail -20 "$WK/op.log"; die "keycloak-operator chart"; }
kc -n "$NS" rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "Keycloak operator not Ready"
cat > "$WK/base.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    instances: 1
    imageName: "$IMG"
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
case "$ARM" in image|promote-noimage) sed -i "/^    imageName:/d" "$WK/base.yaml"; grep -q imageName "$WK/base.yaml" && die "base.yaml still has an image";; esac
install() { # <chart> [helm arguments]
  hm install keycloak "$@" -n "$NS" -f "$WK/base.yaml" -f "$WK/acct.yaml" > "$WK/kc.log" 2>&1 && pass "the keycloak chart is installed" || { tail -20 "$WK/kc.log"; die "keycloak chart"; }
}
serving() { # the database, Keycloak, and the two probes
  settled "$DB" "$OP" 1 900 && pass "start: the database is healthy on $OP" || { snap; die "start: the database is not healthy"; }
  waitfor 180 kc -n "$NS" wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "start: Keycloak Ready" || die "start: Keycloak not Ready"
  kc -n "$NS" get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"probe-nodeport",namespace:.metadata.namespace},spec:{type:"NodePort",selector:.spec.selector,ports:[{port:8080,targetPort:8080,nodePort:30080}]}}' | kc apply -f - >/dev/null || die "NodePort"
  KURL="http://$(kc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'):30080"; TURL=$KURL/realms/master/protocol/openid-connect/token
  ( umask 077; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d > "$WK/pw"; kc -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d > "$WK/un" )
  waitfor 24 tok_ok || die "Keycloak gives no token through the NodePort"
  : > "$OUT/token.log"; python3 "$PROBE" loop "$TURL" "$WK/un" "$WK/pw" "$OUT/token.log" & BG+=($!)
  watch_db; observe & BG+=($!)
  T=$(ms); sleep 30; report "quiet half minute" "$T" "$(ms)"; [ "$KC_FAILED" = 0 ] && [ "$DB_GAP" = 0 ] && pass "control: half a minute without a failure" || fail "control: failures while nothing changes"
  sql "create table way_back_marker(id text primary key, at timestamptz default now())" >/dev/null || fail "no marker table"
}
tok_ok() { [ "$(python3 "$PROBE" once "$TURL" "$WK/un" "$WK/pw")" = 200 ]; }

begin() { # <word>: a new database with this word, healthy, Keycloak on it
  word "$1"; install "$NOW"; serving; rights start; SAU=$(sa_json | jq -r .metadata.uid)
}

image() { kc -n "$NS" get "$CL" "$DB" -o json | jq -r '"spec \(.spec.imageName//"-"), status \(.status.image//"-")"'; }
major() { sql 'show server_version_num' | cut -c1-2; }
stays() { # <label> <uid before> <from ms>: image and PostgreSQL version are as they were
  sleep 60; ready_on "$1" "$DB" "$3"; [ "$(image)" = "$I0" ] && [ "$(major)" = 18 ] && pass "$1: the image stays: $(image)" || fail "$1: the image was [$I0], is [$(image)], PostgreSQL $(major)"
  [ "$(pod_uid)" = "$2" ] && ev "$1: the same database pod" || ev "$1: the database pod was replaced"
}
nineteen() { # <label>: the operator put in its own default and upgraded the database
  up19() { [ "$(major)" = 19 ]; }
  if waitfor 120 up19; then pass "$1: as READ, PostgreSQL is now 19: $(image)"; else snap; fail "$1: NOT 19 after 10 minutes: $(image), PostgreSQL $(major)"; fi
  settled "$DB" "$OP" 1 600 && pass "$1: healthy" || { snap; fail "$1: not healthy"; }
  waitfor 60 tok_ok; markers "$1" "$ALL"; kc_write "$2"
}
back_to_18() { # <label>: the old image is refused by the operator
  printf '    imageName: "%s"\n' "$IMG" >> "$WK/acct.yaml"
  if hm upgrade keycloak "$NOW" -n "$NS" -f "$WK/base.yaml" -f "$WK/acct.yaml" > "$WK/up.log" 2>&1; then fail "$1: the old image was accepted"
  elif grep -q "can't downgrade from major 19 to 18" "$WK/up.log"; then pass "$1: no way back: $(grep -o "can't downgrade.*" "$WK/up.log" | head -1 | cut -c1-120)"; else tail -3 "$WK/up.log" | cut -c1-500; fail "$1: refused for another reason"; fi
}
memory() { printf '    resources:\n      requests:\n        memory: %s\n' "$1" >> "$WK/acct.yaml"; }
memory_is() { [ "$(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.spec.resources.requests.memory}')" = "$2" ] && pass "$1: the changed value arrived in the Cluster [$2]" || fail "$1: the changed value did not arrive"; }

stuck() { # <label>: the pod from $OP waits for want of a token, Keycloak is without a database
  local p; gone() { ! tok_ok; }
  no_token() { p=$(pods_from "$DB" "$OP" | awk '$2=="false"{print $1}' | head -1); [ -n "$p" ] || return 1
    { kc -n "$NS" logs "$p" --all-containers --tail=200; kc -n "$NS" logs "$p" -c postgres --previous --tail=200; kc -n "$NS" logs "$p" -c bootstrap-controller --previous --tail=200; } > "$OUT/stuck.txt" 2>/dev/null; grep -q 'serviceaccount/token' "$OUT/stuck.txt"; }
  waitfor 90 no_token && waitfor 12 gone && pass "$1: stuck for want of a token, Keycloak gives none either" || { snap; fail "$1: not stuck as expected"; }
}
out_again() { # <label> <from ms>: healthy, all rows, Keycloak writes
  ready_on "$1" "$DB" "$2"; same_account "$1"; ev "$1: the account: $(acc)"
}

case "$ARM" in
forgotten)
  uid1() { kc -n "$NS" get pod "$DB-1" -o json 2>/dev/null | jq -r 'select(.metadata.deletionTimestamp==null)|.metadata.uid'; }
  still() { # <label> <uid before> <seconds>: the same pod the whole time, never ready. The operator replaces a pod only when all pods report
    local i; for i in $(seq 1 $(($3 / 5))); do
      [ "$(uid1)" = "$2" ] && [ "$(kc -n "$NS" get "$CL" "$DB" -o json | jq -r '.status.readyInstances//0')" = 0 ] || { snap; fail "$1: the pod changed or is ready after $((i * 5)) s"; return 1; }; sleep 5; done
    [ -n "$2" ] && pass "$1: $3 s later still the same pod, not ready: $(snap)" || fail "$1: no pod"
  }
  one_pod() { kc -n "$NS" delete pod "$DB-1" --wait=true --timeout=300s >/dev/null && pass "$1: the pod $DB-1 is deleted once"; }
  again() { # <label>: word operator, healthy on UP, back: stuck
    local t; word operator; up "$1, operator" "$NOW"; t=$(ms); to_operator "$CNPG_UP" "$UP_APP"; out_again "$1, on $UP_APP" "$t"; settle_token "$1"
    T0=$(ms); to_operator "$CNPG_BACK" "$BACK_APP"; stuck "$1"
  }
  step "R1. no word, the operator to $UP_APP and back: stuck"
  begin ""; works start; T=$(ms); to_operator "$CNPG_UP" "$UP_APP"; out_again "R1, on $UP_APP" "$T"; settle_token R1
  T0=$(ms); to_operator "$CNPG_BACK" "$BACK_APP"; stuck R1
  step "R2. the operator forward again, nothing by hand: no rescue"
  P=$(uid1); to_operator "$CNPG_UP" "$UP_APP"; still "R2, on $UP_APP again" "$P" 600
  step "R3. the pod is deleted once on $UP_APP, no word"
  T=$(ms); one_pod R3; out_again "R3, rescued on $UP_APP" "$T"; report "R3, from the way back to the end of the rescue" "$T0" "$(ms)"; settle_token R3; works rescued
  step "R4. create takes the account over on $UP_APP, then the way back, nothing by hand"
  word create; plain_helm "R4, create with plain Helm"
  P=$(pod_uid); T=$(ms); up "R4, create with --take-ownership" "$NOW" --take-ownership; same_pod "R4, create with --take-ownership" "$P" "$T"; same_account R4; token_is R4 open; ev "R4: the account: $(acc)"
  T=$(ms); to_operator "$CNPG_BACK" "$BACK_APP"; out_again "R4, on $BACK_APP" "$T"; token_is "R4, on $BACK_APP" open; works back
  step "R5. stuck once more: existing does not help, create and one deleted pod on $BACK_APP do"
  again R5
  word existing; up "R5, existing" "$NOW"; one_pod "R5, existing"; sleep 30; stuck "R5, existing and a new pod"
  word create; up "R5, create" "$NOW" --take-ownership; token_is "R5, create" open; still "R5, create alone" "$(uid1)" 120
  T=$(ms); one_pod R5; out_again "R5, rescued on $BACK_APP" "$T"; works five
  step "R6. stuck once more, the operator forward in vain, then create on $UP_APP, the way back, and one deleted pod"
  again R6; P=$(uid1)
  to_operator "$CNPG_UP" "$UP_APP"; still "R6, on $UP_APP again" "$P" 120
  word create; up "R6, create on $UP_APP" "$NOW" --take-ownership; token_is "R6, create" open; still "R6, create alone on $UP_APP" "$P" 120
  to_operator "$CNPG_BACK" "$BACK_APP"; still "R6, back on $BACK_APP" "$P" 120
  T=$(ms); one_pod R6; out_again "R6, rescued on $BACK_APP" "$T"; token_is "R6, rescued" open; works end;;
image)
  step "I. the published chart $PREV without imageName, on $OP"
  word ""; install "$PUBLISHED" --version "$PREV"; serving; put i-1; I0=$(image); ev "start: $I0, PostgreSQL $(major)"
  [ "$I0" = "spec $IMG, status $IMG" ] && pass "start: the operator wrote its default into the Cluster" || fail "start: $I0"
  P=$(pod_uid); T=$(ms); to_operator "$CNPG_UP" "$UP_APP"; stays "I, operator $UP_APP" "$P" "$T"
  word ""; memory 300Mi; P=$(pod_uid); T=$(ms); up "I, this chart, a changed value" "$NOW"; memory_is "I, this chart" 300Mi; stays "I, this chart, a changed value" "$P" "$T"
  word ""; memory 310Mi; P=$(pod_uid); T=$(ms); up "I, back to $PREV, a changed value" "$PUBLISHED" --version "$PREV"; memory_is "I, $PREV" 310Mi; stays "I, back to $PREV, a changed value" "$P" "$T"
  step "I. the same image is written into the values"
  word ""; memory 310Mi; printf '    imageName: "%s"\n' "$IMG" >> "$WK/acct.yaml"; P=$(pod_uid); T=$(ms); up "I, image written in, the chart unchanged" "$PUBLISHED" --version "$PREV"; same_pod "I, image written in" "$P" "$T"; [ "$(image)" = "$I0" ] && pass "I, image written in: $I0" || fail "I, image written in: $(image)"
  P=$(pod_uid); T=$(ms); up "I, this chart again" "$NOW"; stays "I, this chart again, with the image" "$P" "$T"
  step "I. and taken out again"
  word ""; memory 310Mi; T=$(ms); up "I, image taken out" "$NOW"; nineteen "I, image taken out" nineteen; report "I, image taken out" "$T" "$(ms)"
  back_to_18 "I, the old image again";;
promote-noimage)
  step "P. a restore on $UP_APP, promoted without db.cloudnativepg.imageName"
  begin create; works main; T=$(ms); to_operator "$CNPG_UP" "$UP_APP"; ready_on "P, operator $UP_APP" "$DB" "$T"
  word create create; up "P, restore" "$NOW"; DB=keycloak-db-restored; watch_db; ready_on "P, restored" "$DB"; works restored
  I0=$(image); ev "P, restored: $I0, PostgreSQL $(major)"
  left() { printf '    recovery:\n      enabled: false\n      clusterName: %s\n      imageName: "%s"\n' "$DB" "$IMG" >> "$WK/acct.yaml"; }
  word create "" promoted; left; refused "P, promotion without the image" "db.cloudnativepg.imageName is empty, but $DB is a restored Cluster that is now the main one" "$NOW"
  word create "" promoted; left; printf '    imageName: "%s"\n' "$IMG" >> "$WK/acct.yaml"; P=$(pod_uid); T=$(ms)
  up "P, promotion with the image" "$NOW"; stays "P, promotion with the image" "$P" "$T"; works promoted
  step "P. control: without recovery.clusterName in the values the chart cannot see it"
  word create "" promoted; T=$(ms); up "P, image and recovery taken out" "$NOW"; nineteen "P, image and recovery taken out" nineteen; report "P, image and recovery taken out" "$T" "$(ms)"
  back_to_18 "P, the old image again";;
new)
  step "1. a new database with create"
  begin create; live_is 1 "$DB"; token_is 1 open; [ -z "$(owner)" ] && pass "1: the account has no owner" || fail "1: the account belongs to $(owner)"
  works new
  step "2. back to the published chart $PREV, with the values as they are"
  P=$(pod_uid); T=$(ms); up "2, back to $PREV" "$PUBLISHED" --version "$PREV"; live_is "2, $PREV" ""; sleep 90
  ready_on "2, back to $PREV" "$DB" "$T"; same_account "2, $PREV"; settle_token "2, $PREV"
  [ "$(pod_uid)" = "$P" ] && ev "2, back to $PREV: the same database pod" || ev "2, back to $PREV: the database pod was replaced"
  works prev; new_pod "2, $PREV, pod deleted"
  step "2. forward again"
  P=$(pod_uid); T=$(ms); up "2, forward" "$NOW"; live_is "2, forward" "$DB"; sleep 90
  ready_on "2, forward" "$DB" "$T"; same_account "2, forward"; token_is "2, forward" open
  [ "$(pod_uid)" = "$P" ] && ev "2, forward: the same database pod" || ev "2, forward: the database pod was replaced"
  works again; rights "2, end";;
back)
  [ "$CNPG_CHART_VERSION" != "$CNPG_BACK" ] || die "ARM back needs a CNPG_CHART_VERSION newer than $CNPG_BACK"
  UP_APP=$OP
  step "3. a new database with create on $UP_APP; and one without the word (control)"
  begin create; token_is 3 open
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata:\n  name: plain\n  namespace: %s\nspec:\n  instances: 1\n  imageName: "%s"\n  storage:\n    size: 1Gi\n' "$NS" "$IMG" | kc apply -f - >/dev/null || fail "3: the control is not accepted"
  settled plain "$UP_APP" 1 600 && pass "3: control: healthy on $UP_APP" || fail "3: control: not healthy on $UP_APP"
  works new
  step "3. the operator goes back: $UP_APP -> $BACK_APP"
  P=$(pod_uid); T=$(ms); to_operator "$CNPG_BACK" "$BACK_APP"
  ready_on "3, on $BACK_APP" "$DB" "$T"; same_account "3, on $BACK_APP"; token_is "3, on $BACK_APP" open
  [ "$(pod_uid)" != "$P" ] && pass "3: the pod comes from $BACK_APP" || fail "3: the pod was not replaced"
  works older; new_pod "3, on $BACK_APP, pod deleted"
  [ "$(kc -n "$NS" get sa plain -o jsonpath='{.automountServiceAccountToken}')" = false ] && pass "3: control: its account is closed" || fail "3: control: its account is open"
  PP=""; old_pod() { PP=$(pods_from plain "$BACK_APP" | awk '$2=="false"{print $1}' | head -1); [ -n "$PP" ]; }
  waitfor 60 old_pod || fail "3: control: no waiting pod from $BACK_APP"
  tokenless() { kc -n "$NS" logs "$PP" --all-containers --tail=200 2>/dev/null > "$OUT/plain.txt"; kc -n "$NS" logs "$PP" -c bootstrap-controller --previous --tail=200 >> "$OUT/plain.txt" 2>/dev/null; kc -n "$NS" logs "$PP" -c postgres --previous --tail=200 >> "$OUT/plain.txt" 2>/dev/null; grep -q 'serviceaccount/token' "$OUT/plain.txt"; }
  waitfor 60 tokenless && pass "3: control: without the word the database does not start on $BACK_APP: $(grep -o 'open [^ ]*serviceaccount/token[^"\\]*' "$OUT/plain.txt" | head -1)" || { tail -5 "$OUT/plain.txt" | cut -c1-400; fail "3: control: the database without the word is not stuck for want of a token"; }
  step "3. forward again: $BACK_APP -> $UP_APP"
  T=$(ms); to_operator "$CNPG_CHART_VERSION" "$UP_APP"
  ready_on "3, on $UP_APP again" "$DB" "$T"; token_is "3, on $UP_APP again" open; works newer;;
existing)
  step "4. an existing database, without the key"
  begin ""; live_is 4 ""; [ "$(owner)" = "Cluster/$DB" ] && pass "4: the operator made the account" || fail "4: owner of the account: [$(owner)]"
  settle_token "4, start"; works start
  step "4. existing"
  B=$(token); turn "4, existing" existing; [ "$(token)" = "$B" ] && pass "4, existing: the account is as it was ($B)" || fail "4, existing: the account was [$B], is [$(token)]"
  works named; new_pod "4, existing, pod deleted"
  step "4. back to the published chart $PREV and forward"
  P=$(pod_uid); T=$(ms); up "4, back to $PREV" "$PUBLISHED" --version "$PREV"; live_is "4, $PREV" ""; sleep 90; report "4, back to $PREV" "$T" "$(ms)"
  [ "$(pod_uid)" = "$P" ] && pass "4, back to $PREV: the same database pod" || fail "4, back to $PREV: the database pod was replaced"
  T=$(ms); up "4, forward" "$NOW"; live_is "4, forward" "$DB"; sleep 90; report "4, forward" "$T" "$(ms)"
  [ "$(pod_uid)" = "$P" ] && pass "4, forward: the same database pod" || fail "4, forward: the database pod was replaced"
  waitfor 180 tok_ok; same_account "4, forward"; works forward
  turn "4, operator" operator; works operator
  step "4. create takes the operator's account over, and the words after it"
  word create; plain_helm "4, create with plain Helm"
  turn "4, operator to create" create --take-ownership; ev "4: the account: $(acc)"; [ "$(owner)" = "Cluster/$DB" ] && pass "4: the Cluster is still its owner" || fail "4: owner [$(owner)]"
  works taken; new_pod "4, create, pod deleted"; rights "4, create"
  turn "4, create to existing" existing; token_is "4, create to existing" open
  turn "4, existing to operator" operator; turn "4, operator to create again, plain Helm" create; works end;;
words)
  step "6. the word is changed on a running database"
  begin create; works start
  turn "6, create to existing" existing; token_is "6, create to existing" open
  turn "6, existing to create" create
  turn "6, create to operator" operator; new_pod "6, operator, pod deleted"; works operator
  turn "6, operator to existing" existing
  turn "6, existing to operator" operator
  turn "6, operator to create" create; new_pod "6, create, pod deleted"; works end; rights "6, end";;
waits)
  step "7. existing on a new database"
  word existing; install "$NOW"; no_account 7; sleep 60
  [ -z "$(kc -n "$NS" get pods -l "cnpg.io/cluster=$DB" -o name)" ] && pass "7: no pod without the account" || fail "7: there is a pod"
  ev "7: the Cluster says: $(kc -n "$NS" get "$CL" "$DB" -o json | jq -c '{phase:.status.phase,reason:.status.phaseReason}')"
  ev "7: the event: $(kc -n "$NS" get events -o json | jq -r '[.items[]|select(.reason=="ServiceAccountNotFound")|.message][0]')"
  step "7. create repairs it"
  word create; up "7, create" "$NOW"; serving; SAU=$(sa_json | jq -r .metadata.uid); live_is "7, create" "$DB"; token_is "7, create" open; rights "7, create"; works repaired;;
promote-existing|promote-operator)
  TO=${ARM#promote-}
  step "5. a restore with recovery.serviceAccount: create"
  begin create; works main
  word create create; up "5, restore" "$NOW"; DB=keycloak-db-restored; watch_db
  ready_on "5, restored" "$DB"; live_is "5, restored" "$DB"; rights "5, restored"; token_is "5, restored" open; SAU=$(sa_json | jq -r .metadata.uid); works restored
  refused "5, the published chart $PREV with recovery.serviceAccount" "additional properties 'serviceAccount' not allowed" "$PUBLISHED" --version "$PREV"
  step "5. the promotion with $TO"
  P=$(pod_uid); T=$(ms); PROM=promoted; word "$TO" "" promoted; up "5, promotion" "$NOW"
  [ "$TO" = existing ] && live_is "5, promoted" "$DB" || live_is "5, promoted" ""
  sleep 90; ready_on "5, promoted" "$DB" "$T"; same_account "5, promoted"
  [ "$(pod_uid)" = "$P" ] && ev "5, promotion: the same database pod" || ev "5, promotion: the database pod was replaced"
  [ "$TO" = existing ] && token_is "5, promoted" open || settle_token "5, promoted"
  OSN=$(kc -n "$NS" get "$CL" "$DB" -o jsonpath='{.spec.plugins[0].parameters.barmanObjectName}'); [ "$OSN" = "$DB-objectstore" ] && pass "5: the promoted Cluster archives through its own ObjectStore" || fail "5: ObjectStore [$OSN]"
  works promoted; new_pod "5, promoted, pod deleted"
  if [ "$TO" = existing ]; then turn "5, then operator" operator; new_pod "5, operator, pod deleted"; fi
  turn "5, then create" create; works end; rights "5, end";;
esac

echo; echo "RESULT arm=$ARM fails=$FAILS $(now)"
exit "$FAILS"
