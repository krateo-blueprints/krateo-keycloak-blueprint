#!/usr/bin/env python3
"""CI gate for the keys that let a database with several instances survive the loss of one machine: db.cloudnativepg.affinity (CNPG
spec.affinity), db.cloudnativepg.synchronous (CNPG spec.postgresql.synchronous) and db.cloudnativepg.primaryUpdateMethod.

  off      the default, empty words, {} and the keys ABSENT (an upgrade with --reuse-values from an older release) render no
           spec.affinity, spec.postgresql or spec.primaryUpdateMethod, for one and for two instances; the default text is the same byte for byte with and without the
           keys in values.yaml, and the same objects as origin/main when that is available (otherwise a ::notice::).
  on       each value reaches the Cluster exactly and alone, and the second Cluster (db.cloudnativepg.recovery) gets the same.
  refusal  synchronous with one instance, and dataDurability required with fewer than three: each message names the keys and the reason. Three
           instances with required, and two with preferred, render. No render with a synchronous block lacks method any and number 1.
  schema   unknown keys, other words, a label key that is none and non-strings are refused; no if/then/else/anyOf/oneOf/allOf/not; every string
           has a maxLength or an enum.
  control  the renders that are "on" differ from the default (a gate that compared nothing would pass). check-db-instances-negative.py breaks
           the chart and expects this gate to turn red.
Usage: hack/check-db-instances.py   (from the repo root; needs helm, git and pyyaml; CHART_DIR: another copy of the chart)
"""
import json, os, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import same

CHART = Path(os.environ.get("CHART_DIR", "helm/keycloak"))
P = "db.cloudnativepg."
A, S, N = P + "affinity.", P + "synchronous.", P + "instances="
PIN = ["--set", "keycloak.ingress.enabled=false", "--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned",
       "--api-versions", "barmancloud.cnpg.io/v1/ObjectStore"]
O = P + "backup.objectStore."
REC = ["--set", O + "enabled=true", "--set", O + "destinationPath=s3://example-bucket/kc", "--set", O + "s3.accessKeyId.name=creds", "--set", O + "s3.accessKeyId.key=ID",
       "--set", O + "s3.secretAccessKey.name=creds", "--set", O + "s3.secretAccessKey.key=SECRET", "--set", P + "recovery.enabled=true",
       "--set", P + "recovery.clusterName=keycloak-db-restored", "--set", P + "recovery.imageName=ghcr.io/example/postgresql:18"]
