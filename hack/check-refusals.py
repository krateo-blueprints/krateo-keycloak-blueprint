#!/usr/bin/env python3
"""CI gate: the ordinary refusals of the keycloak chart that no other gate provokes, each with the sentence a person reads.

WHAT. Each case renders the chart with one wrong input and requires the render to FAIL with a sentence that names the key (and the entry
number where the sentence has one). The schema refuses most of these first, so the cases skip it (--skip-schema-validation) to reach the
template's own check. Two controls render: the defaults, and the object store with a valid on-demand backup name.
Usage: hack/check-refusals.py   (from the repo root; needs helm and git)"""
import shutil, subprocess, sys, tempfile
from pathlib import Path

CHART = Path("helm/keycloak")
PIN = ["--set", "keycloak.ingress.enabled=false", "--set", "bootstrapAdmin.secret.password=pinned",
       "--set", "bootstrapAdmin.service.secret.clientSecret=pinned"]
SK = "--skip-schema-validation"
P = "db.cloudnativepg.backup.objectStore."
S3 = ["--api-versions", "barmancloud.cnpg.io/v1/ObjectStore", "--set", P + "enabled=true", "--set", P + "destinationPath=s3://example-bucket/kc",
      "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.accessKeyId.key=ID",
      "--set", P + "s3.secretAccessKey.name=creds", "--set", P + "s3.secretAccessKey.key=SECRET"]
errors = []
work = Path(tempfile.mkdtemp(prefix="refusals-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def helm(*extra):
    p = subprocess.run(["helm", "template", "r", str(dst), *PIN, *extra], capture_output=True, text=True)
    return p.returncode, p.stderr


def refused(label, want, *extra):
    rc, err = helm(*extra)
    if rc == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif want not in err:
        errors.append(f"{label}: refused, but the message lacks {want!r}: {err.strip()[:300]}")


try:
    for label, extra in (("default values", []), ("a valid on-demand backup name", [*S3, "--set-json", P + 'onDemandBackups=["after-enable"]'])):
        rc, err = helm(*extra)
        if rc != 0:
            errors.append(f"control ({label}) must render: {err.strip()[:300]}")

    refused("serve is neither main nor recovery", "db.cloudnativepg.serve must be main or recovery", "--set", "db.cloudnativepg.serve=bogus", SK)
    refused("networkPolicy.http is not a list", "keycloak.networkPolicy.http must be a list of NetworkPolicy peers",
            "--set-json", 'keycloak.networkPolicy={"http":"x"}', SK)
    refused("networkPolicy.https is not a list", "keycloak.networkPolicy.https must be a list of NetworkPolicy peers",
            "--set-json", 'keycloak.networkPolicy={"https":"x"}', SK)
    refused("recovery on an external database", "db.cloudnativepg.recovery.enabled applies only to db.provider=cloudnativepg",
            "--set", "db.provider=external", "--set", "db.secret.password=pinned-db", "--set", "db.cloudnativepg.recovery.enabled=true", SK)
    refused("recovery without the ObjectStore kind", "db.cloudnativepg.recovery.enabled needs the kind ObjectStore",
            "--set", "db.cloudnativepg.recovery.enabled=true", "--set", "db.cloudnativepg.recovery.clusterName=keycloak-db-restored", SK)
    refused("a promoted restored Cluster without an image", "db.cloudnativepg.imageName is empty, but keycloak-db-restored is a restored Cluster",
            "--set", "db.cloudnativepg.clusterName=keycloak-db-restored", "--set", "db.cloudnativepg.recovery.clusterName=keycloak-db-restored", SK)
    refused("relativePath without a leading slash", 'keycloak.http.relativePath must start with "/" and must not end with "/"',
            "--set", "keycloak.http.relativePath=keycloak", SK)
    refused("relativePath with a trailing slash", 'keycloak.http.relativePath must start with "/" and must not end with "/"',
            "--set", "keycloak.http.relativePath=/keycloak/", SK)
    refused("a truststore entry without a name", "keycloak.truststores, entry number 1: every entry needs a name",
            "--set-json", 'keycloak.truststores=[{"secret":{"name":"s","key":"k"}}]', SK)
    refused("onDemandBackups is not a list", "db.cloudnativepg.backup.objectStore.onDemandBackups must be a list of names",
            *S3, "--set-json", P + 'onDemandBackups="x"', SK)
    refused("an onDemandBackups entry is not a string", "onDemandBackups entries must be strings: entry number 2 is not",
            *S3, "--set-json", P + 'onDemandBackups=["ok",2]', SK)
    refused("external database without a password", "db.secret.password must be set to your external database's password",
            "--set", "db.provider=external", SK)
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    print("\n".join("::error::" + e for e in errors))
    sys.exit(1)
print("check-refusals: every ordinary refusal names its key (and its entry number)")
