#!/usr/bin/env python3
"""CI gate for the availability keys of the Keycloak CR: keycloak.scheduling, keycloak.update, keycloak.podDisruptionBudget.

  scheduling   default, {} and the key ABSENT (an upgrade with --reuse-values from an older release) render no spec.scheduling and
               the default render has the same objects as origin/main when that is available (otherwise a ::notice::, never a
               failure); a value reaches spec.scheduling exactly (an empty list is passed through as given); the schema refuses an
               unknown key, a non-object affinity and a priorityClassName over 253 characters.
  control      the enabled renders differ from the default render (a gate that compared nothing would pass).
  schema       every node uses no if/then/else/anyOf/oneOf/allOf/not, and every string has a maxLength or an enum.
Usage: hack/check-availability.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

from rendered import NEWER_DEFAULTS_OFF, same

import os
CHART = Path(os.environ.get("CHART_DIR", "helm/keycloak"))
PIN = ["--set", "keycloak.image=ghcr.io/krateo-blueprints/krateo-keycloak:pinned-for-this-gate", "--set", "bootstrapAdmin.secret.password=pinned", "--set", "bootstrapAdmin.service.secret.clientSecret=pinned", *NEWER_DEFAULTS_OFF]
errors = []
work = Path(tempfile.mkdtemp(prefix="availability-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *extra):
    p = subprocess.run(["helm", "template", "r", str(chart), "--set", "keycloak.ingress.enabled=false", *PIN, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def kind_of(out, kind):
    return [d for d in yaml.safe_load_all(out) if d and d.get("kind") == kind]


def keycloak_spec(out):
    return kind_of(out, "Keycloak")[0]["spec"]


def nodes(o):
    if isinstance(o, dict):
        for k, v in o.items():
            yield k, v
            yield from nodes(v)
    elif isinstance(o, list):
        for v in o:
            yield from nodes(v)


def strip_key(chart, name, key):
    """A copy of the chart whose values.yaml has no `key` under keycloak: (the key and its comment block removed)."""
    c = stamp(chart, name)
    vp = c / "values.yaml"
    keep, skip = [], False
    for ln in vp.read_text().splitlines():
        if ln.startswith(f"  {key}:"):
            skip = True
            continue
        if skip and (ln.startswith("  #  ") or ln.strip() == "#" or ln.startswith("    ")):
            continue
        skip = False
        keep.append(ln)
    vp.write_text("\n".join(keep) + "\n")
    if key in yaml.safe_load(vp.read_text())["keycloak"]:
        errors.append(f"self-test: {key} was not removed from the stripped copy")
    return c


def refused(chart, label, needle, *extra):
    rc, _, err = helm(chart, *extra)
    if rc == 0 or needle not in err:
        errors.append(f"{label}: expected a refusal containing {needle!r}, got rc={rc} {err.strip()[:200]}")


try:
    cur = stamp(CHART, "cur")
    rc, default, err = helm(cur)
    if rc:
        sys.exit(f"::error::default render failed: {err[:300]}")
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

    # ---- scheduling
    S = "keycloak.scheduling"
    if "scheduling" in keycloak_spec(default):
        errors.append("default render has spec.scheduling")
    rc, empty, _ = helm(cur, "--set-json", f"{S}={{}}")
    if rc or empty != default:
        errors.append("scheduling {} differs from the default render")
    absent = strip_key(CHART, "absent-scheduling", "scheduling")
    rc, gone, err = helm(absent)
    if rc or gone != default:
        errors.append(f"scheduling key absent differs from the default render ({err.strip()[:200]})")
    sched = {
        "priorityClassName": "high",
        "tolerations": [{"key": "dedicated", "operator": "Exists", "effect": "NoSchedule"}],
        "topologySpreadConstraints": [
            {"maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "DoNotSchedule",
             "labelSelector": {"matchLabels": {"app": "keycloak", "app.kubernetes.io/component": "server"}}},
            {"maxSkew": 1, "topologyKey": "topology.kubernetes.io/zone", "whenUnsatisfiable": "ScheduleAnyway",
             "labelSelector": {"matchLabels": {"app": "keycloak", "app.kubernetes.io/component": "server"}}},
        ],
        "affinity": {"podAntiAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": [
            {"topologyKey": "kubernetes.io/hostname", "labelSelector": {"matchLabels": {"app": "keycloak"}}}]}},
    }
    rc, on, err = helm(cur, "--set-json", f"{S}={json.dumps(sched)}")
    if rc:
        errors.append(f"scheduling render failed: {err.strip()[:200]}")
    else:
        if keycloak_spec(on).get("scheduling") != sched:
            errors.append(f"spec.scheduling: got {keycloak_spec(on).get('scheduling')}, want {sched}")
        if on == default:
            errors.append("positive control: the scheduling render equals the default render")
    rc, el, err = helm(cur, "--set-json", f'{S}={{"topologySpreadConstraints":[]}}')
    if rc or keycloak_spec(el).get("scheduling") != {"topologySpreadConstraints": []}:
        errors.append("an empty topologySpreadConstraints list is not passed through as given")
    refused(cur, "unknown scheduling key", "additional", "--set-json", f'{S}={{"nodeSelector":{{}}}}')
    refused(cur, "affinity not an object", "object", "--set-json", f'{S}={{"affinity":"x"}}')
    refused(cur, "priorityClassName too long", "maxLength", "--set", f"{S}.priorityClassName=" + "p" * 254)

    # ---- update
    U = "keycloak.update"
    if "update" in keycloak_spec(default):
        errors.append("default render has spec.update")
    rc, empty, _ = helm(cur, "--set-json", f'{U}={{"strategy":"","revision":""}}')
    if rc or empty != default:
        errors.append("an empty update differs from the default render")
    absent = strip_key(CHART, "absent-update", "update")
    rc, gone, err = helm(absent)
    if rc or gone != default:
        errors.append(f"update key absent differs from the default render ({err.strip()[:200]})")
    for strategy, want in (("RecreateOnImageChange", {"strategy": "RecreateOnImageChange"}), ("Auto", {"strategy": "Auto"})):
        rc, out, err = helm(cur, "--set", f"{U}.strategy={strategy}")
        if rc or keycloak_spec(out).get("update") != want or out == default:
            errors.append(f"update.strategy={strategy}: got {keycloak_spec(out).get('update') if not rc else err.strip()[:200]}, want {want}")
    rc, out, err = helm(cur, "--set", f"{U}.strategy=Explicit", "--set", f"{U}.revision=r1")
    if rc or keycloak_spec(out).get("update") != {"strategy": "Explicit", "revision": "r1"}:
        errors.append(f"update Explicit with a revision: {keycloak_spec(out).get('update') if not rc else err.strip()[:200]}")
    refused(cur, "Explicit without a revision", "keycloak.update.revision is required", "--set", f"{U}.strategy=Explicit")
    refused(cur, "a revision without a strategy", "silently do nothing", "--set", f"{U}.revision=r1")
    refused(cur, "a revision with Auto", "silently do nothing", "--set", f"{U}.strategy=Auto", "--set", f"{U}.revision=r1")
    refused(cur, "an unknown strategy", "Recreate", "--set", f"{U}.strategy=Rolling")
    refused(cur, "an unknown update key", "additional", "--set", f"{U}.scheduling.x=1")

    # ---- podDisruptionBudget
    P = "keycloak.podDisruptionBudget"
    if kind_of(default, "PodDisruptionBudget"):
        errors.append("default render has a PodDisruptionBudget")
    absent = strip_key(CHART, "absent-pdb", "podDisruptionBudget")
    rc, gone, err = helm(absent)
    if rc or gone != default:
        errors.append(f"podDisruptionBudget key absent differs from the default render ({err.strip()[:200]})")
    rc, off, _ = helm(cur, "--set", f"{P}.enabled=false")
    if rc or off != default:
        errors.append("podDisruptionBudget.enabled=false differs from the default render")
    for n, extra in (("one instance", []), ("two instances", ["--set", "keycloak.instances=2"]), ("a renamed Keycloak", ["--set", "keycloak.name=kc2"])):
        rc, out, err = helm(cur, "--set", f"{P}.enabled=true", *extra)
        pdbs = kind_of(out, "PodDisruptionBudget") if not rc else []
        if rc or len(pdbs) != 1:
            errors.append(f"PodDisruptionBudget not rendered for {n}: {err.strip()[:200]}")
            continue
        name = "kc2" if "keycloak.name=kc2" in extra else "keycloak"
        spec = pdbs[0]["spec"]
        want = {"app": "keycloak", "app.kubernetes.io/managed-by": "keycloak-operator", "app.kubernetes.io/instance": name, "app.kubernetes.io/component": "server"}
        if spec.get("maxUnavailable") != 1 or "minAvailable" in spec:
            errors.append(f"PodDisruptionBudget for {n}: want maxUnavailable 1 and no minAvailable, got {spec}")
        if spec.get("unhealthyPodEvictionPolicy") != "AlwaysAllow":
            errors.append(f"PodDisruptionBudget for {n}: unhealthyPodEvictionPolicy is not AlwaysAllow")
        if spec.get("selector", {}).get("matchLabels") != want:
            errors.append(f"PodDisruptionBudget for {n}: selector {spec.get('selector')} != {want}")
        if pdbs[0]["apiVersion"] != "policy/v1":
            errors.append("PodDisruptionBudget is not policy/v1")
        if out == default:
            errors.append("positive control: the PodDisruptionBudget render equals the default render")
    refused(cur, "unknown podDisruptionBudget key", "additional", "--set", f"{P}.minAvailable=1")
    refused(cur, "non-boolean enabled", "boolean", "--set-string", f"{P}.enabled=yes")

    # ---- schema
    schema = json.loads((CHART / "values.schema.json").read_text())["properties"]["keycloak"]["properties"]
    for key in ("scheduling", "update", "podDisruptionBudget"):
        node = schema[key]
        bad = sorted({k for k, _ in nodes(node) if k in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not")})
        if bad:
            errors.append(f"the {key} schema node uses {bad}")
        for k, v in nodes(node):
            if isinstance(v, dict) and v.get("type") == "string" and "maxLength" not in v and "enum" not in v:
                errors.append(f"a string in the {key} schema has no maxLength: {v}")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("availability keys: defaults, renders, refusals and schema hold")
