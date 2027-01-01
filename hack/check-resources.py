#!/usr/bin/env python3
"""CI gate for keycloak.resources and db.cloudnativepg.resources.

  default   the default render has the same objects as origin/main when that is available (otherwise a ::notice::), and a positive control
            proves the comparison can fail: the same render with a resource set differs from origin/main.
  reaches   keycloak.resources reaches spec.resources of the Keycloak CR and db.cloudnativepg.resources reaches spec.resources of the
            CNPG Cluster, each unchanged; neither leaks into the other.
  refusals  an unknown key, a CPU or memory value that is no quantity, and a non-object fail the schema.
  schema    the nodes use no if/then/else/anyOf/oneOf/allOf/not.
Usage: hack/check-resources.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

CHART = Path("helm/keycloak")
BASE = ["--set", "keycloak.ingress.enabled=false", "--set", "bootstrapAdmin.secret.password=pinned",
        "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
errors = []
work = Path(tempfile.mkdtemp(prefix="resources-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra):
    p = subprocess.run(["helm", "template", "r", str(chart), *BASE, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def doc(out, kind):
    return next((d for d in yaml.safe_load_all(out) if d and d.get("kind") == kind), None)


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


KC = ["--set", "keycloak.resources.requests.cpu=250m", "--set", "keycloak.resources.limits.memory=2Gi"]
DB = ["--set", "db.cloudnativepg.resources.requests.cpu=100m", "--set", "db.cloudnativepg.resources.requests.memory=512Mi"]
try:
    cur = stamp(CHART, "cur")
    rc, default, err = helm(cur)
    if rc:
        sys.exit(f"::error::default render failed: {err[:300]}")
    if "resources" in doc(default, "Keycloak")["spec"]:
        errors.append("the default Keycloak CR carries spec.resources")
    if "resources" in doc(default, "Cluster")["spec"]:
        errors.append("the default Cluster carries spec.resources")

    base = subprocess.run(["git", "archive", "origin/main", "helm/keycloak"], capture_output=True)
    if base.returncode == 0:
        bdir = work / "base"
        bdir.mkdir()
        subprocess.run(["tar", "-x", "-C", str(bdir)], input=base.stdout, check=True)
        b = stamp(bdir / "helm/keycloak", "basechart")
        rcb, btxt, errb = helm(b)
        if rcb:
            errors.append(f"origin/main render failed: {errb.strip()[:200]}")
        else:
            # the default image moved with this release: compare with the image reference blanked out on both sides
            def blank(t):
                return re.sub(r"krateo-keycloak:[^\s\"']+", "krateo-keycloak:IMAGE", t)
            if not same(blank(btxt), blank(default)):
                errors.append("the default render differs from origin/main (apart from the image reference)")
            rck, ktxt, _ = helm(cur, *KC)
            if rck or same(blank(btxt), blank(ktxt)):
                errors.append("positive control failed: a render with keycloak.resources set is not different from origin/main")
    else:
        print("::notice::origin/main is not available: the default render was not compared with it")

    rc, out, err = helm(cur, *KC, *DB)
    if rc:
        errors.append(f"render with both keys failed: {err.strip()[:200]}")
    else:
        kc = doc(out, "Keycloak")["spec"].get("resources")
        db = doc(out, "Cluster")["spec"].get("resources")
        if kc != {"requests": {"cpu": "250m"}, "limits": {"memory": "2Gi"}}:
            errors.append(f"keycloak.resources did not reach the Keycloak CR unchanged: {kc}")
        if db != {"requests": {"cpu": "100m", "memory": "512Mi"}}:
            errors.append(f"db.cloudnativepg.resources did not reach the Cluster unchanged: {db}")
    rc, out, _ = helm(cur, *DB)
    if rc == 0 and "resources" in doc(out, "Keycloak")["spec"]:
        errors.append("db.cloudnativepg.resources leaked into the Keycloak CR")
    rc, out, _ = helm(cur, *KC)
    if rc == 0 and "resources" in doc(out, "Cluster")["spec"]:
        errors.append("keycloak.resources leaked into the Cluster")

    for label, args in (("an unknown key", ["--set", "keycloak.resources.requests.gpu=1"]),
                        ("a cpu that is no quantity", ["--set", "keycloak.resources.requests.cpu=lots"]),
                        ("a memory that is no quantity", ["--set", "db.cloudnativepg.resources.requests.memory=big"]),
                        ("an unknown top key", ["--set", "db.cloudnativepg.resources.claims=x"]),
                        ("resources that is a string", ["--set", "keycloak.resources=250m"])):
        rc, _, _ = helm(cur, *args)
        if rc == 0:
            errors.append(f"{label}: NOT refused")

    schema = json.loads((CHART / "values.schema.json").read_text())["properties"]
    for name, node in (("keycloak.resources", schema["keycloak"]["properties"]["resources"]),
                       ("db.cloudnativepg.resources", schema["db"]["properties"]["cloudnativepg"]["properties"]["resources"])):
        bad = sorted({k for k, _ in nodes(node) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
        if bad:
            errors.append(f"the {name} schema uses {bad}")
        for k, v in nodes(node):
            if isinstance(v, dict) and v.get("type") == "string" and "maxLength" not in v:
                errors.append(f"a string in the {name} schema has no maxLength")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("resources keys: default render, reach, refusals and schema hold")
