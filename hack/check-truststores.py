#!/usr/bin/env python3
"""CI gate for keycloak.truststores: private certificate authorities for Keycloak's outgoing connections (spec.truststores).

  off      the default, an empty list and the whole key ABSENT (an upgrade with --reuse-values from an older release) render no
           spec.truststores, and the default render has the same objects as the one of origin/main when that is available
           (otherwise a ::notice::, never a failure).
  on       a Secret and a ConfigMap entry reach spec.truststores.<name> exactly (optional kept when set, absent when not); an
           entry named like its source and one named differently both work.
  refusal  both sources, neither, no name, the same name twice, the same source twice, a source without a name fail the render
           naming the entry; the schema refuses an unknown key, a non-boolean optional and a name longer than a label.
  schema   the node uses no if/then/else/anyOf/oneOf/allOf/not, and every string has a maxLength.
  control  the positive renders differ from the off render (a gate that compared nothing would pass).
Usage: hack/check-truststores.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

CHART = Path("helm/keycloak")
T = "keycloak.truststores"
PIN = ["--set", "keycloak.image=ghcr.io/krateo-blueprints/krateo-keycloak:pinned-for-this-gate", "--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
errors = []
work = Path(tempfile.mkdtemp(prefix="truststores-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra):
    p = subprocess.run(["helm", "template", "r", str(chart), "--set", "keycloak.ingress.enabled=false", *PIN, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def spec(out):
    return next(d for d in yaml.safe_load_all(out) if d and d.get("kind") == "Keycloak")["spec"]


def stores(chart, *extra):
    rc, out, err = helm(chart, *extra)
    if rc:
        errors.append(f"render failed {extra}: {err.strip()[:200]}")
        return None
    return spec(out).get("truststores")


def refused(label, needle, *extra):
    rc, _, err = helm(cur, *extra)
    if rc == 0 or needle not in err:
        errors.append(f"{label}: expected a refusal containing {needle!r}, got rc={rc} {err.strip()[:200]}")


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


def entry(i, name, kind=None, src=None, optional=None):
    a = ["--set", f"{T}[{i}].name={name}"]
    if kind:
        a += ["--set", f"{T}[{i}].{kind}.name={src}"]
        if optional is not None:
            a += ["--set", f"{T}[{i}].{kind}.optional={str(optional).lower()}"]
    return a


try:
    cur = stamp(CHART, "cur")

    # off
    rc, default, err = helm(cur)
    if rc:
        sys.exit(f"::error::default render failed: {err[:300]}")
    if spec(default).get("truststores") is not None:
        errors.append("default render has spec.truststores")
    if stores(cur, "--set-json", f"{T}=[]") is not None:
        errors.append("an empty list renders spec.truststores")
    absent = stamp(CHART, "absent")
    vp = absent / "values.yaml"
    vals = yaml.safe_load(vp.read_text())
    if "truststores" not in vals["keycloak"]:
        errors.append("values.yaml declares no keycloak.truststores")
    # the key absent: remove its lines (the comment block and the key) from the file text
    lines, keep, skip = vp.read_text().splitlines(), [], False
    for ln in lines:
        if ln.startswith("  truststores:"):
            skip = True
            continue
        if skip and (ln.startswith("  #  ") or ln.strip() == "#"):
            continue
        skip = False
        keep.append(ln)
    vp.write_text("\n".join(keep) + "\n")
    if "truststores" in yaml.safe_load(vp.read_text())["keycloak"]:
        errors.append("self-test: the key was not removed from the stripped copy")
    rca, gone, erra = helm(absent)
    if rca or gone != default:
        errors.append(f"the key absent differs from the default render ({erra.strip()[:200]})")
    base = subprocess.run(["git", "archive", "origin/main", "helm/keycloak"], capture_output=True)
    if base.returncode == 0:
        bdir = work / "base"
        bdir.mkdir()
        subprocess.run(["tar", "-x", "-C", str(bdir)], input=base.stdout, check=True)
        b = stamp(bdir / "helm/keycloak", "basechart")
        rcb, btxt, errb = helm(b)
        if rcb:
            errors.append(f"origin/main render failed: {errb.strip()[:200]}")
        elif not same(btxt, default):
            errors.append("the default render differs from origin/main")
    else:
        print("::notice::origin/main is not available: the default render was not compared with it")

    # on
    got = stores(cur, *entry(0, "mail-ca", "secret", "mail-ca"), *entry(1, "ldap", "configMap", "ldap-ca", True), *entry(2, "other", "secret", "ca-two", False))
    want = {"mail-ca": {"secret": {"name": "mail-ca"}}, "ldap": {"configMap": {"name": "ldap-ca", "optional": True}}, "other": {"secret": {"name": "ca-two", "optional": False}}}
    if got != want:
        errors.append(f"spec.truststores: got {got}, want {want}")
    if got is None or got == spec(default).get("truststores"):
        errors.append("positive control: the enabled render equals the off render")
    # a Secret and a ConfigMap of the same name are two sources, not a clash
    if stores(cur, *entry(0, "a", "secret", "same"), *entry(1, "b", "configMap", "same")) is None:
        errors.append("a Secret and a ConfigMap of the same name were refused")

    # refusal
    refused("both", "set configMap or secret, not both", *entry(0, "x", "secret", "s"), "--set", f"{T}[0].configMap.name=c")
    refused("neither", "set one of configMap or secret", *entry(0, "x"))
    refused("no name", "missing property 'name'", "--set", f"{T}[0].secret.name=s")
    refused("name twice", "used twice", *entry(0, "x", "secret", "s1"), *entry(1, "x", "secret", "s2"))
    refused("source twice", "already used by another entry", *entry(0, "x", "secret", "s"), *entry(1, "y", "secret", "s"))
    refused("source without a name", "name", "--set", f"{T}[0].name=x", "--set", f"{T}[0].secret.optional=true")
    refused("unknown key", "additional", *entry(0, "x", "secret", "s"), "--set", f"{T}[0].secret.key=ca.crt")
    refused("optional not a boolean", "boolean", *entry(0, "x", "secret", "s"), "--set-string", f"{T}[0].secret.optional=yes")
    refused("Secret name over 45 characters", "at most 45 characters", *entry(0, "x", "secret", "s" * 46))
    refused("ConfigMap name over 42 characters", "at most 42 characters", *entry(0, "x", "configMap", "c" * 43))
    refused("Secret name with a dot", "no dot", *entry(0, "x", "secret", "my.ca"))
    refused("ConfigMap name with a dot", "no dot", *entry(0, "x", "configMap", "my.ca"))
    if stores(cur, *entry(0, "x", "secret", "s" * 45), *entry(1, "y", "configMap", "c" * 42)) is None:
        errors.append("the longest allowed names (45, 42) were refused")
    refused("name too long", "maxLength", *entry(0, "x" * 64, "secret", "s"))

    # schema
    schema = json.loads((CHART / "values.schema.json").read_text())
    node = schema["properties"]["keycloak"]["properties"]["truststores"]
    bad = sorted({k for k, _ in nodes(node) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
    if bad:
        errors.append(f"the schema node uses {bad}")
    for k, v in nodes(node):
        if isinstance(v, dict) and v.get("type") == "string" and "maxLength" not in v:
            errors.append(f"a string in the schema has no maxLength: {v}")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("keycloak.truststores: off, on, refusals and schema hold")
