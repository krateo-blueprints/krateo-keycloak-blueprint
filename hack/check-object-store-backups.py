#!/usr/bin/env python3
"""CI gate: db.cloudnativepg.backup.objectStore (barman-cloud plugin) is off by default and refuses bad input.

1. DEFAULT UNCHANGED. The default render of helm/keycloak is byte-identical to the same chart at BASE_REF
   (default origin/main, or the first of origin/main, main that exists). Generated passwords are pinned by
   --set so the render is deterministic. POSITIVE CONTROL: with the feature enabled the render must DIFFER
   from the base, so a comparison that cannot see a difference cannot pass.
2. RENDERS. s3 and google variants render an ObjectStore, the Cluster's spec.plugins entry and a
   ScheduledBackup with method plugin, with the referenced Secret names and keys.
3. REFUSALS. No credentials, two credential kinds, a literal secret value, a missing name or key, a scheme that
   does not match the credential kind, an external db provider, and a cluster that does not serve
   barmancloud.cnpg.io/v1/ObjectStore each fail the render with the expected message.

Usage: hack/check-object-store-backups.py   (repo root; needs helm, git, pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

API = "barmancloud.cnpg.io/v1/ObjectStore"
PIN = ["--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned"]
S3 = [
    "--set", "db.cloudnativepg.backup.objectStore.enabled=true",
    "--set", "db.cloudnativepg.backup.objectStore.destinationPath=s3://example-bucket/kc",
    "--set", "db.cloudnativepg.backup.objectStore.endpointURL=http://store.example.invalid:9000",
    "--set", "db.cloudnativepg.backup.objectStore.retentionPolicy=30d",
    "--set", "db.cloudnativepg.backup.objectStore.s3.accessKeyId.name=creds",
    "--set", "db.cloudnativepg.backup.objectStore.s3.accessKeyId.key=ID",
    "--set", "db.cloudnativepg.backup.objectStore.s3.secretAccessKey.name=creds",
    "--set", "db.cloudnativepg.backup.objectStore.s3.secretAccessKey.key=SECRET",
]
P = "db.cloudnativepg.backup.objectStore."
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


def base_chart(work):
    for ref in [__import__("os").environ.get("BASE_REF"), "origin/main", "main"]:
        if ref and subprocess.run(["git", "rev-parse", "--verify", "-q", ref], capture_output=True).returncode == 0:
            tar = subprocess.run(["git", "archive", ref, "helm/keycloak"], capture_output=True, check=True).stdout
            subprocess.run(["tar", "-x", "-C", str(work)], input=tar, check=True)
            return stamped(work / "helm" / "keycloak", str(work / "base"))
    sys.exit("::error::no base ref (origin/main) to compare against; is the checkout shallow? fetch-depth: 0")


def expect_fail(chart, label, needle, *args, api=True):
    rc, _, err = render(chart, *args, api=api)
    if rc == 0:
        errors.append(f"{label}: rendered, must be refused")
    elif needle not in err:
        errors.append(f"{label}: refused, but without {needle!r}: {err.strip()[:200]}")


work = Path(tempfile.mkdtemp(prefix="osbk-"))
try:
    chart = stamped("helm/keycloak", str(work / "head"))
    base = base_chart(work)
    # 1. default unchanged + positive control
    rc, head, err = render(chart, api=False)
    rcb, basetxt, errb = render(base, api=False)
    if rc or rcb:
        sys.exit(f"::error::default render failed: head={err[:200]} base={errb[:200]}")
    if head != basetxt:
        errors.append("default render differs from the base ref")
    rc, enabled, err = render(chart, *S3)
    if rc:
        sys.exit(f"::error::enabled render failed: {err[:300]}")
    if enabled == basetxt:
        errors.append("positive control: the enabled render equals the base; the comparison cannot see a difference")
    # 2. renders
    docs = [d for d in yaml.safe_load_all(enabled) if d]
    by = {d["kind"]: d for d in docs}
    os_, sb, cl = by.get("ObjectStore"), by.get("ScheduledBackup"), by["Cluster"]
    if not os_ or not sb:
        errors.append("enabled render lacks ObjectStore or ScheduledBackup")
    else:
        c = os_["spec"]["configuration"]
        if c["destinationPath"] != "s3://example-bucket/kc" or c["s3Credentials"]["secretAccessKey"] != {"name": "creds", "key": "SECRET"} or os_["spec"]["retentionPolicy"] != "30d":
            errors.append(f"ObjectStore content wrong: {c}")
        if sb["spec"]["method"] != "plugin" or sb["spec"]["pluginConfiguration"]["name"] != "barman-cloud.cloudnative-pg.io" or sb["spec"]["cluster"]["name"] != "keycloak-db":
            errors.append(f"ScheduledBackup wrong: {sb['spec']}")
        pl = cl["spec"].get("plugins") or []
        if not pl or pl[0]["name"] != "barman-cloud.cloudnative-pg.io" or pl[0]["isWALArchiver"] is not True or pl[0]["parameters"]["barmanObjectName"] != os_["metadata"]["name"]:
            errors.append(f"Cluster spec.plugins wrong: {pl}")
    rc, g, err = render(chart, "--set", P + "enabled=true", "--set", P + "destinationPath=gs://example-bucket/kc",
                        "--set", P + "google.gkeEnvironment=true")
    if rc or "gkeEnvironment: true" not in g:
        errors.append(f"google gkeEnvironment variant did not render: {err[:200]}")
    if "instanceSidecarConfiguration" in enabled:
        errors.append("checksum env rendered without sidecar.checksumsWhenRequired")
    rc, ck, err = render(chart, *S3, "--set", P + "sidecar.checksumsWhenRequired=true")
    ob = next((d for d in yaml.safe_load_all(ck) if d and d["kind"] == "ObjectStore"), None) if rc == 0 else None
    env = {e["name"]: e["value"] for e in ob["spec"]["instanceSidecarConfiguration"]["env"]} if ob else {}
    if env != {"AWS_REQUEST_CHECKSUM_CALCULATION": "when_required", "AWS_RESPONSE_CHECKSUM_VALIDATION": "when_required"}:
        errors.append(f"checksumsWhenRequired did not render the two env vars: {env} {err[:120]}")
    # 3. refusals
    base_on = ["--set", P + "enabled=true", "--set", P + "destinationPath=s3://example-bucket/kc"]
    expect_fail(chart, "no credentials", "no credentials given", *base_on)
    expect_fail(chart, "two credential kinds", "more than one credential kind", *S3, "--set", P + "google.gkeEnvironment=true")
    expect_fail(chart, "literal secret", "values don't meet the specifications of the schema", *base_on,
                "--set", P + "s3.secretAccessKey=literal-value")
    expect_fail(chart, "literal secret, schema skipped", "literal value is not accepted", *base_on,
                "--set", P + "s3.secretAccessKey=literal-value", "--skip-schema-validation")
    expect_fail(chart, "unknown literal field", "additional properties", *base_on, "--set", P + "s3.accessKey=literal-value")
    expect_fail(chart, "missing key", "needs both name and key", *base_on,
                "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.secretAccessKey.name=creds",
                "--set", P + "s3.secretAccessKey.key=SECRET")
    expect_fail(chart, "missing destinationPath", "destinationPath is required", "--set", P + "enabled=true")
    expect_fail(chart, "scheme mismatch", "starting with gs://", *base_on, "--set", P + "google.gkeEnvironment=true")
    expect_fail(chart, "external provider", "applies only to db.provider=cloudnativepg", *S3, "--set", "db.provider=external",
                "--set", "db.secret.password=pinned")
    expect_fail(chart, "missing ObjectStore kind", "needs the kind ObjectStore", *S3, api=False)
    rc, _, err = render(chart, *S3, api=False)
    if "--api-versions " + API not in err:
        errors.append("the missing-kind message lacks the --api-versions hint")
    # self-test of the refusal check: a valid render must NOT be flagged as refused
    rc, _, _ = render(chart, *S3)
    if rc:
        errors.append("control: the valid enabled render was refused")
finally:
    shutil.rmtree(work, ignore_errors=True)
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("Checked: default render identical to base (positive control differs); s3/google render; 10 refusals hold.")
