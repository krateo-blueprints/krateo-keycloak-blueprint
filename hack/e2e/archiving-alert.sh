#!/usr/bin/env bash
# The "archiving breaks" arm of hack/e2e/backups.sh (SOURCED by it, not run): the alerts on the object-store WAL archiving
# (db.cloudnativepg.backup.objectStore.alerts, templates/alert-archiving.yaml).
#
# What this arm proves, and what it does not:
#   PROVEN  the rendered Alerts are admitted by the REAL Alert CRD (alert-provider-crds, installed from its chart): server-side dry-run,
#           then installed; a mutated Alert is refused (the CRD validates).
#   PROVEN  the Alerts' own spec.where, read back from the cluster, evaluated by a real ClickHouse (clickhouse-local, the version the
#           platform runs) over the REAL logs of the archiving pod in three windows (healthy, credential broken, credential restored):
#           failures >= failureThreshold only when broken; success lines >= 1 only when healthy and restored; scope controls.
#   NOT     that HyperDX evaluates the Alert, or that the collector ships these lines with these attributes (there is no HyperDX or
#           collector in CI): the rows are built from `kubectl logs`, with the resource attributes the platform's default alerts read
#           (telemetry.source, k8s.namespace.name, k8s.pod.name). Proven only by a run against the platform's own ClickHouse.
# Needs from the caller: kc hm now step pass fail die waitfor, WK OUT NS DB STORE ROOT, the stack (RustFS, store-creds in $NS), the
# stamped chart in $WK/keycloak and the helper P (db.cloudnativepg.backup.objectStore).

ALERT_CRDS_VERSION=${ALERT_CRDS_VERSION:-0.2.99}                       # alert-provider-crds chart (the Alert CRD)
# clickhouse-local: the ClickHouse the platform runs (krateo-observability's clickhouse-server 24.8.14.39), from the official GitHub
# release asset (138 MB), pinned by its version and sha512 (also published next to the asset as .sha512).
CH_VERSION=${CH_VERSION:-24.8.14.39}
CH_SHA512=${CH_SHA512:-f7ff660df46e40e4aa94dc360a00386f3f21030a76366e080ed1c3ae2c91b1754debe745459bf8ee1881bb509066dd062b8b76ec983bfba463cefff18b1854e4}

stack_clickhouse_local() {
  local tgz="$WK/ch.tgz" url="https://github.com/ClickHouse/ClickHouse/releases/download/v$CH_VERSION-lts/clickhouse-common-static-$CH_VERSION-amd64.tgz"
  curl -sSfL --retry 3 -o "$tgz" "$url" || return 1
  echo "EVIDENCE clickhouse-local archive: $(wc -c < "$tgz") bytes from $url"
  [ "$(sha512sum "$tgz" | cut -d' ' -f1)" = "$CH_SHA512" ] || { echo "sha512 mismatch"; return 1; }
  mkdir -p "$WK/ch" && tar -xzf "$tgz" -C "$WK/ch" --wildcards '*/usr/bin/clickhouse' --strip-components=3 || return 1
  CHL="$WK/ch/clickhouse"
  [ -x "$CHL" ] || return 1
  "$CHL" local --query "select version()"
}

# kubectl logs of every container of the Cluster's pods since $3, as otel_logs-shaped JSON lines in $2 (Body is the log line)
capture_logs() {
  local ns=$1 out=$2 since=$3 p c
  : > "$out"
  for p in $(kc -n "$ns" get pods -l "cnpg.io/cluster=$DB" -o name | sed 's#^pod/##'); do
    for c in postgres plugin-barman-cloud; do
      kc -n "$ns" logs "$p" -c "$c" --timestamps --since-time="$since" 2>/dev/null \
        | jq -Rc --arg ns "$ns" --arg pod "$p" --arg c "$c" \
            '{Timestamp: (split(" ")[0]), Body: (sub("^[^ ]+ "; "")), ServiceName: $c,
              ResourceAttributes: {"telemetry.source": "", "k8s.namespace.name": $ns, "k8s.pod.name": $pod, "k8s.container.name": $c}}' >> "$out"
    done
  done
}

