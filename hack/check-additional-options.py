#!/usr/bin/env python3
"""CI gate for keycloak.additionalOptions[].secret {name, key}.

An entry takes exactly one of value or secret, so a sensitive option is never in the values in clear text.

  unchanged  the default render, and a render with only `value` entries (one of them an empty string), are the same objects as on origin/main
             when that is available (otherwise a ::notice::, never a failure).
  value      an entry with an empty string as value stays valid and reaches the CR as value "".
  secret     an entry with secret {name, key} reaches spec.additionalOptions unchanged, with no value key.
  refusals   both value and secret, and neither, fail the render with "keycloak.additionalOptions, entry number N" (the number is the
             position, from 1) and no typed value in the sentence; a secret without key, without name, or with an unknown key, and a
             secret that is not an object, fail the schema.
  special    a user's metrics-enabled entry from a Secret is kept and no second one is added; an http-relative-path entry from a Secret is
             refused like one with a value.
  schema     the node uses no if/then/else/anyOf/oneOf/allOf/not.
Usage: hack/check-additional-options.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

CHART = Path("helm/keycloak")
BASE = ["--set", "keycloak.image=ghcr.io/krateo-blueprints/krateo-keycloak:pinned-for-this-gate", "--set", "keycloak.ingress.enabled=false", "--set", "bootstrapAdmin.secret.password=pinned",
        "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
errors = []
work = Path(tempfile.mkdtemp(prefix="additional-options-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, options=None):
    cmd = ["helm", "template", "r", str(chart), *BASE]
    if options is not None:
        f = work / f"v{len(list(work.glob('v*.yaml')))}.yaml"
        f.write_text(yaml.safe_dump({"keycloak": {"additionalOptions": options}}))
        cmd += ["-f", str(f)]
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def cr_options(out):
    for d in yaml.safe_load_all(out):
        if d and d.get("kind") == "Keycloak":
            return d["spec"].get("additionalOptions", [])
    return None


def refused(chart, label, options, needle):
    rc, _, err = helm(chart, options)
    if rc == 0:
        errors.append(f"{label}: NOT refused")
    elif needle not in err:
        errors.append(f"{label}: the message does not contain {needle!r}: {err.strip()[:300]}")
    return err


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


SEC = {"name": "my-options", "key": "k"}
try:
    cur = stamp(CHART, "cur")
    rc, default, err = helm(cur)
    if rc:
        sys.exit(f"::error::default render failed: {err[:300]}")
    values_only = [{"name": "hostname-strict", "value": "false"}, {"name": "log-level", "value": ""}]

    base = subprocess.run(["git", "archive", "origin/main", "helm/keycloak"], capture_output=True)
    if base.returncode == 0:
        bdir = work / "base"
        bdir.mkdir()
        subprocess.run(["tar", "-x", "-C", str(bdir)], input=base.stdout, check=True)
        b = stamp(bdir / "helm/keycloak", "basechart")
        for label, opts in (("default", None), ("value entries only", values_only)):
            rcb, btxt, errb = helm(b, opts)
            rcc, ctxt, _ = helm(cur, opts)
            if rcb or rcc:
                errors.append(f"{label}: a render failed: {errb.strip()[:200]}")
            elif not same(btxt, ctxt):
                errors.append(f"the {label} render differs from origin/main")
    else:
        print("::notice::origin/main is not available: the renders were not compared with it")

    rc, out, err = helm(cur, values_only)
    got = cr_options(out) if rc == 0 else None
    if got is None or {"name": "log-level", "value": ""} not in got or {"name": "hostname-strict", "value": "false"} not in got:
        errors.append(f"value entries (one empty string) did not reach the CR as given: {got} {err.strip()[:200]}")

    rc, out, err = helm(cur, [{"name": "log-level", "secret": SEC}, {"name": "hostname-strict", "value": "false"}])
    got = cr_options(out) if rc == 0 else None
    want = {"name": "log-level", "secret": SEC}
    if got is None or want not in got:
        errors.append(f"a secret entry did not reach the CR unchanged: {got} {err.strip()[:200]}")
    elif any("value" in g for g in got if g["name"] == "log-level"):
        errors.append("a secret entry also carries a value")

    both = {"name": "log-level", "value": "zz-typed-value", "secret": SEC}
    err = refused(cur, "both value and secret (entry 2)", [{"name": "a", "value": "b"}, both], "keycloak.additionalOptions, entry number 2: set value or secret, not both")
    if "zz-typed-value" in err or "my-options" in err:
        errors.append("the refusal repeats a typed value")
    err = refused(cur, "neither value nor secret (entry 1)", [{"name": "log-level"}], "keycloak.additionalOptions, entry number 1: set one of value or secret")
    refused(cur, "secret without key", [{"name": "log-level", "secret": {"name": "my-options"}}], "key")
    refused(cur, "secret without name", [{"name": "log-level", "secret": {"key": "k"}}], "name")
    refused(cur, "secret with an unknown key", [{"name": "log-level", "secret": {**SEC, "extra": "x"}}], "extra")
    refused(cur, "secret that is a string", [{"name": "log-level", "secret": "my-options"}], "secret")
    refused(cur, "secret name too long", [{"name": "log-level", "secret": {"name": "x" * 254, "key": "k"}}], "name")

    rc, out, err = helm(cur, [{"name": "metrics-enabled", "secret": SEC}])
    got = cr_options(out) if rc == 0 else None
    if got is None or [g for g in got if g["name"] == "metrics-enabled"] != [{"name": "metrics-enabled", "secret": SEC}]:
        errors.append(f"a metrics-enabled entry from a Secret was not kept alone: {got} {err.strip()[:200]}")
    refused(cur, "http-relative-path from a Secret", [{"name": "http-relative-path", "secret": SEC}], "keycloak.http.relativePath")

    schema = json.loads((CHART / "values.schema.json").read_text())
    node = schema["properties"]["keycloak"]["properties"]["additionalOptions"]
    bad = sorted({k for k, _ in nodes(node) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
    if bad:
        errors.append(f"the schema node uses {bad}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    print("\n".join(f"::error::{e}" for e in errors))
    sys.exit(1)
print("keycloak.additionalOptions[].secret: unchanged render, value, secret, refusals, special names and schema hold")
