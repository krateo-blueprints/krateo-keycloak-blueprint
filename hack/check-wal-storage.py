#!/usr/bin/env python3
"""CI gate for db.cloudnativepg.walStorage: a separate WAL volume for the Keycloak database (CNPG spec.walStorage).

  off      the default, an empty size, and the whole key ABSENT (an upgrade with --reuse-values from an older release) render no
           spec.walStorage on the main Cluster. A default render that differs from origin/main is a ::notice::, never a failure
           (a wanted default change must not be blocked); hard: no walStorage appears in a default render.
  on       size (and storageClass) reach spec.walStorage exactly; size alone renders no storageClass; the restored Cluster
           (db.cloudnativepg.recovery) gets the same block.
  refusal  storageClass without size fails the render naming both keys; the schema refuses a size that is no quantity, an unknown
           key under walStorage, and a non-string storageClass.
  schema   the node uses no if/then/else/anyOf/oneOf/allOf/not.
Usage: hack/check-wal-storage.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import same

CHART = Path("helm/keycloak")
W = "db.cloudnativepg.walStorage."
API = ["--api-versions", "barmancloud.cnpg.io/v1/ObjectStore"]
S3 = ["--set", "db.cloudnativepg.backup.objectStore.enabled=true", "--set", "db.cloudnativepg.backup.objectStore.destinationPath=s3://example-bucket/kc",
      "--set", "db.cloudnativepg.backup.objectStore.s3.accessKeyId.name=creds", "--set", "db.cloudnativepg.backup.objectStore.s3.accessKeyId.key=ID",
      "--set", "db.cloudnativepg.backup.objectStore.s3.secretAccessKey.name=creds", "--set", "db.cloudnativepg.backup.objectStore.s3.secretAccessKey.key=SECRET"]
REC = ["--set", "db.cloudnativepg.recovery.enabled=true", "--set", "db.cloudnativepg.recovery.clusterName=keycloak-db-restored",
       "--set", "db.cloudnativepg.recovery.imageName=ghcr.io/example/postgresql:18.6-system-trixie"]
PIN = ["--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned"]
errors = []
work = Path(tempfile.mkdtemp(prefix="walstorage-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra, schema=True):
    args = ["helm", "template", "r", str(chart), "--set", "keycloak.ingress.enabled=false", *PIN, *API, *extra]
    if not schema:
        args.append("--skip-schema-validation")
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def clusters(out):
    return {d["metadata"]["name"]: d for d in yaml.safe_load_all(out) if d and d.get("kind") == "Cluster"}


def walstorage(chart, *extra):
    rc, out, err = helm(chart, *extra)
    if rc:
        errors.append(f"render failed {extra}: {err.strip()[:200]}")
        return {}
    return {n: c["spec"].get("walStorage") for n, c in clusters(out).items()}


def refused(label, needle, *extra, schema=True):
    rc, _, err = helm(cur, *extra, schema=schema)
    if rc == 0 or needle not in err:
        errors.append(f"{label}: expected a refusal containing {needle!r}, got rc={rc} {err.strip()[:200]}")


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


try:
    cur = stamp(CHART, "cur")

    # off
    for label, extra in (("default", []), ("size empty", ["--set", W + "size="]), ("size empty, class empty", ["--set", W + "size=", "--set", W + "storageClass="])):
        w = walstorage(cur, *extra)
        if w != {"keycloak-db": None}:
            errors.append(f"off ({label}): the main Cluster has walStorage {w}")
    # the whole key absent from values (an upgrade with --reuse-values from an older release)
    absent = work / "absent"
    shutil.copytree(cur, absent)
    vp = absent / "values.yaml"
    v = yaml.safe_load(vp.read_text())
    v["db"]["cloudnativepg"].pop("walStorage")
    vp.write_text(yaml.safe_dump(v))
    if walstorage(absent) != {"keycloak-db": None}:
        errors.append("off (key absent): the main Cluster has walStorage")
    print("off: the default, an empty size and an absent key render no walStorage")

    # the default render against origin/main: a notice, never a failure
    r = subprocess.run("git archive origin/main helm/keycloak | tar -x -C " + str(work), shell=True, capture_output=True, text=True)
    if r.returncode == 0:
        shutil.move(str(work / "helm" / "keycloak"), str(work / "old-src"))
        old = stamp(work / "old-src", "old")
        po, pn = helm(old), helm(cur)
        if po[0] or pn[0]:
            errors.append(f"default vs origin/main: render failed {po[2][:100]} {pn[2][:100]}")
        elif not same(po[1], pn[1]):
            print("::notice::the default render differs from origin/main (a wanted default change is allowed; the hard check is that no walStorage appears)")
        else:
            print(f"default render: the same objects as origin/main ({len(pn[1])} bytes)")
    else:
        print("::notice::origin/main not available here; the comparison with it was skipped")

    # on
    w = walstorage(cur, "--set", W + "size=2Gi", "--set", W + "storageClass=fast")
    if w != {"keycloak-db": {"size": "2Gi", "storageClass": "fast"}}:
        errors.append(f"on: size and storageClass did not reach spec.walStorage: {w}")
    w = walstorage(cur, "--set", W + "size=2Gi")
    if w != {"keycloak-db": {"size": "2Gi"}}:
        errors.append(f"on: size alone rendered {w}")
    w = walstorage(cur, "--set", W + "size=2Gi", "--set", W + "storageClass=fast", *S3, *REC)
    if w != {"keycloak-db": {"size": "2Gi", "storageClass": "fast"}, "keycloak-db-restored": {"size": "2Gi", "storageClass": "fast"}}:
        errors.append(f"on: the main and the restored Cluster do not both carry walStorage: {w}")
    w = walstorage(cur, *S3, *REC)
    if w != {"keycloak-db": None, "keycloak-db-restored": None}:
        errors.append(f"off with recovery: a Cluster has walStorage: {w}")
    print("on: size and storageClass reach spec.walStorage on the main and the restored Cluster")

    # refusal
    refused("storageClass without size", "walStorage.storageClass is set but db.cloudnativepg.walStorage.size is empty", "--set", W + "storageClass=fast")
    refused("size not a quantity", "does not match pattern", "--set", W + "size=big")
    refused("unknown key", "additional properties", "--set", W + "extra=x")
    refused("class not a string", "got", "--set-json", "db.cloudnativepg.walStorage.storageClass=5")
    print("refusal: a class without size, a size that is no quantity, an unknown key and a non-string class")

    # schema: no conditionals
    node = json.loads((CHART / "values.schema.json").read_text())["properties"]["db"]["properties"]["cloudnativepg"]["properties"]["walStorage"]
    bad = {"if", "then", "else", "anyOf", "oneOf", "allOf", "not"} & set(nodes(node))
    if bad:
        errors.append(f"schema: walStorage uses {sorted(bad)}")
    # positive control: the check can fail
    if not ({"if"} & set(nodes({"if": {}}))):
        errors.append("self-test: the conditional detector found nothing in a node that has one")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    print("\n".join("::error::" + e for e in errors))
    sys.exit(1)
print("Checked db.cloudnativepg.walStorage: off, on (main and restored Cluster), refusals, closed schema without conditionals.")
