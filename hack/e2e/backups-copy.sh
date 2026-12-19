# Sourced by hack/e2e/backups.sh (shares its helpers, variables and cleanup); not run on its own.
#
# B1  MOVE THE DESTINATION ON A LIVE CLUSTER: archiving to bucket S1 with a completed base backup, then helm upgrade changes
#     objectStore.destinationPath to bucket S2. What the operator and the plugin do is RECORDED (pod restarts, ContinuousArchiving,
#     archiver errors, where new WAL lands); only what must hold is asserted: archiving works into S2 afterwards and an on-demand
#     base backup completes in S2.
# B2  RESTORE FROM A COPY: with archiving into S2, one completed base backup (data first, backup.info last) and the WAL are copied
#     into bucket S3 and the Cluster is restored through db.cloudnativepg.recovery.source.store pointing at S3, with an S3 identity
#     that is READ-ONLY on S3 (created in RustFS through its admin API). CONTROLS: S3 copies missing the WAL, or missing
#     backup.info, must make the restore fail loudly.
# Every helm call uses an explicit values file (never --reuse-values).
# Needs: curl, python3 (venv + boto3 for hack/e2e/s3tool.py), the RustFS client rc (downloaded and checksum-verified).
RC_VERSION=${RC_VERSION:-0.1.38}
RC_SHA256_LINUX_AMD64=${RC_SHA256_LINUX_AMD64:-9741028f46f5f5a152da1e3257980e9c7be2714c21b5b14a8bb5ac7d93f882e9}
BOTO3_VERSION=${BOTO3_VERSION:-1.43.127}
MN=kc-move
record() { echo "RECORD $*"; }

