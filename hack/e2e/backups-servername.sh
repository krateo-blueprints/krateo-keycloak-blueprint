# Sourced by hack/e2e/backups.sh after backups-copy.sh (shares its helpers, variables and cleanup); not run on its own. Two arms: T2 and T3.
#
# T2  PROMOTION WITHOUT CHANGING backup.objectStore.serverName. The main Cluster archives under its own serverName X
#     (backup.objectStore.serverName). A restored Cluster is made with recovery.archive (its own folder, the default: its cluster name),
#     then PROMOTED in the documented way but WITHOUT setting backup.objectStore.serverName to the folder the restored Cluster already
#     uses. The promoted Cluster then archives into X, the folder of the old main, which is kept and keeps archiving there. Nothing is
#     asserted about WHAT happens (that is the measurement); it is RECORDED row by row, and one verdict line says whether anything
#     reported the shared folder: ContinuousArchiving of both Clusters, the archiver's failed_count and last_failed_wal, the plugin's
#     log lines, the Backup objects, and whether both Clusters still archive into X.
# Every helm call uses an explicit values file (never --reuse-values).
TN=kc-srv
X=folder-x
tsql() { local c=$1; shift; kc -n $TN exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
trows() { tsql "$1" "select coalesce(string_agg(id, ',' order by id),'') from pitr_marker"; }
tcond() { kc -n $TN get cluster.postgresql.cnpg.io "$1" -o json | jq -r '[.status.conditions[]?|select(.type=="ContinuousArchiving")|.status]|first // "none"'; }
tarch() { tsql "$1" "select row_to_json(a)::text from (select archived_count, failed_count, last_archived_wal, last_failed_wal, last_failed_time from pg_stat_archiver) a" 2>&1; }
folders() { s3root ls srv-s1 "$PFX/" | cut -f1 | awk -F/ '{print $2}' | sort | uniq -c | tr -s ' ' | tr '\n' ';'; }
twal() { s3root ls srv-s1 "$PFX/$X/wals/" | cut -f1 | awk -F/ '{print $NF}' | grep -E '^[0-9A-F]{24}$' | cut -c1-8 | sort | uniq -c | tr -s ' ' | tr '\n' ';'; }

step "T2: free memory, namespace, bucket, port-forward"
kill "$PF" 2>/dev/null
kc -n $MN delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1
kc create namespace $TN >/dev/null
kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $TN apply -f - >/dev/null \
  && pass "[serverName] credential Secret copied (values not printed)" || die "[serverName] copy of store-creds"
kc -n "$NS" port-forward svc/rustfs 19000:9000 > "$WK/pf2.log" 2>&1 &
PF=$!
waitfor 12 curl -s -o /dev/null http://127.0.0.1:19000/ && pass "[serverName] port-forward to RustFS" || { cat "$WK/pf2.log"; die "[serverName] port-forward"; }
s3root mb srv-s1 >/dev/null || die "[serverName] create bucket srv-s1"

srv_values() { # srv_values [extra yaml file]: the complete values file; the main archives under serverName $X
  cat > "$WK/srv-values.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://srv-s1/$PFX
        endpointURL: http://rustfs.$NS.svc:9000
        serverName: $X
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
}
srv_values
step "T2: main Cluster archiving under serverName $X, a base backup, row A"
hm install keycloak "$WK/keycloak" -n $TN -f "$WK/srv-values.yaml" > "$WK/kc-srv1.log" 2>&1 && pass "[serverName] chart installed (serverName $X)" || { tail -20 "$WK/kc-srv1.log"; die "[serverName] install"; }
waitfor 120 kc -n $TN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[serverName] main Cluster Ready" || { kc -n $TN get cluster,pods; die "[serverName] main not Ready"; }
waitfor 60 kc -n $TN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[serverName] main archives (ContinuousArchiving True)" || die "[serverName] main not archiving"
srv_backup() { kc -n $TN get backup -o json | jq -e --arg c "$1" '[.items[]|select(.spec.cluster.name==$c and .spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 srv_backup $DB && pass "[serverName] main base backup completed" || { kc -n $TN get backup -o wide; die "[serverName] no main base backup"; }
tsql $DB "create table pitr_marker(id text primary key, at timestamptz default now())" >/dev/null
tsql $DB "insert into pitr_marker(id) values ('A')" >/dev/null
WA=$(tsql $DB "select pg_walfile_name(pg_current_wal_lsn())"); tsql $DB "select pg_switch_wal()" >/dev/null
t_archived() { local last; last=$(tsql "$1" "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$2" || "$last" == "$2" ]]; }
waitfor 60 t_archived $DB "$WA" && pass "[serverName] WAL holding row A archived" || die "[serverName] WAL not archived"
record "T2 folders in the store (objects per server folder): $(folders)"

step "T2: restore with recovery.archive (own folder = its cluster name), source folder $X"
python3 - "$WK/srv-values.yaml" "$SRC_IMG" "$X" <<'PY'
import sys, yaml
p, img, x = sys.argv[1:4]
v = yaml.safe_load(open(p))
v["db"]["cloudnativepg"]["recovery"] = {
    "enabled": True, "clusterName": "keycloak-db-restored", "imageName": img,
    "source": {"serverName": x},
    "archive": {"enabled": True},
}
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
hm upgrade keycloak "$WK/keycloak" -n $TN -f "$WK/srv-values.yaml" > "$WK/kc-srv2.log" 2>&1 && pass "[serverName] helm upgrade -f: recovery with archive" || { tail -20 "$WK/kc-srv2.log"; die "[serverName] recovery upgrade"; }
waitfor 180 kc -n $TN wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "[serverName] restored Cluster Ready" || { kc -n $TN get cluster,pods; die "[serverName] restored not Ready"; }
waitfor 60 kc -n $TN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "[serverName] restored Cluster archives under its own folder" || fail "[serverName] restored Cluster not archiving"
[ "$(kc -n $TN get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters.serverName}')" = keycloak-db-restored ] && pass "[serverName] its folder is keycloak-db-restored (not $X)" || fail "[serverName] the restored Cluster's folder is not its own"
waitfor 60 srv_backup keycloak-db-restored && pass "[serverName] first full backup of the restored Cluster completed (own folder)" || { kc -n $TN get backup -o wide; fail "[serverName] no full backup of the restored Cluster"; }
record "T2 folders in the store before the promotion: $(folders)"
tsql keycloak-db-restored "insert into pitr_marker(id) values ('C')" >/dev/null

step "T2: promote WITHOUT changing backup.objectStore.serverName ($X stays)"
record "T2 before: main archiver $(tarch $DB)"
record "T2 before: restored archiver $(tarch keycloak-db-restored)"
python3 - "$WK/srv-values.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
v = yaml.safe_load(open(p))
cn = v["db"]["cloudnativepg"]
cn["clusterName"] = "keycloak-db-restored"
cn["imageName"] = cn["recovery"]["imageName"]
cn["recovery"]["enabled"] = False
cn["recovery"]["archive"] = {"enabled": False}
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
PT=$(now)
hm upgrade keycloak "$WK/keycloak" -n $TN -f "$WK/srv-values.yaml" > "$WK/kc-srv3.log" 2>&1 && pass "[serverName] helm upgrade -f: promoted, serverName $X unchanged" || { tail -20 "$WK/kc-srv3.log"; die "[serverName] promotion upgrade"; }
record "T2 the promoted Cluster's plugin parameters: $(kc -n $TN get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.spec.plugins[0].parameters}')"
record "T2 the OLD main's plugin parameters (kept Cluster, last spec): $(kc -n $TN get cluster.postgresql.cnpg.io $DB -o jsonpath='{.spec.plugins[0].parameters}')"
SEEN=""
for i in $(seq 1 30); do
  L="restored ContinuousArchiving=$(tcond keycloak-db-restored) main ContinuousArchiving=$(tcond $DB) restored ready=$(kc -n $TN get cluster.postgresql.cnpg.io keycloak-db-restored -o jsonpath='{.status.phase}')"
  [ "$L" != "$SEEN" ] && { record "T2 $(date -u +%H:%M:%SZ) $L"; SEEN=$L; }
  sleep 5
done
tsql keycloak-db-restored "insert into pitr_marker(id) values ('F')" >/dev/null
tsql $DB "insert into pitr_marker(id) values ('M')" >/dev/null
WR=$(tsql keycloak-db-restored "select pg_walfile_name(pg_current_wal_lsn())"); tsql keycloak-db-restored "select pg_switch_wal()" >/dev/null
WM=$(tsql $DB "select pg_walfile_name(pg_current_wal_lsn())"); tsql $DB "select pg_switch_wal()" >/dev/null
waitfor 24 t_archived keycloak-db-restored "$WR"; RR=$?
waitfor 24 t_archived $DB "$WM"; RM=$?
record "T2 after: restored archiver $(tarch keycloak-db-restored)"
record "T2 after: main archiver $(tarch $DB)"
record "T2 WAL files archived under $X by timeline (objects per 8-character timeline prefix): $(twal)"
record "T2 folders in the store after: $(folders)"
record "T2 backups: $(kc -n $TN get backup -o json | jq -r '[.items[]|"\(.metadata.name)@\(.spec.cluster.name)=\(.status.phase // "none")"]|join(" ")')"
record "T2 ScheduledBackups: $(kc -n $TN get scheduledbackup.postgresql.cnpg.io -o json | jq -r '[.items[]|"\(.metadata.name)->\(.spec.cluster.name)"]|join(" ")')"
for c in keycloak-db-restored $DB; do
  kc -n $TN logs $c-1 -c plugin-barman-cloud --since-time="$(date -u -d @$PT +%Y-%m-%dT%H:%M:%SZ)" 2>&1 | grep -iE 'error|expected empty|not empty|already|check' | cut -c1-300 | head -6 | sed "s/^/RECORD T2 sidecar $c: /"
  kc -n $TN logs $c-1 -c postgres --since-time="$(date -u -d @$PT +%Y-%m-%dT%H:%M:%SZ)" 2>&1 | grep -iE 'archive' | grep -iE 'error|fail|empty' | cut -c1-300 | head -4 | sed "s/^/RECORD T2 postgres $c: /"
done
kc -n $TN get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -8 | cut -c1-300 | sed 's/^/RECORD T2 warning event: /'
FC=$(tsql keycloak-db-restored "select failed_count from pg_stat_archiver"); FM=$(tsql $DB "select failed_count from pg_stat_archiver")
ERRL=$(for c in keycloak-db-restored $DB; do kc -n $TN logs $c-1 -c plugin-barman-cloud --since-time="$(date -u -d @$PT +%Y-%m-%dT%H:%M:%SZ)" 2>&1 | grep -ciE 'error|expected empty|not empty'; done | awk '{n+=$1} END{print n+0}')
if [ "$(tcond keycloak-db-restored)" = True ] && [ "$(tcond $DB)" = True ] && [ "$FC" = 0 ] && [ "$FM" = 0 ] && [ "${ERRL:-0}" = 0 ] && [ "$RR" = 0 ] && [ "$RM" = 0 ]; then
  echo "RECORD T2 VERDICT: SILENT. Both Clusters archive into the folder $X, nothing reported it (both ContinuousArchiving True, failed_count 0/0, no plugin error lines, both archived their WAL)"
  echo "NOTE T2 VERDICT: SILENT: two Clusters write into one folder without any message"
else
  echo "RECORD T2 VERDICT: REPORTED. ContinuousArchiving restored=$(tcond keycloak-db-restored) main=$(tcond $DB); failed_count restored=$FC main=$FM; plugin error lines=$ERRL; archived restored rc=$RR main rc=$RM"
  echo "NOTE T2 VERDICT: REPORTED: the shared folder is visible (see the lines above)"
fi
pass "[serverName] the promotion without changing serverName was measured (see the RECORD and NOTE T2 lines)"

# T3  PROMOTION OF A RESTORE THAT RAN WITHOUT recovery.archive. The restored Cluster gets the plugin only at the promotion; the new
#     schedule's immediate backup then fires on a Cluster whose instance pod has not been recreated with the plugin sidecar yet.
#     RECORDED: what that first Backup does (failed or not); ASSERTED: after ContinuousArchiving, one onDemandBackups entry completes.
NN=kc-noarch
nsql() { local c=$1; shift; kc -n $NN exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
step "T3: free memory, namespace, bucket"
kc -n $TN delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1
kc create namespace $NN >/dev/null
kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $NN apply -f - >/dev/null \
  && pass "[noarchive] credential Secret copied (values not printed)" || die "[noarchive] copy of store-creds"
s3root mb srv-s2 >/dev/null || die "[noarchive] create bucket srv-s2"
cat > "$WK/na-values.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://srv-s2/$PFX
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
YAML
hm install keycloak "$WK/keycloak" -n $NN -f "$WK/na-values.yaml" > "$WK/kc-na1.log" 2>&1 && pass "[noarchive] chart installed" || { tail -20 "$WK/kc-na1.log"; die "[noarchive] install"; }
waitfor 120 kc -n $NN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[noarchive] main Cluster Ready" || { kc -n $NN get cluster,pods; die "[noarchive] main not Ready"; }
na_done() { kc -n $NN get backup -o json | jq -e --arg c "$1" '[.items[]|select(.spec.cluster.name==$c and .spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 na_done $DB && pass "[noarchive] main base backup completed" || die "[noarchive] no main base backup"
nsql $DB "create table pitr_marker(id text primary key, at timestamptz default now())" >/dev/null
nsql $DB "insert into pitr_marker(id) values ('A')" >/dev/null
NW=$(nsql $DB "select pg_walfile_name(pg_current_wal_lsn())"); nsql $DB "select pg_switch_wal()" >/dev/null
n_arch() { local last; last=$(nsql $DB "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$NW" || "$last" == "$NW" ]]; }
waitfor 60 n_arch && pass "[noarchive] WAL holding row A archived" || die "[noarchive] WAL not archived"
python3 - "$WK/na-values.yaml" "$SRC_IMG" <<'PY'
import sys, yaml
p, img = sys.argv[1:3]
v = yaml.safe_load(open(p))
v["db"]["cloudnativepg"]["recovery"] = {"enabled": True, "clusterName": "keycloak-db-restored", "imageName": img}
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
hm upgrade keycloak "$WK/keycloak" -n $NN -f "$WK/na-values.yaml" > "$WK/kc-na2.log" 2>&1 && pass "[noarchive] helm upgrade -f: restore WITHOUT archive" || { tail -20 "$WK/kc-na2.log"; die "[noarchive] restore upgrade"; }
waitfor 180 kc -n $NN wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "[noarchive] restored Cluster Ready" || { kc -n $NN get cluster,pods; die "[noarchive] restored not Ready"; }
[ "$(kc -n $NN get scheduledbackup.postgresql.cnpg.io -o json | jq '[.items[]|select(.spec.cluster.name=="keycloak-db-restored")]|length')" = 0 ] && pass "[noarchive] no schedule for the restored Cluster without archive" || fail "[noarchive] a schedule exists for the restored Cluster without archive"
python3 - "$WK/na-values.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
v = yaml.safe_load(open(p))
cn = v["db"]["cloudnativepg"]
cn["clusterName"] = "keycloak-db-restored"
cn["imageName"] = cn["recovery"]["imageName"]
cn["recovery"]["enabled"] = False
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
hm upgrade keycloak "$WK/keycloak" -n $NN -f "$WK/na-values.yaml" > "$WK/kc-na3.log" 2>&1 && pass "[noarchive] helm upgrade -f: promoted (it was restored without archive)" || { tail -20 "$WK/kc-na3.log"; die "[noarchive] promotion upgrade"; }
SEEN=""
for i in $(seq 1 36); do
  L="ContinuousArchiving=$(kc -n $NN get cluster.postgresql.cnpg.io keycloak-db-restored -o json | jq -r '[.status.conditions[]?|select(.type=="ContinuousArchiving")|.status]|first // "none"') backups: $(kc -n $NN get backup -o json | jq -r '[.items[]|select(.spec.cluster.name=="keycloak-db-restored")|"\(.metadata.name)=\(.status.phase // "none")"]|join(" ")')"
  [ "$L" != "$SEEN" ] && { record "T3 $(date -u +%H:%M:%SZ) $L"; SEEN=$L; }
  sleep 5
done
kc -n $NN get backup -o json | jq -r '.items[]|select(.spec.cluster.name=="keycloak-db-restored")|"RECORD T3 the schedule'"'"'s first Backup \(.metadata.name): \(.status.phase) \(.status.error // "")"' | cut -c1-300
waitfor 180 kc -n $NN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/keycloak-db-restored --timeout=5s && pass "[noarchive] the promoted Cluster archives (ContinuousArchiving True)" || fail "[noarchive] the promoted Cluster does not archive"
python3 - "$WK/na-values.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
v = yaml.safe_load(open(p))
v["db"]["cloudnativepg"]["backup"]["objectStore"]["onDemandBackups"] = ["after-promotion"]
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
hm upgrade keycloak "$WK/keycloak" -n $NN -f "$WK/na-values.yaml" > "$WK/kc-na4.log" 2>&1 && pass "[noarchive] helm upgrade -f: one onDemandBackups entry" || { tail -20 "$WK/kc-na4.log"; fail "[noarchive] on-demand upgrade"; }
waitfor 36 kc -n $NN get backup keycloak-db-restored-after-promotion >/dev/null 2>&1
waitfor 36 sh -c "[ \"\$(kubectl --kubeconfig '$KCFG' -n $NN get backup keycloak-db-restored-after-promotion -o jsonpath='{.status.phase}')\" = completed ]" \
  && pass "[noarchive] the on-demand Backup after ContinuousArchiving completed (the README's recipe works)" || { kc -n $NN get backup -o wide; fail "[noarchive] the on-demand Backup did not complete"; }
echo "EVIDENCE [noarchive] backups of the promoted Cluster: $(kc -n $NN get backup -o json | jq -r '[.items[]|select(.spec.cluster.name=="keycloak-db-restored")|"\(.metadata.name)=\(.status.phase // "none")"]|join(" ")')"
kill "$PF" 2>/dev/null
echo "EVIDENCE [serverName] arm finished $(now)"
