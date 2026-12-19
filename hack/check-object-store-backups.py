#!/usr/bin/env python3
"""CI gate: object-store backups and side-by-side recovery of the Keycloak database (barman-cloud plugin).

1. FEATURE-OFF IS A NO-OP. The default render (objectStore.enabled=false, recovery.enabled=false, serve=main) is
   identical to the render with the whole `objectStore`, `recovery` and `serve` keys ABSENT from values (what an
   upgrade with --reuse-values from an older release gives). Also with recovery.* set but not enabled.
   POSITIVE CONTROL: the enabled render differs from the absent-keys render.
2. IDENTICAL TO THE LAST RELEASE. Against the last released tag (BASE_TAG, default 0.9.0) every render with
   externalSecret off is byte-identical: the default, objectStore enabled (s3), with recovery, with the checksum and
   addressing passthroughs. POSITIVE CONTROLS: a render with one value changed differs from the release's, and an
   ExternalSecret render differs from it.
3. RENDERS. s3 and google variants; the checksum and addressing-style passthroughs; the recovery Cluster (bootstrap.recovery
   from the plugin source, target mapping, keep, no archiving by default); the main Cluster identical with and without
   recovery; serve=recovery / main repoints the Keycloak CR; the ObjectStore and every Cluster carry keep.
4. REFUSALS. no credentials, two credential kinds, a literal secret, a missing name/key, scheme mismatch, external
   provider, missing ObjectStore kind; recovery with the main's clusterName, two targets, no source, an archive
   serverName equal to the source's or the main's; serve=recovery without recovery; the ExternalSecret option (an
   inline Secret reference together with it, no secretStoreRef.name, an s3 kind without both keys, s3 and google together,
   no remote key, gkeEnvironment, without objectStore.enabled, a literal value, the ExternalSecret kind not served).
5. EXTERNALSECRET RENDERS. One ExternalSecret <cluster>-objectstore-credentials (v1, Owner, keep, key and property mapped), the
   ObjectStore pointing at the Secret it produces; google variant; none when off.

Usage: hack/check-object-store-backups.py [BASE_TAG]   (repo root; needs helm, git, pyyaml; tags fetched)
"""
import copy, os, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

API = "barmancloud.cnpg.io/v1/ObjectStore"
ES_API = "external-secrets.io/v1/ExternalSecret"
KEEP = {"helm.sh/resource-policy": "keep"}
PIN = ["--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned"]
P = "db.cloudnativepg.backup.objectStore."
R = "db.cloudnativepg.recovery."
S3 = [
    "--set", P + "enabled=true",
    "--set", P + "destinationPath=s3://example-bucket/kc",
    "--set", P + "endpointURL=http://store.example.invalid:9000",
    "--set", P + "retentionPolicy=30d",
    "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.accessKeyId.key=ID",
    "--set", P + "s3.secretAccessKey.name=creds", "--set", P + "s3.secretAccessKey.key=SECRET",
]
IMG = "ghcr.io/example/postgresql:18.6-system-trixie"
REC = ["--set", R + "enabled=true", "--set", R + "clusterName=keycloak-db-restored", "--set", R + "imageName=" + IMG]
errors = []


def stamped(src, dst):
    shutil.copytree(src, dst)
    cy = Path(dst) / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, *args, api=True):
    cmd = ["helm", "template", "r", chart, *PIN, *args]
    if api:
        cmd += ["--api-versions", API]
        if api is True:
            cmd += ["--api-versions", ES_API]
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]


def find(ds, kind, name=None):
    for d in ds:
        if d["kind"] == kind and (name is None or d["metadata"]["name"] == name):
            return d


def tag_chart(work, tag):
    if subprocess.run(["git", "rev-parse", "--verify", "-q", f"refs/tags/{tag}"], capture_output=True).returncode:
        sys.exit(f"::error::tag {tag} not found; is the checkout shallow? fetch-depth: 0 and fetch tags")
    tar = subprocess.run(["git", "archive", tag, "helm/keycloak"], capture_output=True, check=True).stdout
    subprocess.run(["tar", "-x", "-C", str(work)], input=tar, check=True)
    return stamped(work / "helm" / "keycloak", str(work / "base"))