step "move / copy arms: tools and a port-forward to RustFS"
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || die "move/copy arms: the pinned rc binary is linux-amd64 only (this is $(uname -sm))"
mkdir -p "$WK/rc"
curl -fsSL -o "$WK/rc.tgz" "https://github.com/rustfs/cli/releases/download/v$RC_VERSION/rustfs-cli-linux-amd64-v$RC_VERSION.tar.gz" || die "download rc $RC_VERSION"
echo "$RC_SHA256_LINUX_AMD64  $WK/rc.tgz" | sha256sum -c - >/dev/null || die "rc $RC_VERSION checksum mismatch"
tar -xzf "$WK/rc.tgz" -C "$WK/rc" && [ -x "$WK/rc/rc" ] || die "rc archive has no rc binary"
# the Object Lock arm (backups.sh) may already have made the venv with boto3
{ [ -x "$WK/venv/bin/python" ] && "$WK/venv/bin/python" -c 'import boto3' 2>/dev/null; } || { python3 -m venv "$WK/venv" && "$WK/venv/bin/pip" install --quiet "boto3==$BOTO3_VERSION"; } || die "boto3 install"
pass "rc $RC_VERSION (sha256 verified) and boto3 ready"
kc -n "$NS" port-forward svc/rustfs 19000:9000 > "$WK/pf.log" 2>&1 &
PF=$!
waitfor 12 curl -s -o /dev/null http://127.0.0.1:19000/ && pass "port-forward to RustFS" || { cat "$WK/pf.log"; die "port-forward to RustFS"; }
ROOT_AK=$(kc -n "$NS" get secret store-creds -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)
ROOT_SK=$(kc -n "$NS" get secret store-creds -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)
export RC_HOST_root="http://$ROOT_AK:$ROOT_SK@127.0.0.1:19000"
# s3 <ak> <sk> args...: s3tool as the given identity (credentials stay in the environment of one process)
s3() { local ak=$1 sk=$2; shift 2; S3_ENDPOINT=http://127.0.0.1:19000 S3_AK=$ak S3_SK=$sk "$WK/venv/bin/python" "$ROOT/hack/e2e/s3tool.py" "$@"; }
s3root() { s3 "$ROOT_AK" "$ROOT_SK" "$@"; }
PFX=keycloak            # the path part of every destinationPath; the server folder below it is $DB

step "move / copy arms: free memory, the namespace and the first values file"
for ns in kc-existing kc-lock; do kc -n $ns delete cluster.postgresql.cnpg.io --all --wait=true --timeout=300s >/dev/null 2>&1; done
kc create namespace $MN >/dev/null
kc -n "$NS" get secret store-creds -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $MN apply -f - >/dev/null \
  && pass "[move] credential Secret copied (values not printed)" || die "[move] copy of store-creds"
for b in move-s1 move-s2 move-s3 move-s4 move-s5; do s3root mb $b >/dev/null || die "[move] create bucket $b"; done
pass "[move] buckets move-s1 .. move-s5 created (S1 archive, S2 the new destination, S3 the restore copy, S4/S5 the controls)"
# values <destination-bucket>: a COMPLETE explicit values file (every helm call here passes one with -f)
values() {
  local dest=$1
  cat > "$WK/move-values.yaml" <<YAML
keycloak:
  ingress:
    enabled: false
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://$dest/$PFX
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
}
# add_on_demand: the on-demand base backup entry, kept in every later values file so a later upgrade does not drop its intent
add_on_demand() {
  python3 - "$WK/move-values.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
v = yaml.safe_load(open(p))
v["db"]["cloudnativepg"]["backup"]["objectStore"]["onDemandBackups"] = ["after-move"]
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
}
msql() { local c=$1; shift; kc -n $MN exec "$c-1" -c postgres -- psql -U postgres -d keycloak -v ON_ERROR_STOP=1 -At -c "$1"; }
mrows() { msql "$1" "select coalesce(string_agg(id, ',' order by id),'') from pitr_marker"; }
pod_state() { kc -n $MN get pod $DB-1 -o json 2>/dev/null | jq -r '"uid=\(.metadata.uid) restarts=\([.status.containerStatuses[]?.restartCount]|add) containers=\([.spec.containers[].name]|join(","))"'; }
arch_cond() { kc -n $MN get cluster.postgresql.cnpg.io $DB -o json | jq -r '[.status.conditions[]?|select(.type=="ContinuousArchiving")|.status]|first // "none"'; }
arch_stat() { msql $DB "select row_to_json(a)::text from pg_stat_archiver a" 2>&1; }
n_wal() { s3root ls "$1" "$PFX/$DB/wals/" | wc -l | tr -d ' '; }
m_archived() { local w=$1 last; last=$(msql $DB "select coalesce(last_archived_wal,'') from pg_stat_archiver"); [[ "$last" > "$w" || "$last" == "$w" ]]; }
switch_and_wait() { # insert nothing; force a WAL switch and wait until it is archived
  local w; w=$(msql $DB "select pg_walfile_name(pg_current_wal_lsn())"); msql $DB "select pg_switch_wal()" >/dev/null
  waitfor 60 m_archived "$w"
}

step "B1: install archiving to S1, a completed base backup, rows"
values move-s1
hm install keycloak "$WK/keycloak" -n $MN -f "$WK/move-values.yaml" > "$WK/kc-mv1.log" 2>&1 && pass "[move] chart installed, archiving to S1 (-f values file)" || { tail -20 "$WK/kc-mv1.log"; die "[move] install"; }
waitfor 120 kc -n $MN wait --for=condition=Ready cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[move] CNPG cluster Ready" || { kc -n $MN get cluster,pods; die "[move] cluster not Ready"; }
waitfor 60 kc -n $MN wait --for=condition=ContinuousArchiving cluster.postgresql.cnpg.io/$DB --timeout=5s && pass "[move] ContinuousArchiving True (S1)" || die "[move] not archiving"
mv_backup_done() { kc -n $MN get backup -o json | jq -e '[.items[]|select(.spec.method=="plugin" and .status.phase=="completed")]|length>0'; }
waitfor 120 mv_backup_done && pass "[move] base backup completed in S1" || { kc -n $MN get backup -o wide; die "[move] no completed base backup in S1"; }
msql $DB "create table pitr_marker(id text primary key, at timestamptz default now())" >/dev/null
msql $DB "insert into pitr_marker(id) values ('A')" >/dev/null
switch_and_wait && pass "[move] WAL holding row A archived to S1" || die "[move] WAL not archived to S1"
S1_WAL=$(n_wal move-s1); S1_BASE=$(s3root ls move-s1 "$PFX/$DB/base/" | wc -l | tr -d ' ')
record "B1 before: S1 wal objects=$S1_WAL base objects=$S1_BASE; S2 wal objects=$(n_wal move-s2); pod $(pod_state); ContinuousArchiving=$(arch_cond); archiver $(arch_stat)"
POD_BEFORE=$(pod_state)
PM_BEFORE=$(msql $DB "select pg_postmaster_start_time()")
record "B1 postmaster start time before: $PM_BEFORE"
record "B1 before: ObjectStore destinationPath=$(kc -n $MN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.spec.configuration.destinationPath}')"

step "B1: helm upgrade -f: destinationPath S1 -> S2 (S2 exists and is empty)"
values move-s2
UP_TS=$(now)
hm upgrade keycloak "$WK/keycloak" -n $MN -f "$WK/move-values.yaml" > "$WK/kc-mv2.log" 2>&1 && pass "[move] helm upgrade -f: destinationPath is now S2" || { tail -20 "$WK/kc-mv2.log"; die "[move] upgrade"; }
record "B1 ObjectStore destinationPath after the upgrade: $(kc -n $MN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.spec.configuration.destinationPath}')"
SEEN=""
for i in $(seq 1 24); do
  L="pod $(pod_state) ContinuousArchiving=$(arch_cond)"
  [ "$L" != "$SEEN" ] && { record "B1 $(date -u +%H:%M:%SZ) $L"; SEEN=$L; }
  sleep 5
done
record "B1 pod before: $POD_BEFORE"
record "B1 pod after:  $(pod_state)"
uid_of() { echo "$1" | sed 's/^uid=\([^ ]*\) .*/\1/'; }
[ "$(uid_of "$POD_BEFORE")" = "$(uid_of "$(pod_state)")" ] && record "B1 the instance pod uid is UNCHANGED across the destination move (the pod was not recreated)" || record "B1 the instance pod uid CHANGED across the destination move (the pod was recreated)"
PM_AFTER=$(msql $DB "select pg_postmaster_start_time()")
record "B1 postmaster start time after: $PM_AFTER ($([ "$PM_BEFORE" = "$PM_AFTER" ] && echo UNCHANGED || echo CHANGED)); postgres container restartCount after: $(kc -n $MN get pod $DB-1 -o jsonpath='{.status.containerStatuses[?(@.name=="postgres")].restartCount}'); pod containers incl. sidecar init: $(kc -n $MN get pod $DB-1 -o json | jq -c '[(.status.initContainerStatuses[]?|{n:.name,r:.restartCount}),(.status.containerStatuses[]?|{n:.name,r:.restartCount})]')"
msql $DB "insert into pitr_marker(id) values ('B')" >/dev/null
W2=$(msql $DB "select pg_walfile_name(pg_current_wal_lsn())"); msql $DB "select pg_switch_wal()" >/dev/null
waitfor 60 m_archived "$W2"; ARCH_RC=$?
record "B1 archiver after the move: $(arch_stat)"
record "B1 S1 wal objects now=$(n_wal move-s1) (was $S1_WAL); S2 wal objects now=$(n_wal move-s2)"
record "B1 plugin sidecar log lines mentioning error/empty/check since the upgrade ($UP_TS): $(kc -n $MN logs $DB-1 -c plugin-barman-cloud --since-time=$UP_TS 2>&1 | grep -ciE 'error|expected empty|check' || true)"
kc -n $MN logs $DB-1 -c plugin-barman-cloud --since-time=$UP_TS 2>&1 | grep -iE 'error|expected empty|check' | cut -c1-300 | head -8 | sed 's/^/RECORD B1 sidecar: /'
[ "$ARCH_RC" = 0 ] && [ "$(n_wal move-s2)" -gt 0 ] && pass "[move] archiving works into S2 after the move (the WAL holding row B is archived; S2 holds WAL)" || fail "[move] no WAL in S2 after the move (archived rc=$ARCH_RC)"
[ "$(arch_cond)" = True ] && pass "[move] ContinuousArchiving True after the move" || fail "[move] ContinuousArchiving is $(arch_cond) after the move"
kc -n $MN get cluster.postgresql.cnpg.io $DB -o json | jq -c '[.status.conditions[]?|{type,status,reason}]' | sed 's/^/RECORD B1 cluster conditions: /'

step "B1: on-demand base backup into S2, the recovery window"
values move-s2
add_on_demand
hm upgrade keycloak "$WK/keycloak" -n $MN -f "$WK/move-values.yaml" > "$WK/kc-mv3.log" 2>&1 && pass "[move] helm upgrade -f: onDemandBackups=[after-move]" || { tail -20 "$WK/kc-mv3.log"; die "[move] on-demand upgrade"; }
OD=$DB-after-move
mv_od_done() { [ "$(kc -n $MN get backup $OD -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitfor 120 mv_od_done && pass "[move] on-demand Backup $OD completed" || { kc -n $MN get backup $OD -o yaml | tail -30; fail "[move] on-demand backup not completed"; }
BID=$(kc -n $MN get backup $OD -o jsonpath='{.status.backupId}')
record "B1 on-demand backup id=$BID"
wal_overlap() { # RECORD the WAL-like object names in S1 and S2 and every name present in both, with byte-identity of the overlap
  local tag=$1
  s3root lsetag move-s1 "$PFX/$DB/wals/" | awk -F'\t' '{n=$1; sub(".*/","",n); print n"\t"$2"\t"$3}' | sort > "$WK/w1.txt"
  s3root lsetag move-s2 "$PFX/$DB/wals/" | awk -F'\t' '{n=$1; sub(".*/","",n); print n"\t"$2"\t"$3}' | sort > "$WK/w2.txt"
  record "B1 $tag S1 WAL objects ($(wc -l < "$WK/w1.txt" | tr -d ' ')): $(cut -f1 "$WK/w1.txt" | tr '\n' ' ')"
  record "B1 $tag S2 WAL objects ($(wc -l < "$WK/w2.txt" | tr -d ' ')): $(cut -f1 "$WK/w2.txt" | tr '\n' ' ')"
  record "B1 $tag last segment name in S1: $(cut -f1 "$WK/w1.txt" | grep -vE 'history|partial' | sed 's/\..*//' | sort | tail -1); first in S2: $(cut -f1 "$WK/w2.txt" | grep -vE 'history|partial' | sed 's/\..*//' | sort | head -1)"
  record "B1 $tag .history/.partial names: S1=[$(cut -f1 "$WK/w1.txt" | grep -E 'history|partial' | tr '\n' ' ')] S2=[$(cut -f1 "$WK/w2.txt" | grep -E 'history|partial' | tr '\n' ' ')]"
  local ov; ov=$(join -t "$(printf '\t')" <(cut -f1 "$WK/w1.txt") <(cut -f1 "$WK/w2.txt") | tr '\n' ' ')
  record "B1 $tag names present in BOTH buckets: [${ov:-none}]"
  for n in $ov; do
    record "B1 $tag overlap $n: S1 $(grep "^$n	" "$WK/w1.txt" | cut -f2,3 | tr '\t' ' ') / S2 $(grep "^$n	" "$WK/w2.txt" | cut -f2,3 | tr '\t' ' ')"
  done
}
wal_overlap "after the on-demand backup"
[ -n "$BID" ] && [ "$(s3root ls move-s2 "$PFX/$DB/base/$BID/backup.info" | wc -l | tr -d ' ')" = 1 ] && pass "[move] the base backup $BID (with backup.info) is in S2" || fail "[move] backup $BID is not in S2"
record "B1 S1 base objects now=$(s3root ls move-s1 "$PFX/$DB/base/" | wc -l | tr -d ' ') (was $S1_BASE); S2 base objects=$(s3root ls move-s2 "$PFX/$DB/base/" | wc -l | tr -d ' ')"
mv_window() { kc -n $MN get objectstore.barmancloud.cnpg.io $STORE -o json | jq -e --arg s $DB '.status.serverRecoveryWindow[$s] | (.firstRecoverabilityPoint // "") != "" and (.lastSuccessfulBackupTime // "") != ""'; }
waitfor 60 mv_window && pass "[move] ObjectStore status: recovery window set after the move" || fail "[move] no recovery window in the ObjectStore status"
record "B1 ObjectStore status: $(kc -n $MN get objectstore.barmancloud.cnpg.io $STORE -o jsonpath='{.status}')"
record "B1 Cluster LastBackupSucceeded: $(kc -n $MN get cluster.postgresql.cnpg.io $DB -o json | jq -c '[.status.conditions[]?|select(.type=="LastBackupSucceeded")|{status,reason}]')"

step "B2: rows after the backup, the recovery point, the WAL archived into S2"
msql $DB "insert into pitr_marker(id) values ('C')" >/dev/null   # A,B are in the base backup; C is after it, before T, and only in the WAL
sleep 3
MT=$(msql $DB "select to_char(now() at time zone 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
sleep 3
msql $DB "insert into pitr_marker(id) values ('D')" >/dev/null
switch_and_wait && pass "[copy] WAL holding row D archived to S2" || die "[copy] WAL not archived to S2"
record "B2 recovery target T=$MT; the original has [$(mrows $DB)]"

step "B2: a read-only identity on S3 (RustFS admin API)"
RO=no
RO_AK=restore-ro-$(openssl rand -hex 4); RO_SK=$(openssl rand -hex 16)
cat > "$WK/ro-policy.json" <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"],
      "Resource": [
        "arn:aws:s3:::move-s3", "arn:aws:s3:::move-s3/*",
        "arn:aws:s3:::move-s4", "arn:aws:s3:::move-s4/*",
        "arn:aws:s3:::move-s5", "arn:aws:s3:::move-s5/*"
      ]
    }
  ]
}
JSON
RCX() { "$WK/rc/rc" "$@"; }
if RCX admin policy create root restore-ro "$WK/ro-policy.json" > "$WK/rc-policy.log" 2>&1 \
   && RCX admin user add root "$RO_AK" "$RO_SK" >> "$WK/rc-policy.log" 2>&1 \
   && RCX admin policy attach root restore-ro --user "$RO_AK" >> "$WK/rc-policy.log" 2>&1; then
  RO=yes
else
  record "B2 RustFS could not express the read-only identity through rc admin: $(tr '\n' ' ' < "$WK/rc-policy.log" | cut -c1-300)"
fi
if [ $RO = yes ]; then
  # the identity must really be read-only on S3 and blind on S2 (assertions: without them the "read-only" claim means nothing)
  sleep 3
  [ "$(s3 "$RO_AK" "$RO_SK" list-denied move-s3)" = ok ] && pass "[copy] the read-only identity can list S3" || { fail "[copy] the read-only identity cannot list S3"; RO=no; }
  [ "$(s3 "$RO_AK" "$RO_SK" put move-s3 probe.txt)" != ok ] && pass "[copy] control: the read-only identity cannot WRITE to S3" || { fail "[copy] control: the read-only identity wrote to S3"; RO=no; }
  [ "$(s3 "$RO_AK" "$RO_SK" list-denied move-s2)" != ok ] && pass "[copy] control: the read-only identity cannot read S2" || fail "[copy] control: the read-only identity can list S2"
fi
if [ $RO = yes ]; then
  kc -n $MN create secret generic copy-creds --from-literal=ACCESS_KEY_ID="$RO_AK" --from-literal=ACCESS_SECRET_KEY="$RO_SK" >/dev/null && pass "[copy] Secret copy-creds holds the READ-ONLY identity"
else
  kc -n $MN get secret store-creds -o json | jq '.metadata.name="copy-creds"|del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.namespace,.metadata.ownerReferences,.metadata.managedFields)' | kc -n $MN apply -f - >/dev/null
  record "B2 FALLBACK: the restore uses the root identity on S3 (no read-only identity could be made in RustFS)"
fi
unset RO_SK

step "B2: copy the completed backup (data first, backup.info last) and the WAL from S2 to S3"
s3root copy-backup move-s2 move-s3 "$PFX/$DB" "$BID" | sed 's/^/EVIDENCE [copy] /'
s3root copy-wals move-s2 move-s3 "$PFX/$DB" | sed 's/^/EVIDENCE [copy] /'
[ "$(s3root ls move-s2 "$PFX/$DB/wals/" | sha256sum)" = "$(s3root ls move-s3 "$PFX/$DB/wals/" | sha256sum)" ] && pass "[copy] S3 holds the same WAL objects (keys and sizes) as S2" || fail "[copy] WAL objects differ between S2 and S3"
[ "$(s3root ls move-s2 "$PFX/$DB/base/$BID/" | sha256sum)" = "$(s3root ls move-s3 "$PFX/$DB/base/$BID/" | sha256sum)" ] && pass "[copy] S3 holds the same objects of backup $BID as S2" || fail "[copy] backup objects differ between S2 and S3"
S3_BEFORE=$(s3root ls move-s3 "" | sha256sum)

step "B2: restore THROUGH VALUES from S3 (recovery.source.store), PITR to T"
IMG2=$(kc -n $MN get cluster.postgresql.cnpg.io $DB -o jsonpath='{.status.image}')
restore_values() { # <store bucket> <cluster name>
  values move-s2
  add_on_demand
  python3 - "$WK/move-values.yaml" "$1" "$2" "$IMG2" "$MT" "$PFX" "$NS" <<'PY'
import sys, yaml
p, bucket, name, img, t, pfx, ns = sys.argv[1:8]
v = yaml.safe_load(open(p))
cn = v["db"]["cloudnativepg"]
cn["recovery"] = {
    "enabled": True, "clusterName": name, "imageName": img, "target": {"time": t},
    "source": {"store": {
        "enabled": True, "destinationPath": f"s3://{bucket}/{pfx}", "endpointURL": f"http://rustfs.{ns}.svc:9000",
        "sidecar": {"checksumsWhenRequired": True},
        "s3": {"accessKeyId": {"name": "copy-creds", "key": "ACCESS_KEY_ID"}, "secretAccessKey": {"name": "copy-creds", "key": "ACCESS_SECRET_KEY"}},
    }},
}
yaml.safe_dump(v, open(p, "w"), default_flow_style=False)
PY
}
restore_values move-s3 keycloak-db-copy
hm upgrade keycloak "$WK/keycloak" -n $MN -f "$WK/move-values.yaml" > "$WK/kc-mv4.log" 2>&1 && pass "[copy] helm upgrade -f: recovery.source.store -> S3, target T" || { tail -20 "$WK/kc-mv4.log"; die "[copy] recovery upgrade"; }
RS=$DB-recovery-source
kc -n $MN get objectstore.barmancloud.cnpg.io $RS >/dev/null 2>&1 && pass "[copy] ObjectStore $RS rendered" || die "[copy] ObjectStore $RS missing"
[ -z "$(kc -n $MN get objectstore.barmancloud.cnpg.io $RS -o jsonpath='{.spec.retentionPolicy}')" ] && pass "[copy] the recovery-only ObjectStore has no retentionPolicy" || fail "[copy] the recovery-only ObjectStore has a retentionPolicy"
[ "$(kc -n $MN get objectstore.barmancloud.cnpg.io $RS -o jsonpath='{.spec.configuration.s3Credentials.accessKeyId.name}')" = copy-creds ] && pass "[copy] the recovery-only ObjectStore uses Secret copy-creds ($([ $RO = yes ] && echo read-only || echo FALLBACK root))" || fail "[copy] wrong credentials Secret on the recovery-only ObjectStore"
[ "$(kc -n $MN get cluster.postgresql.cnpg.io keycloak-db-copy -o jsonpath='{.spec.externalClusters[0].plugin.parameters.barmanObjectName}')" = "$RS" ] && pass "[copy] the recovery Cluster reads from $RS" || fail "[copy] the recovery Cluster does not read from $RS"
[ -z "$(kc -n $MN get cluster.postgresql.cnpg.io keycloak-db-copy -o jsonpath='{.spec.plugins}')" ] && pass "[copy] the recovery Cluster has no spec.plugins (it does not archive)" || fail "[copy] the recovery Cluster archives"
waitfor 180 kc -n $MN wait --for=condition=Ready cluster.postgresql.cnpg.io/keycloak-db-copy --timeout=5s && pass "[copy] recovery Cluster from the S3 copy Ready" || { kc -n $MN get cluster,pods; kc -n cnpg-system logs deploy/plugin-barman-cloud --tail=40 2>&1 | cut -c1-300; die "[copy] recovery Cluster not Ready"; }
R=$(mrows keycloak-db-copy); echo "EVIDENCE [copy] rows restored from the copy (target $MT): [$R]"
[ "$R" = "A,B,C" ] && pass "[copy] PITR from the copy: A,B,C (before T) present, D (after T) ABSENT" || fail "[copy] rows are [$R], expected [A,B,C]"
R=$(mrows $DB); [ "$R" = "A,B,C,D" ] && pass "[copy] the original cluster still has A,B,C,D" || fail "[copy] original rows are [$R]"
[ "$(s3root ls move-s3 "" | sha256sum)" = "$S3_BEFORE" ] && pass "[copy] nothing was written to S3 by the restore (listing unchanged)" || fail "[copy] the S3 listing changed during the restore"
[ "$(s3root ls move-s2 "$PFX/$DB/wals/" | sha256sum)" = "$(s3root ls move-s3 "$PFX/$DB/wals/" | sha256sum)" ] || record "B2 note: S2 has archived more WAL since the copy (the original keeps running), S3 is a point-in-time copy"

step "B2 controls: a copy missing the WAL, a copy missing backup.info: the restore must fail loudly"
kc -n $MN delete cluster.postgresql.cnpg.io keycloak-db-copy --wait=true --timeout=300s >/dev/null 2>&1   # free memory; the explicit delete the README names
# S4: the completed backup with its backup.info, NO WAL
s3root copy-backup move-s2 move-s4 "$PFX/$DB" "$BID" | sed 's/^/EVIDENCE [control] S4 /'
# S5: the WAL and the backup data, but NO backup.info
s3root copy-backup move-s2 move-s5 "$PFX/$DB" "$BID" --no-info | sed 's/^/EVIDENCE [control] S5 /'
s3root copy-wals move-s2 move-s5 "$PFX/$DB" | sed 's/^/EVIDENCE [control] S5 /'
s3root ls move-s5 "$PFX/$DB/base/$BID/backup.info" | grep -q . && fail "[control] S5 holds backup.info (the control is not what it says)" || pass "[control] S5 has no backup.info, S4 has no WAL"
[ "$(s3root ls move-s4 "$PFX/$DB/wals/" | wc -l | tr -d ' ')" = 0 ] || fail "[control] S4 holds WAL"

ctl() { # <bucket> <cluster> <pattern the failure must show>
  local b=$1 name=$2 pat=$3
  restore_values "$b" "$name"
  CTL_TS=$(now)
  hm upgrade keycloak "$WK/keycloak" -n $MN -f "$WK/move-values.yaml" > "$WK/kc-ctl.log" 2>&1 || { tail -20 "$WK/kc-ctl.log"; fail "[control] upgrade for $name"; return; }
  if waitfor 20 kc -n $MN wait --for=condition=Ready cluster.postgresql.cnpg.io/$name --timeout=5s; then
    fail "[control] $name became Ready from a copy that cannot be restored from (rows [$(mrows $name)])"
  else
    pass "[control] $name did NOT become Ready (the restore from an incomplete copy refuses)"
  fi
  # the restore job's pod is retried with a back-off: poll the logs (current and previous attempt) until the failure text shows
  local logs i
  for i in 1 2 3 4 5 6 7 8; do
    logs=$( { kc -n $MN logs -l "cnpg.io/cluster=$name" --all-containers --tail=300 2>&1; kc -n $MN logs -l "cnpg.io/cluster=$name" --all-containers --previous --tail=300 2>&1
              kc -n cnpg-system logs deploy/plugin-barman-cloud --since-time="$CTL_TS" 2>&1; } | cut -c1-400)
    grep -qiE "$pat" <<<"$logs" && break
    sleep 15
  done
  grep -iE "$pat" <<<"$logs" | head -3 | sed "s/^/RECORD control $name failure: /"
  if grep -qiE "$pat" <<<"$logs"; then pass "[control] $name: the failure names the cause ($pat)"
  else fail "[control] $name: no log line matches '$pat'"; grep -v '^$' <<<"$logs" | tail -25 | sed "s/^/RECORD control $name log tail: /"; fi
  kc -n $MN get pods -l "cnpg.io/cluster=$name" --no-headers 2>&1 | sed "s/^/RECORD control $name pods: /"
  kc -n $MN delete cluster.postgresql.cnpg.io $name --wait=true --timeout=300s >/dev/null 2>&1
}
ctl move-s4 keycloak-db-nowal 'first needed WAL'
ctl move-s5 keycloak-db-noinfo 'no target backup found'

kill "$PF" 2>/dev/null
echo "EVIDENCE [move/copy] arms finished $(now)"