# count_where <where> <jsonl>: rows the predicate matches
count_where() {
  "$CHL" local --structure "Timestamp String, Body String, ServiceName String, ResourceAttributes Map(String,String)" \
    --input-format JSONEachRow --table otel_logs --query "SELECT count() FROM otel_logs WHERE $1" < "$2"
}
alert_where() { kc -n "$AN" get alert.observability.krateo.io "$1" -o jsonpath='{.spec.where}'; }
alert_count() { count_where "$(alert_where "$1")" "$2"; }

arm_archiving_alert() {
  AN=kc-alert
  local FAIL_A=$DB-wal-archiving-failing STOP_A=$DB-wal-archiving-stopped
  step "ARCHIVING ALERTS: the Alert CRD (alert-provider-crds $ALERT_CRDS_VERSION) and the rendered Alerts"
  hm install alert-provider-crds oci://ghcr.io/krateo-platformops/charts/alert-provider-crds --version "$ALERT_CRDS_VERSION" > "$WK/alert-crds.log" 2>&1 \
    && pass "alert-provider-crds $ALERT_CRDS_VERSION installed" || { tail -5 "$WK/alert-crds.log"; die "alert-provider-crds"; }
  kc get crd alerts.observability.krateo.io >/dev/null 2>&1 && pass "Alert CRD served (observability.krateo.io/v1alpha1)" || die "Alert CRD missing"
  kc wait --for=condition=Established crd/alerts.observability.krateo.io --timeout=60s >/dev/null 2>&1 || true

  # free memory: the previous arm's clusters, then a fresh namespace of its own
  local n
  for n in "${XN:-kc-existing}" "${LN:-kc-lock}" "${MN:-kc-move}"; do kc -n "$n" delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1; done
  kc create namespace $AN >/dev/null
  kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $AN apply -f - >/dev/null \
    && pass "[alert] credential Secret store-creds copied (values not printed)" || die "[alert] copy of store-creds"
  # explicit values file (never --reuse-values): the whole arm configuration, one file for the dry-run and the install
  cat > "$WK/alert-values.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://backups/keycloak-alert
        endpointURL: http://rustfs.$NS.svc:9000
        sidecar:
          checksumsWhenRequired: true
        s3:
          accessKeyId:
            name: store-creds
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: store-creds
            key: ACCESS_SECRET_KEY
        alerts:
          enabled: true
YAML
  local VALS=(-f "$WK/alert-values.yaml")

  # server-side dry-run of the rendered Alerts against the real CRD, before anything is installed; a mutated Alert is refused
  helm template keycloak "$WK/keycloak" -n $AN "${VALS[@]}" --api-versions barmancloud.cnpg.io/v1/ObjectStore --show-only templates/alert-archiving.yaml > "$WK/alerts.yaml" 2> "$WK/alerts.err" \
    || { cat "$WK/alerts.err"; die "[alert] render of the Alerts"; }
  [ "$(grep -c '^kind: Alert$' "$WK/alerts.yaml")" = 2 ] && pass "[alert] two Alerts rendered" || fail "[alert] the render does not hold two Alerts"
  kc apply --dry-run=server -f "$WK/alerts.yaml" > "$WK/alerts-dry.log" 2>&1 \
    && pass "[alert] server-side dry-run: the real Alert CRD admits both rendered Alerts" || { cat "$WK/alerts-dry.log"; fail "[alert] the Alert CRD refuses the rendered Alerts"; }
  sed 's/^  interval: 15m$/  interval: 7m/' "$WK/alerts.yaml" > "$WK/alerts-bad.yaml"
  kc apply --dry-run=server -f "$WK/alerts-bad.yaml" > "$WK/alerts-bad.log" 2>&1 \
    && fail "[alert] control: an Alert with interval 7m was admitted (the dry-run proves nothing)" || pass "[alert] control: an Alert with interval 7m is refused by the CRD ($(grep -o 'Unsupported value[^,]*' "$WK/alerts-bad.log" | head -1))"

  hm install keycloak "$WK/keycloak" -n $AN "${VALS[@]}" > "$WK/kc-alert.log" 2>&1 \
    && pass "[alert] keycloak chart installed (objectStore and alerts enabled)" || { tail -20 "$WK/kc-alert.log"; die "[alert] keycloak chart"; }
  for a in $FAIL_A $STOP_A; do
    kc -n $AN get alert.observability.krateo.io "$a" >/dev/null 2>&1 && pass "[alert] Alert $a exists in the cluster" || fail "[alert] Alert $a missing"
  done
  echo "EVIDENCE [alert] $FAIL_A: $(kc -n $AN get alert.observability.krateo.io $FAIL_A -o json | jq -c '.spec|{where,threshold,thresholdType,interval,severity}')"
  echo "EVIDENCE [alert] $STOP_A: $(kc -n $AN get alert.observability.krateo.io $STOP_A -o json | jq -c '.spec|{where,threshold,thresholdType,interval,severity}')"

  waitfor 120 kc -n $AN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[alert] CNPG cluster Ready" || { kc -n $AN get cluster,pods; die "[alert] cluster not Ready"; }
  waitfor 60 kc -n $AN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[alert] ContinuousArchiving True" || fail "[alert] ContinuousArchiving not True"
  A_done() { kc -n $AN get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
  waitfor 120 A_done && pass "[alert] immediate base backup completed" || { kc -n $AN get backup -o wide; die "[alert] no completed base backup"; }

  asql() { kc -n $AN exec $DB-1 -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
  local stat="select format('%s %s %s %s', archived_count, failed_count, coalesce(last_archived_wal,'-'), coalesce(last_failed_wal,'-')) from pg_stat_archiver"
  a_archived() { asql "select archived_count from pg_stat_archiver"; }
  a_failed() { asql "select failed_count from pg_stat_archiver"; }
  asql "create table if not exists alert_load(n int)" >/dev/null
  local THRESH; THRESH=$(kc -n $AN get alert.observability.krateo.io $FAIL_A -o jsonpath='{.spec.threshold}')

  step "ARCHIVING ALERTS: clickhouse-local $CH_VERSION"
  stack_clickhouse_local > "$WK/ch.log" 2>&1 && pass "clickhouse-local $CH_VERSION fetched, sha512 verified ($(tail -1 "$WK/ch.log"))" || { cat "$WK/ch.log"; die "clickhouse-local"; }

  step "ARCHIVING ALERTS: window HEALTHY (archiving works)"
  local T_H; T_H=$(now)
  local before; before=$(a_archived)
  for i in 1 2 3; do asql "insert into alert_load select generate_series(1,2000)" >/dev/null; asql "select pg_switch_wal()" >/dev/null; sleep 4; done
  a_more() { [ "$(a_archived)" -ge $((before+3)) ]; }
  waitfor 36 a_more && pass "[alert] healthy: 3 more WAL segments archived (pg_stat_archiver: $(asql "$stat"))" || { asql "$stat"; fail "[alert] healthy: WAL not archived"; }
  sleep 5
  capture_logs $AN "$WK/win-healthy.jsonl" "$T_H"
  cp "$WK/win-healthy.jsonl" "$OUT/alert-window-healthy.jsonl"
  echo "EVIDENCE [alert] healthy window: $(wc -l < "$WK/win-healthy.jsonl") log lines; archiver lines: $(jq -r 'select(.Body|test("rchiv")) | .ServiceName+": "+(.Body[0:240])' "$WK/win-healthy.jsonl" | head -4 | tr '\n' '|')"
  local HF HS
  HF=$(alert_count $FAIL_A "$WK/win-healthy.jsonl"); HS=$(alert_count $STOP_A "$WK/win-healthy.jsonl")
  echo "EVIDENCE [alert] HEALTHY window: failures-predicate rows=$HF (alert fires at >= $THRESH), success-predicate rows=$HS (alert fires at < 1)"
  [ "$HF" = 0 ] && pass "[alert] healthy: the failures predicate matches 0 rows" || fail "[alert] healthy: the failures predicate matches $HF rows"
  [ "${HS:-0}" -ge 1 ] && pass "[alert] healthy: the absence predicate counts $HS success lines (>= 1, so the stopped alert stays quiet)" || fail "[alert] healthy: no 'Archived WAL file' line matched the absence predicate"

  step "ARCHIVING ALERTS: window BROKEN (the destination credential is replaced by a wrong one)"
  local F0; F0=$(a_failed)
  kc -n $AN patch secret store-creds --type merge -p "{\"stringData\":{\"ACCESS_SECRET_KEY\":\"wrong-$(openssl rand -hex 8)\"}}" >/dev/null \
    && pass "[alert] ACCESS_SECRET_KEY replaced with a wrong value" || die "[alert] could not break the credential"
  sleep 6
  local T_B; T_B=$(now)
  asql "insert into alert_load select generate_series(1,2000)" >/dev/null; asql "select pg_switch_wal()" >/dev/null
  b_failed() { [ "$(a_failed)" -ge $((F0+THRESH+1)) ]; }
  waitfor 90 b_failed && pass "[alert] pg_stat_archiver failed_count rose by at least $((THRESH+1)) ($F0 -> $(a_failed))" || { asql "$stat"; fail "[alert] failed_count did not rise"; }
  echo "EVIDENCE [alert] ContinuousArchiving while broken: $(kc -n $AN get cluster.postgresql.cnpg.io $DB -o json | jq -c '[.status.conditions[]?|select(.type=="ContinuousArchiving")|{status,reason}]')"
  sleep 5
  capture_logs $AN "$WK/win-broken.jsonl" "$T_B"
  cp "$WK/win-broken.jsonl" "$OUT/alert-window-broken.jsonl"
  echo "EVIDENCE [alert] broken window: $(wc -l < "$WK/win-broken.jsonl") log lines; archiver lines: $(jq -r 'select(.Body|test("rchiv")) | .ServiceName+": "+(.Body[0:300])' "$WK/win-broken.jsonl" | head -4 | tr '\n' '|')"
  local BF BS
  BF=$(alert_count $FAIL_A "$WK/win-broken.jsonl"); BS=$(alert_count $STOP_A "$WK/win-broken.jsonl")
  echo "EVIDENCE [alert] BROKEN window: failures-predicate rows=$BF (alert fires at >= $THRESH), success-predicate rows=$BS (alert fires at < 1)"
  [ "${BF:-0}" -ge "$THRESH" ] && pass "[alert] broken: the failures predicate matches $BF rows (>= failureThreshold $THRESH, so the failures alert fires)" || fail "[alert] broken: the failures predicate matches $BF rows, below $THRESH"
  [ "$BS" = 0 ] && pass "[alert] broken: the absence predicate counts 0 success lines (< 1, so the stopped alert fires)" || fail "[alert] broken: $BS success lines in the broken window"

  step "ARCHIVING ALERTS: predicate controls (the test can fail)"
  # scope: the same lines under another namespace, another pod name, or a k8s-events source must not match
  local CF cname cfilter
  for cname in "namespace" "pod name" "telemetry source"; do
    case "$cname" in
      namespace) cfilter='.ResourceAttributes["k8s.namespace.name"]="other-namespace"';;
      "pod name") cfilter='.ResourceAttributes["k8s.pod.name"]="keycloak-db-restored-1"';;
      *) cfilter='.ResourceAttributes["telemetry.source"]="k8s-events"';;
    esac
    jq -c "$cfilter" "$WK/win-broken.jsonl" > "$WK/win-ctl.jsonl"
    CF=$(alert_count $FAIL_A "$WK/win-ctl.jsonl")
    [ "$CF" = 0 ] && pass "[alert] control: the failure lines with another $cname match 0 rows (scope holds)" || fail "[alert] control: scope broken by another $cname, $CF rows"
  done
  # literal: the predicate with its message literal mutated matches nothing in the broken window; the unmutated one did
  local W MUT; W=$(alert_where $FAIL_A); MUT=${W/Failed archiving WAL/Failed archiving WALX}
  [ "$MUT" != "$W" ] && [ "$(count_where "$MUT" "$WK/win-broken.jsonl")" = 0 ] && pass "[alert] control: a mutated message literal matches 0 rows in the broken window" || fail "[alert] control: the mutated literal still matches"
  # the success line must not leak into the failures alert, nor the failure line into the absence alert
  [ "$(count_where "$(alert_where $STOP_A)" "$WK/win-broken.jsonl")" = 0 ] && pass "[alert] control: failure lines are not counted as successes" || fail "[alert] control: the absence predicate matches the broken window"

  step "ARCHIVING ALERTS: credential restored, archiving recovers"
  kc -n "$NS" get secret store-creds -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d > "$WK/sk" \
    && kc -n $AN patch secret store-creds --type merge -p "{\"stringData\":{\"ACCESS_SECRET_KEY\":\"$(cat "$WK/sk")\"}}" >/dev/null && pass "[alert] ACCESS_SECRET_KEY restored" || die "[alert] restore of the credential"
  rm -f "$WK/sk"
  local A1; A1=$(a_archived)
  local T_R; T_R=$(now)
  recovered() { [ "$(a_archived)" -gt "$A1" ]; }
  waitfor 60 recovered && pass "[alert] archiving resumed: archived_count $A1 -> $(a_archived)" || { asql "$stat"; fail "[alert] archiving did not resume"; }
  waitfor 36 kc -n $AN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[alert] ContinuousArchiving True again" || fail "[alert] ContinuousArchiving not True after the restore"
  # the backlog is uploaded, then failed_count must stop rising (PostgreSQL retries every ~60 s)
  sleep 20
  local F1; F1=$(a_failed); sleep 90; local F2; F2=$(a_failed)
  echo "EVIDENCE [alert] failed_count after recovery: $F1, 90 s later: $F2 (archiver: $(asql "$stat"))"
  [ "$F1" = "$F2" ] && pass "[alert] failed_count stopped rising ($F2)" || fail "[alert] failed_count still rising ($F1 -> $F2)"
  asql "insert into alert_load select generate_series(1,2000)" >/dev/null; asql "select pg_switch_wal()" >/dev/null; sleep 12
  capture_logs $AN "$WK/win-restored.jsonl" "$T_R"
  cp "$WK/win-restored.jsonl" "$OUT/alert-window-restored.jsonl"
  local RS; RS=$(alert_count $STOP_A "$WK/win-restored.jsonl")
  [ "${RS:-0}" -ge 1 ] && pass "[alert] restored: the absence predicate counts $RS success lines again" || fail "[alert] restored: no success line"
  local RC; RC=$(alert_count $FAIL_A <(jq -c 'select(.Timestamp > "'"$(date -u -d '-100 seconds' +%Y-%m-%dT%H:%M:%S)"'")' "$WK/win-restored.jsonl"))
  echo "EVIDENCE [alert] restored window, last 100 s: failures-predicate rows=$RC"
  [ "$RC" = 0 ] && pass "[alert] restored: no failure line in the last 100 s" || fail "[alert] restored: $RC failure lines in the last 100 s"
}
