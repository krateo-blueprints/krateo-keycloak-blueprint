#!/usr/bin/env python3
"""CI gate: object-store backups and side-by-side recovery of the Keycloak database (barman-cloud plugin).

1. FEATURE-OFF IS A NO-OP. The default render (objectStore.enabled=false, recovery.enabled=false, serve=main) is
   identical to the render with the whole `objectStore`, `recovery` and `serve` keys ABSENT from values (what an
   upgrade with --reuse-values from an older release gives). Also with recovery.* set but not enabled.
   POSITIVE CONTROL: the enabled render differs from the absent-keys render.
2. ONLY THE KEEP ANNOTATION CHANGED. Against the last released tag (BASE_TAG, default 0.5.4), the default render
   differs in exactly one thing: the main Cluster's `helm.sh/resource-policy: keep`. POSITIVE CONTROLS: without
   normalising that annotation the renders differ, and a mutated render (another change) is NOT accepted.
3. RENDERS. s3 and google variants; the checksum and addressing-style passthroughs; the recovery Cluster (bootstrap.recovery
   from the plugin source, target mapping, keep, no archiving by default); the main Cluster identical with and without
   recovery; serve=recovery / main repoints the Keycloak CR; the ObjectStore and every Cluster carry keep.
4. REFUSALS. no credentials, two credential kinds, a literal secret, a missing name/key, scheme mismatch, external
   provider, missing ObjectStore kind; recovery with the main's clusterName, two targets, no source, an archive
   serverName equal to the source's or the main's; serve=recovery without recovery.

Usage: hack/check-object-store-backups.py [BASE_TAG]   (repo root; needs helm, git, pyyaml; tags fetched)
"""
import copy, os, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

API = "barmancloud.cnpg.io/v1/ObjectStore"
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
REC = ["--set", R + "enabled=true", "--set", R + "clusterName=keycloak-db-restored"]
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


def normalise(ds):
    """Drop the one intended difference from the last release: the main Cluster's keep annotation."""
    ds = copy.deepcopy(ds)
    c = find(ds, "Cluster")
    if c["metadata"].pop("annotations", None) != KEEP:
        errors.append("the main Cluster's annotations are not exactly the keep annotation")
    return ds


work = Path(tempfile.mkdtemp(prefix="osbk-"))
tag = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("BASE_TAG")) or "0.5.4"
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
    rc, off, _ = render(chart, "--set", R + "clusterName=x", "--set", R + "target.time=2026-01-01T00:00:00Z", api=False)
    if rc or off != gone:
        errors.append("recovery.* set but not enabled changes the render")
    rc, enabled, err = render(chart, *S3)
    if rc:
        sys.exit(f"::error::enabled render failed: {err[:300]}")
    if enabled == gone:
        errors.append("positive control (1): the enabled render equals the absent-keys render")
    # 2. only the keep annotation differs from the last release
    base = tag_chart(work, tag)
    rcb, basetxt, errb = render(base, api=False)
    if rcb:
        sys.exit(f"::error::render of tag {tag} failed: {errb[:200]}")
    hd, bd = docs(head), docs(basetxt)
    if hd == bd:
        errors.append("positive control (2): the head render equals the release's; the keep annotation is not seen")
    if normalise(hd) != bd:
        errors.append(f"default render differs from {tag} by more than the keep annotation")
    mut = copy.deepcopy(hd)
    find(mut, "Cluster")["spec"]["instances"] = 99
    if normalise(mut) == bd:
        errors.append("positive control (2): a mutated render was accepted as equal to the release")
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
    expect_fail(chart, "recovery: no source", "needs a source", *REC)
    expect_fail(chart, "recovery: archive collides with the source", "is the source's serverName", *S3, *REC, "--set", R + "archive.enabled=true", "--set", R + "archive.serverName=keycloak-db")
    expect_fail(chart, "recovery: archive collides with the main", "main cluster's archive folder", *S3, *REC, "--set", R + "archive.enabled=true", "--set", R + "source.serverName=other", "--set", R + "archive.serverName=keycloak-db")
    expect_fail(chart, "recovery: archive without an ObjectStore", "archive.enabled archives to this chart's ObjectStore", *REC, "--set", R + "source.objectStore=elsewhere", "--set", R + "archive.enabled=true")
    expect_fail(chart, "serve recovery without recovery", "serve=recovery needs", "--set", "db.cloudnativepg.serve=recovery")
    expect_fail(chart, "serve invalid", "serve", "--set", "db.cloudnativepg.serve=bogus")
    expect_fail(chart, "recovery: missing ObjectStore kind", "needs the kind ObjectStore", *S3, *REC, api=False)
    # control: the valid renders are not refused
    for label, extra in (("objectStore", S3), ("recovery", [*S3, *REC])):
        rc, _, _ = render(chart, *extra)
        if rc:
            errors.append(f"control: the valid {label} render was refused")
finally:
    shutil.rmtree(work, ignore_errors=True)
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"Checked: feature off == keys absent; only the keep annotation differs from {tag} (controls differ); renders; refusals hold.")