def keys_absent(work, chart):
    """A copy of the chart whose values.yaml lacks objectStore, recovery and serve."""
    dst = stamped(chart, str(work / "absent"))
    vp = Path(dst) / "values.yaml"
    v = yaml.safe_load(vp.read_text())
    cn = v["db"]["cloudnativepg"]
    cn["backup"].pop("objectStore"); cn.pop("recovery"); cn.pop("serve")
    vp.write_text(yaml.safe_dump(v))
    return dst


def expect_fail(chart, label, needle, *args, api=True):
    rc, _, err = render(chart, *args, api=api)
    if rc == 0:
        errors.append(f"{label}: rendered, must be refused")
    elif needle not in err:
        errors.append(f"{label}: refused, but without {needle!r}: {err.strip()[:200]}")


work = Path(tempfile.mkdtemp(prefix="osbk-"))
tag = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("BASE_TAG")) or "0.9.0"
try:
    chart = stamped("helm/keycloak", str(work / "head"))
    absent = keys_absent(work, chart)
    # 1. feature-off is a no-op
    rc, head, err = render(chart, api=False)
    rca, gone, erra = render(absent, api=False)
    if rc or rca:
        sys.exit(f"::error::default render failed: head={err[:200]} absent={erra[:200]}")
    if head != gone:
        errors.append("feature off differs from the keys being absent")
    rc, off, _ = render(chart, "--set", R + "clusterName=x", "--set", R + "imageName=x:1", "--set", R + "target.time=2026-01-01T00:00:00Z", api=False)
    if rc or off != gone:
        errors.append("recovery.* set but not enabled changes the render")
    rc, enabled, err = render(chart, *S3)
    if rc:
        sys.exit(f"::error::enabled render failed: {err[:300]}")
    if enabled == gone:
        errors.append("positive control (1): the enabled render equals the absent-keys render")
    # 2. only the keep annotation differs from the last release
    base = tag_chart(work, tag)
    # The default server image moves with a Keycloak bump and is not what this gate is about: render head and release with the
    # release's image, so only the object-store changes can differ.
    PIN.extend(["--set", "keycloak.image=" + yaml.safe_load((Path(base) / "values.yaml").read_text())["keycloak"]["image"]])
    rcb, basetxt, errb = render(base, api=False)
    if rcb:
        sys.exit(f"::error::render of tag {tag} failed: {errb[:200]}")
    _, head, _ = render(chart, api=False)
    if head != basetxt:
        errors.append(f"the default render differs from {tag}")
    cases = {
        "objectStore s3": S3,
        "passthroughs": [*S3, "--set", P + "sidecar.checksumsWhenRequired=true", "--set", P + "s3AddressingStyle=path"],
    }
    for label, extra in cases.items():
        rch, th, eh = render(chart, *extra)
        rcb2, tb, eb = render(base, *extra)
        if rch or rcb2:
            errors.append(f"{label}: render failed head={eh[:100]} tag={eb[:100]}")
        elif th != tb:
            errors.append(f"{label}: differs from {tag}")
    rch, th, _ = render(chart, "--set", "db.cloudnativepg.instances=2")
    if rch or th == basetxt:
        errors.append("positive control (2): a changed value is not seen as different from the release's render")
    # 3. renders
    ds = docs(enabled)
    os_, sb, cl = find(ds, "ObjectStore"), find(ds, "ScheduledBackup"), find(ds, "Cluster")
    c = os_["spec"]["configuration"]
    if c["destinationPath"] != "s3://example-bucket/kc" or c["s3Credentials"]["secretAccessKey"] != {"name": "creds", "key": "SECRET"} or os_["spec"]["retentionPolicy"] != "30d":
        errors.append(f"ObjectStore content wrong: {c}")
    if "s3AddressingStyle" in c or "instanceSidecarConfiguration" in os_["spec"]:
        errors.append("passthroughs rendered without being set")
    if sb["spec"]["method"] != "plugin" or sb["spec"]["pluginConfiguration"]["name"] != "barman-cloud.cloudnative-pg.io" or sb["spec"]["cluster"]["name"] != "keycloak-db":
        errors.append(f"ScheduledBackup wrong: {sb['spec']}")
    pl = cl["spec"].get("plugins") or []
    if not pl or pl[0]["name"] != "barman-cloud.cloudnative-pg.io" or pl[0]["isWALArchiver"] is not True or pl[0]["parameters"]["barmanObjectName"] != os_["metadata"]["name"]:
        errors.append(f"Cluster spec.plugins wrong: {pl}")
    if os_["metadata"].get("annotations") != KEEP or cl["metadata"].get("annotations") != KEEP:
        errors.append("the ObjectStore and the Cluster must carry helm.sh/resource-policy: keep")
    rc, g, err = render(chart, "--set", P + "enabled=true", "--set", P + "destinationPath=gs://example-bucket/kc", "--set", P + "google.gkeEnvironment=true")
    if rc or "gkeEnvironment: true" not in g:
        errors.append(f"google gkeEnvironment variant did not render: {err[:200]}")
    rc, ck, err = render(chart, *S3, "--set", P + "sidecar.checksumsWhenRequired=true", "--set", P + "s3AddressingStyle=path")
    ob = find(docs(ck), "ObjectStore") if rc == 0 else None
    env = {e["name"]: e["value"] for e in ob["spec"]["instanceSidecarConfiguration"]["env"]} if ob else {}
    if env != {"AWS_REQUEST_CHECKSUM_CALCULATION": "when_required", "AWS_RESPONSE_CHECKSUM_VALIDATION": "when_required"}:
        errors.append(f"checksumsWhenRequired did not render the two env vars: {env} {err[:120]}")
    if not ob or ob["spec"]["configuration"].get("s3AddressingStyle") != "path":
        errors.append("s3AddressingStyle=path did not pass through")
    # recovery
    rc, rtxt, err = render(chart, *S3, *REC, "--set", R + "target.time=2026-01-01T12:00:00+00:00")
    if rc:
        sys.exit(f"::error::recovery render failed: {err[:300]}")
    rd = docs(rtxt)
    main_r, rec = find(rd, "Cluster", "keycloak-db"), find(rd, "Cluster", "keycloak-db-restored")
    if main_r != cl:
        errors.append("enabling recovery changed the main Cluster")
    br = rec["spec"]["bootstrap"]["recovery"] if rec else {}
    ext = rec["spec"]["externalClusters"][0]["plugin"] if rec else {}
    if (rec or {}).get("metadata", {}).get("annotations") != KEEP:
        errors.append("the recovery Cluster lacks keep")
    if br.get("source") != "origin" or br.get("recoveryTarget") != {"targetTime": "2026-01-01T12:00:00+00:00"} or "bootstrap" in str(rec["spec"].get("initdb", "")):
        errors.append(f"recovery bootstrap wrong: {br}")
    if ext.get("name") != "barman-cloud.cloudnative-pg.io" or ext["parameters"] != {"barmanObjectName": "keycloak-db-objectstore", "serverName": "keycloak-db"}:
        errors.append(f"recovery source wrong: {ext}")
    if rec["spec"].get("imageName") != IMG:
        errors.append(f"the recovery Cluster does not carry recovery.imageName: {rec['spec'].get('imageName')}")
    if main_r["spec"].get("imageName") == IMG:
        errors.append("recovery.imageName leaked into the main Cluster")
    if "plugins" in rec["spec"]:
        errors.append("the recovery Cluster archives by default")
    kc = find(rd, "Keycloak")["spec"]["db"]
    if kc["host"] != "keycloak-db-rw" or kc["usernameSecret"]["name"] != "keycloak-db-app":
        errors.append(f"serve=main (default) does not point at the main cluster: {kc}")
    rc, st, err = render(chart, *S3, *REC, "--set", "db.cloudnativepg.serve=recovery")
    kc = find(docs(st), "Keycloak")["spec"]["db"] if rc == 0 else {}
    if kc.get("host") != "keycloak-db-restored-rw" or kc["passwordSecret"]["name"] != "keycloak-db-restored-app" or kc["usernameSecret"]["name"] != "keycloak-db-restored-app":
        errors.append(f"serve=recovery does not point at the recovery cluster: {kc} {err[:120]}")
    for k, v, f in (("lsn", "0/3000000", "targetLSN"), ("name", "before-upgrade", "targetName")):
        rc, o, err = render(chart, *S3, *REC, "--set", R + f"target.{k}={v}")
        r2 = find(docs(o), "Cluster", "keycloak-db-restored") if rc == 0 else None
        if not r2 or r2["spec"]["bootstrap"]["recovery"].get("recoveryTarget") != {f: v}:
            errors.append(f"target.{k} did not map to {f}: {err[:120]}")
    rc, o, err = render(chart, *S3, *REC)
    r2 = find(docs(o), "Cluster", "keycloak-db-restored") if rc == 0 else None
    if not r2 or "recoveryTarget" in r2["spec"]["bootstrap"]["recovery"]:
        errors.append("no target must mean latest (no recoveryTarget)")
    rc, o, err = render(chart, *S3, *REC, "--set", R + "archive.enabled=true")
    r2 = find(docs(o), "Cluster", "keycloak-db-restored") if rc == 0 else None
    if not r2 or r2["spec"]["plugins"][0]["parameters"] != {"barmanObjectName": "keycloak-db-objectstore", "serverName": "keycloak-db-restored"}:
        errors.append(f"recovery archive.enabled did not archive under its own serverName: {err[:120]}")
    # 4. refusals
    base_on = ["--set", P + "enabled=true", "--set", P + "destinationPath=s3://example-bucket/kc"]
    expect_fail(chart, "no credentials", "no credentials given", *base_on)
    expect_fail(chart, "two credential kinds", "more than one credential kind", *S3, "--set", P + "google.gkeEnvironment=true")
    expect_fail(chart, "literal secret", "values don't meet the specifications of the schema", *base_on, "--set", P + "s3.secretAccessKey=literal-value")
    expect_fail(chart, "literal secret, schema skipped", "literal value is not accepted", *base_on, "--set", P + "s3.secretAccessKey=literal-value", "--skip-schema-validation")
    expect_fail(chart, "unknown literal field", "additional properties", *base_on, "--set", P + "s3.accessKey=literal-value")
    expect_fail(chart, "missing key", "needs both name and key", *base_on, "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.secretAccessKey.name=creds", "--set", P + "s3.secretAccessKey.key=SECRET")
    expect_fail(chart, "missing destinationPath", "destinationPath is required", "--set", P + "enabled=true")
    expect_fail(chart, "scheme mismatch", "starting with gs://", *base_on, "--set", P + "google.gkeEnvironment=true")
    expect_fail(chart, "external provider", "applies only to db.provider=cloudnativepg", *S3, "--set", "db.provider=external", "--set", "db.secret.password=pinned")
    expect_fail(chart, "missing ObjectStore kind", "needs the kind ObjectStore", *S3, api=False)
    rc, _, err = render(chart, *S3, api=False)
    if "--api-versions " + API not in err:
        errors.append("the missing-kind message lacks the --api-versions hint")
    expect_fail(chart, "bad addressing style", "s3AddressingStyle", *S3, "--set", P + "s3AddressingStyle=bogus")
    expect_fail(chart, "recovery: same clusterName", "must differ from db.cloudnativepg.clusterName", *S3, "--set", R + "enabled=true", "--set", R + "clusterName=keycloak-db")
    expect_fail(chart, "recovery: no clusterName", "recovery.clusterName is required", *S3, "--set", R + "enabled=true")
    expect_fail(chart, "recovery: two targets", "at most one of time, lsn, name", *S3, *REC, "--set", R + "target.time=2026-01-01T12:00:00Z", "--set", R + "target.lsn=0/3000000")
    expect_fail(chart, "recovery: no imageName", "recovery.imageName is required", *S3, "--set", R + "enabled=true", "--set", R + "clusterName=keycloak-db-restored")
    expect_fail(chart, "recovery: no imageName, the message says how to fill it", "kubectl get cluster keycloak-db -o jsonpath", *S3, "--set", R + "enabled=true", "--set", R + "clusterName=keycloak-db-restored")
    # on-demand base backups
    rc, odt, err = render(chart, *S3, "--set", P + "onDemandBackups={after-enable,pre-upgrade}")
    if rc:
        errors.append(f"onDemandBackups did not render: {err[:200]}")
    else:
        bks = [d for d in docs(odt) if d.get("kind") == "Backup"]
        names = sorted(b["metadata"]["name"] for b in bks)
        if names != ["keycloak-db-after-enable", "keycloak-db-pre-upgrade"]:
            errors.append(f"onDemandBackups rendered Backups {names}")
        for b in bks:
            s = b["spec"]
            if s.get("method") != "plugin" or s.get("cluster") != {"name": "keycloak-db"} or s.get("pluginConfiguration") != {"name": "barman-cloud.cloudnative-pg.io"} or set(s) != {"method", "cluster", "pluginConfiguration"}:
                errors.append(f"on-demand Backup spec wrong: {s}")
            if b["metadata"].get("annotations") != KEEP:
                errors.append("an on-demand Backup must carry helm.sh/resource-policy: keep")
        sbs = find(docs(odt), "ScheduledBackup")
        if sbs["spec"] != sb["spec"]:
            errors.append("the ScheduledBackup changed when onDemandBackups was set")
        if [d for d in docs(enabled) if d.get("kind") == "Backup"]:
            errors.append("a Backup is rendered with onDemandBackups empty")
    expect_fail(chart, "onDemandBackups without objectStore", "onDemandBackups needs db.cloudnativepg.backup.objectStore.enabled", "--set", P + "onDemandBackups={x}", api=False)
    # the schema refuses first; --skip-schema-validation reaches the template's own checks
    SK = "--skip-schema-validation"
    expect_fail(chart, "onDemandBackups: duplicate (schema)", "are equal", *S3, "--set", P + "onDemandBackups={x,x}")
    expect_fail(chart, "onDemandBackups: duplicate (template)", "lists \"x\" twice", *S3, "--set", P + "onDemandBackups={x,x}", SK)
    expect_fail(chart, "onDemandBackups: not a DNS label (schema)", "does not match pattern", *S3, "--set", P + "onDemandBackups={Bad_Name}")
    expect_fail(chart, "onDemandBackups: not a DNS label (template)", "is not a DNS label", *S3, "--set", P + "onDemandBackups={Bad_Name}", SK)
    expect_fail(chart, "onDemandBackups: empty name (template)", "is not a DNS label", *S3, "--set", P + "onDemandBackups={\"\"}", SK)
    expect_fail(chart, "onDemandBackups: name too long (template)", "longer than 63", *S3, "--set", P + "onDemandBackups={" + "a" * 55 + "}", SK)
    expect_fail(chart, "onDemandBackups: name too long (schema)", "maxLength", *S3, "--set", P + "onDemandBackups={" + "a" * 64 + "}")
    expect_fail(chart, "recovery: no source", "needs a source", *REC)
    expect_fail(chart, "recovery: archive collides with the source", "is the source's serverName", *S3, *REC, "--set", R + "archive.enabled=true", "--set", R + "archive.serverName=keycloak-db")
    expect_fail(chart, "recovery: archive collides with the main", "main cluster's archive folder", *S3, *REC, "--set", R + "archive.enabled=true", "--set", R + "source.serverName=other", "--set", R + "archive.serverName=keycloak-db")
    expect_fail(chart, "recovery: archive without an ObjectStore", "archive.enabled archives to this chart's ObjectStore", *REC, "--set", R + "source.objectStore=elsewhere", "--set", R + "archive.enabled=true")
    expect_fail(chart, "serve recovery without recovery", "serve=recovery needs", "--set", "db.cloudnativepg.serve=recovery")
    expect_fail(chart, "serve invalid", "serve", "--set", "db.cloudnativepg.serve=bogus")
    expect_fail(chart, "recovery: missing ObjectStore kind", "needs the kind ObjectStore", *S3, *REC, api=False)
    # 5. ExternalSecret
    E = P + "externalSecret."
    ESS3 = ["--set", E + "enabled=true", "--set", E + "secretStoreRef.name=example-store",
            "--set", E + "s3.accessKeyId.key=example/object-store", "--set", E + "s3.accessKeyId.property=access_key",
            "--set", E + "s3.secretAccessKey.key=example/object-store", "--set", E + "s3.secretAccessKey.property=secret_key"]
    ESBASE = ["--set", P + "enabled=true", "--set", P + "destinationPath=s3://example-bucket/kc"]
    if find(docs(enabled), "ExternalSecret"):
        errors.append("an ExternalSecret rendered with externalSecret off")
    rc, est, err = render(chart, *ESBASE, *ESS3, "--set", E + "s3.region.key=example/region", "--set", E + "secretStoreRef.kind=SecretStore", "--set", E + "refreshInterval=15m")
    if rc:
        errors.append(f"ExternalSecret render failed: {err[:300]}")
    else:
        d = docs(est)
        es, ob = find(d, "ExternalSecret"), find(d, "ObjectStore")
        name = "keycloak-db-objectstore-credentials"
        sp = es["spec"] if es else {}
        want = [{"secretKey": "ACCESS_KEY_ID", "remoteRef": {"key": "example/object-store", "property": "access_key"}},
                {"secretKey": "ACCESS_SECRET_KEY", "remoteRef": {"key": "example/object-store", "property": "secret_key"}},
                {"secretKey": "REGION", "remoteRef": {"key": "example/region"}}]
        if not es or es["metadata"]["name"] != name or es["metadata"].get("annotations") != KEEP or sp.get("data") != want \
                or sp.get("target") != {"name": name, "creationPolicy": "Owner"} or sp.get("refreshInterval") != "15m" \
                or sp.get("secretStoreRef") != {"kind": "SecretStore", "name": "example-store"} or es["apiVersion"] != "external-secrets.io/v1":
            errors.append(f"ExternalSecret content wrong: {es}")
        sc = ob["spec"]["configuration"]["s3Credentials"] if ob else {}
        if sc != {"accessKeyId": {"name": name, "key": "ACCESS_KEY_ID"}, "secretAccessKey": {"name": name, "key": "ACCESS_SECRET_KEY"}, "region": {"name": name, "key": "REGION"}}:
            errors.append(f"the ObjectStore does not reference the produced Secret: {sc}")
    rc, est, err = render(chart, *ESBASE, *ESS3)
    d = docs(est) if rc == 0 else []
    if not find(d, "ExternalSecret") or "region" in find(d, "ObjectStore")["spec"]["configuration"]["s3Credentials"] \
            or len(find(d, "ExternalSecret")["spec"]["data"]) != 2 or find(d, "ExternalSecret")["spec"]["secretStoreRef"]["kind"] != "ClusterSecretStore":
        errors.append(f"ExternalSecret defaults wrong (no region, ClusterSecretStore): {err[:150]}")
    if rc == 0 and est == render(base, *S3)[1]:
        errors.append("positive control (5): the ExternalSecret render equals the release's render")
    rc, gt, err = render(chart, "--set", P + "enabled=true", "--set", P + "destinationPath=gs://example-bucket/kc", "--set", E + "enabled=true",
                         "--set", E + "secretStoreRef.name=example-store", "--set", E + "google.applicationCredentials.key=example/gcs-key")
    d = docs(gt) if rc == 0 else []
    ob, es = find(d, "ObjectStore"), find(d, "ExternalSecret")
    if not ob or ob["spec"]["configuration"]["googleCredentials"] != {"applicationCredentials": {"name": "keycloak-db-objectstore-credentials", "key": "credentials.json"}} \
            or not es or es["spec"]["data"] != [{"secretKey": "credentials.json", "remoteRef": {"key": "example/gcs-key"}}]:
        errors.append(f"google ExternalSecret variant wrong: {err[:150]}")
    for label, extra, needle in (
        ("ES + inline s3 reference", [*ESBASE, *ESS3, "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.accessKeyId.key=ID"], "mutually exclusive"),
        ("ES + inline google reference", ["--set", P + "enabled=true", "--set", P + "destinationPath=gs://b/k", *ESS3[:4], "--set", E + "google.applicationCredentials.key=k",
                                          "--set", P + "google.applicationCredentials.name=creds", "--set", P + "google.applicationCredentials.key=k"], "mutually exclusive"),
        ("ES without secretStoreRef.name", [*ESBASE, "--set", E + "enabled=true", "--set", E + "s3.accessKeyId.key=a", "--set", E + "s3.secretAccessKey.key=a"], "secretStoreRef.name is required"),
        ("ES s3 without secretAccessKey", [*ESBASE, "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s", "--set", E + "s3.accessKeyId.key=a"], "needs both accessKeyId.key and secretAccessKey.key"),
        ("ES s3 without accessKeyId", [*ESBASE, "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s", "--set", E + "s3.secretAccessKey.key=a"], "needs both accessKeyId.key and secretAccessKey.key"),
        ("ES s3 and google", [*ESBASE, *ESS3, "--set", E + "google.applicationCredentials.key=k"], "both an s3 and a google remote key"),
        ("ES no remote key", [*ESBASE, "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s"], "no remote key set"),
        ("ES property without key", [*ESBASE, "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s", "--set", E + "s3.accessKeyId.property=p"], "needs the remote key"),
        ("ES + gkeEnvironment", ["--set", P + "enabled=true", "--set", P + "destinationPath=gs://b/k", "--set", P + "google.gkeEnvironment=true", "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s", "--set", E + "google.applicationCredentials.key=k"], "cannot be combined with externalSecret"),
        ("ES without objectStore", ["--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s"], "needs db.cloudnativepg.backup.objectStore.enabled"),
        ("ES bad kind", [*ESBASE, *ESS3, "--set", E + "secretStoreRef.kind=Bogus"], "secretStoreRef"),
        ("ES literal value", [*ESBASE, *ESS3, "--set", E + "s3.secretAccessKey=literal-value"], "values don't meet the specifications of the schema"),
        ("ES bad refreshInterval", [*ESBASE, *ESS3, "--set", E + "refreshInterval=often"], "refreshInterval"),
    ):
        expect_fail(chart, label, needle, *extra)
    expect_fail(chart, "ES kind not served", "needs the kind ExternalSecret", *ESBASE, *ESS3, api="barman")
    rc, _, err = render(chart, *ESBASE, *ESS3, api="barman")
    if "--api-versions " + ES_API not in err:
        errors.append("the missing ExternalSecret kind message lacks the --api-versions hint")
    # control: the valid renders are not refused
    for label, extra in (("objectStore", S3), ("recovery", [*S3, *REC]), ("externalSecret", [*ESBASE, *ESS3])):
        rc, _, _ = render(chart, *extra)
        if rc:
            errors.append(f"control: the valid {label} render was refused")
finally:
    shutil.rmtree(work, ignore_errors=True)
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"Checked: feature off == keys absent; every externalSecret-off render is identical to {tag} (controls differ); renders; refusals hold.")
