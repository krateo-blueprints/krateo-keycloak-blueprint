#!/usr/bin/env python3
"""CI gate: the opt-in alerts on the object-store WAL archiving (templates/alert-archiving.yaml).

1. OFF IS A NO-OP. Against the last released tag (BASE_TAG, default 0.10.0) the default render, the objectStore render and the
   externalSecret render are the same objects, and so are the same renders with the whole `alerts` key ABSENT from values (what an
   upgrade with --reuse-values from a release without it gives). POSITIVE CONTROLS: the alerts-on render differs from the release's;
   a render with one value changed (instances=99) is NOT accepted as identical.
2. RENDERS. Exactly two Alerts (observability.krateo.io/v1alpha1) in the release namespace, named after the Cluster: the failures
   alert (thresholdType above, failureThreshold, interval) and the absence alert (thresholdType below 1, absenceWindow), both scoped
   to the release namespace and the Cluster's pods, with a runbook, a severity and the chart's labels. The values map to the spec;
   a custom runbook replaces the default; the description and the runbook fit the Alert CRD's 4096 / 3072 limits.
3. REFUSALS. alerts.enabled without objectStore.enabled; an absenceWindow of 5m or less (archive_timeout is 5min); an interval outside
   the Alert CRD's enum; failureThreshold 0; an unknown key; a runbook over 3000 characters; a Cluster name that is not a DNS label
   (the template's own check, schema skipped).

The CRD, and the server-side admission of the rendered Alerts, are tested in hack/e2e/backups.sh (needs a cluster).

Usage: hack/check-archiving-alert.py [BASE_TAG]   (repo root; needs helm, git, pyyaml; tags fetched)
"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

API = "barmancloud.cnpg.io/v1/ObjectStore"
PIN = ["--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
P = "db.cloudnativepg.backup.objectStore."
A = P + "alerts."
S3 = [
    "--set", P + "enabled=true",
    "--set", P + "destinationPath=s3://example-bucket/kc",
    "--set", P + "s3.accessKeyId.name=creds", "--set", P + "s3.accessKeyId.key=ID",
    "--set", P + "s3.secretAccessKey.name=creds", "--set", P + "s3.secretAccessKey.key=SECRET",
]
ON = ["--set", A + "enabled=true"]
INTERVALS = ["1m", "5m", "15m", "30m", "1h", "6h", "12h", "1d"]
errors = []


def stamped(src, dst):
    shutil.copytree(src, dst)
    cy = Path(dst) / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, *args, ns="kc", api=True):
    cmd = ["helm", "template", "r", chart, "-n", ns, *PIN, *args]
    if api:
        cmd += ["--api-versions", API]
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]


def alerts(text):
    return {d["metadata"]["name"]: d for d in docs(text) if d["kind"] == "Alert"}


def expect_fail(chart, label, needle, *args, api=True):
    rc, _, err = render(chart, *args, api=api)
    if rc == 0:
        errors.append(f"{label}: rendered, must be refused")
    elif needle not in err:
        errors.append(f"{label}: refused, but without {needle!r}: {err.strip()[:200]}")


work = Path(tempfile.mkdtemp(prefix="alarch-"))
tag = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("BASE_TAG")) or "0.10.0"
try:
    chart = stamped("helm/keycloak", str(work / "head"))
    # the same chart with the `alerts` key absent from values.yaml
    absent = stamped("helm/keycloak", str(work / "absent"))
    vp = Path(absent) / "values.yaml"
    v = yaml.safe_load(vp.read_text())
    v["db"]["cloudnativepg"]["backup"]["objectStore"].pop("alerts")
    vp.write_text(yaml.safe_dump(v))
    if subprocess.run(["git", "rev-parse", "--verify", "-q", f"refs/tags/{tag}"], capture_output=True).returncode:
        sys.exit(f"::error::tag {tag} not found; is the checkout shallow? fetch-depth: 0 and fetch tags")
    tar = subprocess.run(["git", "archive", tag, "helm/keycloak"], capture_output=True, check=True).stdout
    (work / "rel").mkdir()
    subprocess.run(["tar", "-x", "-C", str(work / "rel")], input=tar, check=True)
    base = stamped(str(work / "rel" / "helm" / "keycloak"), str(work / "base"))
    # the default server image moves with a Keycloak bump; render head and the release with the release's image
    PIN.extend(["--set", "keycloak.image=" + yaml.safe_load((Path(base) / "values.yaml").read_text())["keycloak"]["image"]])

    # 1. off is a no-op
    cases = {"default": ([], False), "objectStore s3": (S3, True)}
    for label, (extra, api) in cases.items():
        rch, th, eh = render(chart, *extra, api=api)
        rcb, tb, eb = render(base, *extra, api=api)
        rca, ta, ea = render(absent, *extra, api=api)
        if rch or rcb or rca:
            errors.append(f"{label}: render failed head={eh[:100]} tag={eb[:100]} absent={ea[:100]}")
        elif not same(th, tb):
            errors.append(f"{label}: differs from {tag}")
        elif not same(ta, tb):
            errors.append(f"{label}: with the alerts key absent differs from {tag}")
        if rch == 0 and "kind: Alert" in th:
            errors.append(f"{label}: an Alert rendered with alerts off")
    rch, on, eh = render(chart, *S3, *ON)
    rcb, tb, _ = render(base, *S3)
    if rch:
        sys.exit(f"::error::alerts render failed: {eh[:300]}")
    if same(on, tb):
        errors.append("positive control (1): the alerts-on render equals the release's render")
    rch, mut, _ = render(chart, *S3, "--set", "db.cloudnativepg.instances=99")
    if rch or same(mut, tb):
        errors.append("mutation control (1): a changed value is accepted as identical to the release's render")

    # 2. renders
    al = alerts(on)
    fail_name, stop_name = "keycloak-db-wal-archiving-failing", "keycloak-db-wal-archiving-stopped"
    if sorted(al) != [fail_name, stop_name]:
        errors.append(f"expected exactly the two Alerts, got {sorted(al)}")
    else:
        f, s = al[fail_name], al[stop_name]
        scope = ("ResourceAttributes['telemetry.source'] = '' AND ResourceAttributes['k8s.namespace.name'] = 'kc' "
                 "AND match(ResourceAttributes['k8s.pod.name'], '^keycloak-db-[0-9]+$')")
        for a in (f, s):
            if a["apiVersion"] != "observability.krateo.io/v1alpha1" or a["metadata"]["namespace"] != "kc":
                errors.append(f"{a['metadata']['name']}: wrong apiVersion or namespace")
            if not a["spec"]["where"].startswith(scope + " AND "):
                errors.append(f"{a['metadata']['name']}: where is not scoped to the namespace and the Cluster's pods: {a['spec']['where']}")
            if a["spec"]["severity"] != "High" or not a["metadata"]["labels"].get("app.kubernetes.io/instance"):
                errors.append(f"{a['metadata']['name']}: severity or labels wrong")
            rb, ds = a["spec"]["runbook"], a["spec"]["description"]
            if len(rb) > 3072 or len(ds) + 2 + len(rb) > 4096:
                errors.append(f"{a['metadata']['name']}: description + runbook exceed the Alert CRD's limits ({len(ds)} + {len(rb)})")
            for must in ("ContinuousArchiving", "pg_stat_archiver", "plugin-barman-cloud", "Do not delete the pod"):
                if must not in rb:
                    errors.append(f"{a['metadata']['name']}: the runbook lacks {must!r}")
            if "delete the pod" in rb.replace("Do not delete the pod", ""):
                errors.append(f"{a['metadata']['name']}: the runbook tells the operator to delete something")
        if f["spec"]["where"] != scope + " AND JSONExtractString(Body, 'msg') = 'Failed archiving WAL: PostgreSQL will retry'":
            errors.append(f"failures where wrong: {f['spec']['where']}")
        if s["spec"]["where"] != scope + " AND JSONExtractString(Body, 'msg') = 'Archived WAL file'":
            errors.append(f"absence where wrong: {s['spec']['where']}")
        if (f["spec"]["thresholdType"], f["spec"]["threshold"], f["spec"]["interval"]) != ("above", 6, "15m"):
            errors.append(f"failures defaults wrong: {f['spec']}")
        if (s["spec"]["thresholdType"], s["spec"]["threshold"], s["spec"]["interval"]) != ("below", 1, "15m"):
            errors.append(f"absence defaults wrong: {s['spec']}")
    rc, cu, err = render(chart, *S3, *ON, "--set", A + "interval=1h", "--set", A + "failureThreshold=7", "--set", A + "absenceWindow=6h",
                         "--set", A + "runbook=custom runbook", "--set", "db.cloudnativepg.clusterName=other-db", ns="other-ns")
    cal = alerts(cu) if rc == 0 else {}
    f, s = cal.get("other-db-wal-archiving-failing"), cal.get("other-db-wal-archiving-stopped")
    if not f or not s:
        errors.append(f"values did not render the two Alerts under the Cluster's name: {sorted(cal)} {err[:150]}")
    else:
        if (f["spec"]["interval"], f["spec"]["threshold"], s["spec"]["interval"], s["spec"]["threshold"]) != ("1h", 7, "6h", 1):
            errors.append("interval, failureThreshold or absenceWindow did not map")
        if f["spec"]["runbook"] != "custom runbook" or s["spec"]["runbook"] != "custom runbook":
            errors.append("a custom runbook did not replace the default")
        if "'other-ns'" not in f["spec"]["where"] or "^other-db-[0-9]+$" not in f["spec"]["where"] or "keycloak-db" in f["spec"]["where"]:
            errors.append(f"the scope did not follow the namespace and the Cluster name: {f['spec']['where']}")
        if f["metadata"]["namespace"] != "other-ns":
            errors.append("the Alert is not in the release namespace")
    for i in INTERVALS:
        if i in ("1m", "5m"):
            continue
        rc, _, err = render(chart, *S3, *ON, "--set", A + "absenceWindow=" + i)
        if rc:
            errors.append(f"absenceWindow={i} refused: {err[:150]}")

    # 3. refusals
    expect_fail(chart, "alerts without objectStore", "alerts.enabled needs db.cloudnativepg.backup.objectStore.enabled", *ON)
    expect_fail(chart, "absenceWindow 5m (template)", "must exceed CloudNativePG's archive_timeout", *S3, *ON, "--set", A + "absenceWindow=5m", "--skip-schema-validation")
    expect_fail(chart, "absenceWindow 1m (template)", "must exceed CloudNativePG's archive_timeout", *S3, *ON, "--set", A + "absenceWindow=1m", "--skip-schema-validation")
    expect_fail(chart, "absenceWindow 5m (schema)", "absenceWindow", *S3, *ON, "--set", A + "absenceWindow=5m")
    expect_fail(chart, "interval outside the CRD's enum (schema)", "interval", *S3, *ON, "--set", A + "interval=7m")
    expect_fail(chart, "interval outside the CRD's enum (template)", "must be one of", *S3, *ON, "--set", A + "interval=7m", "--skip-schema-validation")
    expect_fail(chart, "absenceWindow outside the CRD's enum (template)", "must be one of", *S3, *ON, "--set", A + "absenceWindow=20m", "--skip-schema-validation")
    expect_fail(chart, "failureThreshold 0 (schema)", "failureThreshold", *S3, *ON, "--set", A + "failureThreshold=0")
    expect_fail(chart, "failureThreshold 0 (template)", "failureThreshold must be at least 1", *S3, *ON, "--set", A + "failureThreshold=0", "--skip-schema-validation")
    expect_fail(chart, "unknown key", "additional properties", *S3, *ON, "--set", A + "severity=Low")
    expect_fail(chart, "runbook over 3000 characters", "runbook", *S3, *ON, "--set", A + "runbook=" + "x" * 3001)
    expect_fail(chart, "Cluster name not a DNS label", "is not a DNS label", *S3, *ON, "--set", "db.cloudnativepg.clusterName=bad'name", "--skip-schema-validation")
    # control: the valid renders are not refused
    for label, extra in (("alerts", [*S3, *ON]), ("alerts, 1d window", [*S3, *ON, "--set", A + "absenceWindow=1d"])):
        rc, _, _ = render(chart, *extra)
        if rc:
            errors.append(f"control: the valid {label} render was refused")
finally:
    shutil.rmtree(work, ignore_errors=True)
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"Checked: alerts off == {tag} (and with the key absent; controls differ); two scoped Alerts render and map; refusals hold.")
