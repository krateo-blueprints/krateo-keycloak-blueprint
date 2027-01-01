#!/usr/bin/env python3
"""CI gate for keycloak.http.certificate.allowSingleInstance.

Every renewal of Keycloak's serving certificate restarts Keycloak; with one instance that is a gap in sign-in, with two it is a
rolling restart. So the render refuses the certificate with fewer than two instances unless the gap is accepted.

  off       the certificate off (the default) renders the same objects as origin/main when that is available (otherwise a ::notice::,
            never a failure), for one and for two instances, and allowSingleInstance=true with the certificate off changes nothing.
  refusal   certificate on + one instance (explicit, default, and the key allowSingleInstance ABSENT, as after an upgrade with
            --reuse-values from an older release) fails the render, and the message names keycloak.instances, allowSingleInstance
            and the reason.
  accepted  certificate on + allowSingleInstance=true + one instance, and certificate on + two instances, render the Certificate.
  control   the accepted renders contain a Certificate and the off render does not (a gate that compared nothing would pass);
            both accepted ways give the same Certificate.
  schema    allowSingleInstance is a boolean (a string is refused); the node uses no if/then/else/anyOf/oneOf/allOf/not.
Usage: hack/check-single-instance.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

CHART = Path("helm/keycloak")
C = "keycloak.http.certificate"
BASE = ["--set", "keycloak.image=ghcr.io/krateo-blueprints/krateo-keycloak:pinned-for-this-gate", "--set", "keycloak.ingress.enabled=false", "--set", "bootstrapAdmin.secret.password=pinned",
        "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
ON = ["--set", f"{C}.enabled=true", "--set", "keycloak.http.tlsSecretName=kc-tls"]
errors = []
work = Path(tempfile.mkdtemp(prefix="single-instance-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra):
    p = subprocess.run(["helm", "template", "r", str(chart), *BASE, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def certs(out):
    return [d for d in yaml.safe_load_all(out) if d and d.get("kind") == "Certificate"]


def inst(n):
    return ["--set", f"keycloak.instances={n}"]


def refused(chart, label, *extra):
    rc, _, err = helm(chart, *extra)
    if rc == 0:
        errors.append(f"{label}: NOT refused")
    else:
        for needle in ("keycloak.instances", "allowSingleInstance", "restarts Keycloak"):
            if needle not in err:
                errors.append(f"{label}: the message does not contain {needle!r}: {err.strip()[:200]}")


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


try:
    cur = stamp(CHART, "cur")
    rc, default, err = helm(cur)
    if rc:
        sys.exit(f"::error::default render failed: {err[:300]}")
    rc2, two_off, _ = helm(cur, *inst(2))
    rc3, allow_off, _ = helm(cur, "--set", f"{C}.allowSingleInstance=true")
    if rc2 or rc3:
        errors.append("a render with the certificate off failed")
    if certs(default) or certs(two_off) or certs(allow_off):
        errors.append("a render with the certificate off contains a Certificate")
    if allow_off != default:
        errors.append("allowSingleInstance=true with the certificate off changes the render")

    base = subprocess.run(["git", "archive", "origin/main", "helm/keycloak"], capture_output=True)
    if base.returncode == 0:
        bdir = work / "base"
        bdir.mkdir()
        subprocess.run(["tar", "-x", "-C", str(bdir)], input=base.stdout, check=True)
        b = stamp(bdir / "helm/keycloak", "basechart")
        for label, extra in (("default", []), ("two instances", inst(2))):
            rcb, btxt, errb = helm(b, *extra)
            rcc, ctxt, _ = helm(cur, *extra)
            if rcb:
                errors.append(f"origin/main render failed: {errb.strip()[:200]}")
            elif not same(btxt, ctxt):
                errors.append(f"the certificate-off render ({label}) differs from origin/main")
    else:
        print("::notice::origin/main is not available: the certificate-off render was not compared with it")

    # refusal
    refused(cur, "certificate on, default instances", *ON)
    refused(cur, "certificate on, instances=1", *ON, *inst(1))
    refused(cur, "certificate on, allowSingleInstance=false", *ON, *inst(1), "--set", f"{C}.allowSingleInstance=false")
    absent = stamp(CHART, "absent")
    vp = absent / "values.yaml"
    lines = vp.read_text().splitlines()
    keep = [ln for ln in lines if not ln.strip().startswith("allowSingleInstance:")]
    if len(keep) != len(lines) - 1:
        errors.append("self-test: the allowSingleInstance line was not found exactly once in values.yaml")
    vp.write_text("\n".join(keep) + "\n")
    if "allowSingleInstance" in yaml.safe_load(vp.read_text())["keycloak"]["http"]["certificate"]:
        errors.append("self-test: the key was not removed from the stripped copy")
    refused(absent, "certificate on, key absent", *ON, *inst(1))

    # accepted
    rc, accepted, err = helm(cur, *ON, *inst(1), "--set", f"{C}.allowSingleInstance=true")
    rc2, two, err2 = helm(cur, *ON, *inst(2))
    rc3, two_allow, _ = helm(cur, *ON, *inst(2), "--set", f"{C}.allowSingleInstance=true")
    rc4, abs_two, err4 = helm(absent, *ON, *inst(2))
    if rc or rc2 or rc3 or rc4:
        errors.append(f"an accepted render failed: {(err + err2 + err4).strip()[:300]}")
    else:
        a, t = certs(accepted), certs(two)
        if len(a) != 1 or len(t) != 1:
            errors.append(f"expected one Certificate in each accepted render, got {len(a)} and {len(t)}")
        elif a != t:
            errors.append("the Certificate differs between allowSingleInstance and two instances")
        if len(certs(two_allow)) != 1 or len(certs(abs_two)) != 1:
            errors.append("two instances (with the key set, and with the key absent) did not render the Certificate")
        for label, out in (("one instance accepted", accepted), ("two instances", two)):
            if out == default:
                errors.append(f"positive control: the render for {label} equals the off render")

    # schema
    rc, _, err = helm(cur, *ON, *inst(2), "--set-string", f"{C}.allowSingleInstance=yes")
    if rc == 0 or "boolean" not in err:
        errors.append(f"allowSingleInstance=\"yes\" was not refused by the schema as a non-boolean: {err.strip()[:200]}")
    schema = json.loads((CHART / "values.schema.json").read_text())
    node = schema["properties"]["keycloak"]["properties"]["http"]["properties"]["certificate"]
    if node["properties"].get("allowSingleInstance", {}).get("type") != "boolean":
        errors.append("the schema has no boolean keycloak.http.certificate.allowSingleInstance")
    bad = sorted({k for k, _ in nodes(node) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
    if bad:
        errors.append(f"the schema node uses {bad}")
    vals = yaml.safe_load((CHART / "values.yaml").read_text())
    if vals["keycloak"]["http"]["certificate"].get("allowSingleInstance") is not False:
        errors.append("values.yaml must declare allowSingleInstance: false")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("keycloak.http.certificate.allowSingleInstance: off, refusal, accepted and schema hold")