BOTH = ("keycloak-db", "keycloak-db-restored")
errors = []
work = Path(tempfile.mkdtemp(prefix="db-instances-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra):
    p = subprocess.run(["helm", "template", "r", str(chart), *PIN, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def specs(label, chart, *extra):
    """{Cluster name: (spec.affinity, spec.postgresql, spec.primaryUpdateMethod)}"""
    rc, out, err = helm(chart, *extra)
    if rc:
        errors.append(f"{label}: the render failed: {err.strip()[:300]}")
        return {}
    def field(spec, key):  # an empty block is not the same as no block
        return None if key not in spec else spec[key] if spec[key] is not None else "an empty block"
    return {d["metadata"]["name"]: (field(d["spec"], "affinity"), field(d["spec"], "postgresql"), field(d["spec"], "primaryUpdateMethod")) for d in yaml.safe_load_all(out) if d and d.get("kind") == "Cluster"}


def expect(label, want, chart, *extra):
    got = specs(label, chart, *extra)
    if got != want:
        errors.append(f"{label}: expected {want}, got {got}")


def refused(label, needles, *extra):
    rc, _, err = helm(cur, *extra)
    if rc == 0:
        errors.append(f"{label}: NOT refused")
    for needle in needles if rc else ():
        if needle not in err:
            errors.append(f"{label}: refused, but the message lacks {needle!r}: {err.strip()[:300]}")


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


def sync(word):
    return {"synchronous": {"method": "any", "number": 1, "dataDurability": word}}


try:
    cur = stamp(CHART, "cur")
    absent = stamp(CHART, "absent")
    values = yaml.safe_load((CHART / "values.yaml").read_text())
    for key in ("affinity", "synchronous", "primaryUpdateMethod"):
        if values["db"]["cloudnativepg"].pop(key, None) is None:
            errors.append(f"values.yaml does not declare db.cloudnativepg.{key}")
    (absent / "values.yaml").write_text(yaml.safe_dump(values))

    # off
    off = {"keycloak-db": (None, None, None)}
    empty = ["--set", A + "podAntiAffinityType=", "--set", A + "topologyKey=", "--set", S + "dataDurability=", "--set", P + "primaryUpdateMethod="]
    for n in (1, 2):
        for label, chart, extra in (("default", cur, []), ("empty words", cur, empty), ("keys absent", absent, []),
                                    ("null", cur, ["--set-json", P + "affinity=null", "--set-json", P + "synchronous=null", "--set-json", P + "primaryUpdateMethod=null"])):
            expect(f"off ({label}, {n} instance(s))", off, chart, "--set", N + str(n), *extra)
    expect("off, with a second Cluster", {name: (None, None, None) for name in BOTH}, cur, *REC)
    texts = [helm(c, *e) for c in (cur, absent) for e in ([], REC)]
    default = texts[0][1]
    if any(t[0] for t in texts) or len(default) < 1000:
        errors.append("a default render failed or is nearly empty")
    elif texts[0][1] != texts[2][1] or texts[1][1] != texts[3][1]:
        errors.append("the default render is not the same, byte for byte, as without the keys")
    base = subprocess.run(["git", "archive", "origin/main", "helm/keycloak"], capture_output=True)
    if base.returncode == 0:
        (work / "base").mkdir()
        subprocess.run(["tar", "-x", "-C", str(work / "base")], input=base.stdout, check=True)
        old = stamp(work / "base/helm/keycloak", "old")
        for label, extra, mine in (("default", [], texts[0][1]), ("second Cluster", REC, texts[1][1])):
            rc, out, err = helm(old, *extra)
            if rc:
                errors.append(f"origin/main render failed ({label}): {err.strip()[:200]}")
            elif not same(out, mine):
                print(f"::notice::the render ({label}) differs from origin/main (a wanted default change is allowed; the hard check is that the keys render nothing)")
            else:
                print(f"{label}: the same objects as origin/main, text {'identical' if out == mine else 'different'}")
    else:
        print("::notice::origin/main is not available: the default render was not compared with it")

    # on, each key alone and all together; the second Cluster gets the same
    two = ["--set", N + "2"]
    cases = [
        ("required", ({"podAntiAffinityType": "required"}, None), [*two, "--set", A + "podAntiAffinityType=required"]),
        ("required with one instance", ({"podAntiAffinityType": "required"}, None), ["--set", N + "1", "--set", A + "podAntiAffinityType=required"]),
        ("preferred over zones", ({"podAntiAffinityType": "preferred", "topologyKey": "topology.kubernetes.io/zone"}, None),
         [*two, "--set", A + "podAntiAffinityType=preferred", "--set", A + "topologyKey=topology.kubernetes.io/zone"]),
        ("a place alone", ({"topologyKey": "topology.kubernetes.io/zone"}, None), [*two, "--set", A + "topologyKey=topology.kubernetes.io/zone"]),
        ("synchronous preferred, two", (None, sync("preferred")), [*two, "--set", S + "dataDurability=preferred"]),
        ("synchronous preferred, three", (None, sync("preferred")), ["--set", N + "3", "--set", S + "dataDurability=preferred"]),
        ("synchronous required, three", (None, sync("required")), ["--set", N + "3", "--set", S + "dataDurability=required"]),
        ("switchover", (None, None, "switchover"), [*two, "--set", P + "primaryUpdateMethod=switchover"]),
        ("restart", (None, None, "restart"), [*two, "--set", P + "primaryUpdateMethod=restart"]),
        ("switchover with one instance", (None, None, "switchover"), ["--set", N + "1", "--set", P + "primaryUpdateMethod=switchover"]),
        ("all keys", ({"podAntiAffinityType": "required"}, sync("preferred"), "switchover"), [*two, "--set", P + "primaryUpdateMethod=switchover", "--set", A + "podAntiAffinityType=required", "--set", S + "dataDurability=preferred"]),
    ]
    for label, want, extra in cases:
        want = (*want, None)[:3]
        expect(label, {"keycloak-db": want}, cur, *extra)
        expect(label + ", with a second Cluster", {name: want for name in BOTH}, cur, *REC, *extra)
        if helm(cur, *extra)[1] == default:
            errors.append(f"positive control: {label} renders the same text as the default")
    expect("keys absent from values.yaml, then set", {"keycloak-db": ({"podAntiAffinityType": "required"}, sync("preferred"), None)}, absent,
           *two, "--set", A + "podAntiAffinityType=required", "--set", S + "dataDurability=preferred")

    # refusals of the templates
    one = ("dataDurability is ", "instances is 1", "second instance", "Set instances to 2 or more")
    refused("preferred with one instance", one, "--set", S + "dataDurability=preferred")
    refused("required with one instance", one, "--set", S + "dataDurability=required")
    refused("required with two instances", ("dataDurability is required", "instances is 2", "nobody could sign in", "Set dataDurability to preferred", "instances to 3"),
            *two, "--set", S + "dataDurability=required")
    skip = "--skip-schema-validation"
    refused("another word for the spread", ("affinity.podAntiAffinityType must be preferred or required",), *two, "--set", A + "podAntiAffinityType=strict", skip)
    refused("another word for the durability", ("synchronous.dataDurability must be preferred or required",), *two, "--set", S + "dataDurability=yes", skip)

    refused("another word for the method", ("primaryUpdateMethod must be restart or switchover",), *two, "--set", P + "primaryUpdateMethod=failover", skip)

    # schema
    for label, extra in (("another word for the spread", ["--set", A + "podAntiAffinityType=strict"]), ("another word for the durability", ["--set", S + "dataDurability=yes"]),
                         ("another word for the method", ["--set", P + "primaryUpdateMethod=failover"]), ("a topologyKey that is no label key", ["--set", A + "topologyKey=a b"]), ("a topologyKey of 318 characters", ["--set", A + "topologyKey=" + "a" * 318]),
                         ("an unknown key under affinity", ["--set", A + "enablePodAntiAffinity=false"]), ("an unknown key under synchronous", ["--set", S + "number=2"]),
                         ("a number as a word", ["--set-json", S + "dataDurability=1"])):
        rc, _, err = helm(cur, *two, *extra)
        if rc == 0 or "schema" not in err:
            errors.append(f"schema: {label}: not refused by the schema (rc={rc}): {err.strip()[:200]}")
    props = json.loads((CHART / "values.schema.json").read_text())["properties"]["db"]["properties"]["cloudnativepg"]["properties"]
    strings = 0
    for key in ("affinity", "synchronous", "primaryUpdateMethod"):
        bad = sorted({k for k, _ in nodes(props[key]) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
        if bad:
            errors.append(f"the schema of {key} uses {bad}")
        for name, v in nodes({key: props[key]}):
            if isinstance(v, dict) and v.get("type") == "string":
                strings += 1
                if "maxLength" not in v and "enum" not in v:
                    errors.append(f"the schema of {key}: {name} has neither a maxLength nor an enum")
    if strings != 4:
        errors.append(f"self-test: expected 4 string fields in the schema, saw {strings}")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"db.cloudnativepg.affinity, .synchronous and .primaryUpdateMethod: off, {len(cases)} renders (main and second Cluster), refusals and schema hold")
