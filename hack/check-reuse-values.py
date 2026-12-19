#!/usr/bin/env python3
"""CI gate: every chart renders with the values of its previous releases, as `helm upgrade
--reuse-values` gives them.

WHY. With --reuse-values Helm upgrades using the PREVIOUS release's values and does not apply the new
chart's values.yaml defaults. A template that reads a key added since then (e.g. 0.2.6's
`.Values.crdOwnershipBridge.enabled`) fails with a nil pointer, and the upgrade aborts.

WHAT. For each chart and EVERY plain-SemVer release tag from its FIRST_TAG on (read from git, so a release
is covered the moment it is tagged; a hard-coded list stopped at 0.2.7 and never covered helm/keycloak), render the chart with its values.yaml
REPLACED by that tag's values.yaml (exactly the reuse-values shape), and require success. The render
with the chart's own defaults must produce the same kinds, so a defaulted key cannot silently switch a
feature off under reuse-values either.
SELF-TEST: a template reading a key absent from the old values must fail the render.

ALSO. The e2e scripts (hack/e2e/*.sh) must not use `helm upgrade --reuse-values` themselves: it masks chart defaults
and image tags in exactly the runs that are meant to show what the chart does. Each arm keeps its full values in a
file and passes it with `-f` plus a delta. Comment and echo lines are ignored. SELF-TEST: a planted line must be caught.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

# Oldest release a --reuse-values upgrade is supported from, per chart.
FIRST_TAG = {"helm/keycloak-operator": "0.2.4", "helm/keycloak": "0.2.4"}
SETS = {"helm/keycloak-operator": ["--set", "watchNamespaces=kcop"]}


def release_tags(first):
    out = subprocess.run(["git", "tag", "-l"], capture_output=True, text=True, check=True).stdout.split()
    semver = [t for t in out if t.count(".") == 2 and all(p.isdigit() for p in t.split("."))]
    key = lambda t: tuple(int(p) for p in t.split("."))
    tags = sorted((t for t in semver if key(t) >= key(first)), key=key)
    if not tags or tags[0] != first:
        # No tags (a shallow checkout) must fail loudly, never pass with nothing checked.
        sys.exit(f"::error::release tags not found (need {first} and later; is the checkout shallow? fetch-depth: 0)")
    return tags


CHARTS = {chart: release_tags(first) for chart, first in FIRST_TAG.items()}


def render(chart, values_text, extra_template=None):
    work = Path(tempfile.mkdtemp(prefix="reuse-"))
    try:
        dst = work / "c"
        shutil.copytree(chart, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        if values_text is not None:
            (dst / "values.yaml").write_text(values_text)
        if extra_template:
            (dst / "templates" / "zz-selftest.yaml").write_text(extra_template)
        p = subprocess.run(["helm", "template", "r", str(dst), "-n", "kcop", *SETS.get(chart, [])], capture_output=True, text=True)
        return p.returncode, p.stdout, p.stderr
    finally:
        shutil.rmtree(work, ignore_errors=True)


def kinds(out):
    return sorted((d["kind"], d["metadata"]["name"]) for d in yaml.safe_load_all(out) if d)


errors = []


def reuse_values_lines(text):
    """(line number, line) of every line that runs with --reuse-values. Comments and `echo` lines (text printed for the
    reader, e.g. a recipe saying "no --reuse-values") are not uses."""
    return [(n, l.strip()) for n, l in enumerate(text.splitlines(), 1)
            if re.search(r"--reuse-values\b", l) and not l.lstrip().startswith(("#", "echo "))]


planted = "# fine --reuse-values\necho \"no --reuse-values\"\nhm upgrade x y --reuse-values --set a=b\n"
if [n for n, _ in reuse_values_lines(planted)] != [3]:
    sys.exit("::error::self-test: a planted --reuse-values line in an e2e script was not caught; the gate is broken")
scripts = sorted(Path("hack/e2e").glob("*.sh"))
if not scripts:
    sys.exit("::error::no hack/e2e/*.sh found (run from the repo root)")
for script in scripts:
    for n, line in reuse_values_lines(script.read_text()):
        errors.append(f"{script}:{n}: `--reuse-values` in an e2e script (keep the arm's values in a file and pass -f): {line[:120]}")
for chart, tags in CHARTS.items():
    rc, ref, err = render(chart, None)
    if rc != 0:
        errors.append(f"{chart}: does not render with its own defaults: {err.strip()[:300]}")
        continue
    for tag in tags:
        old = subprocess.run(["git", "show", f"{tag}:{chart}/values.yaml"], capture_output=True, text=True)
        if old.returncode != 0:
            errors.append(f"{chart}: cannot read values.yaml at tag {tag}: {old.stderr.strip()[:200]}")
            continue
        sel = render(chart, old.stdout, "{{ if .Values.selfTestKeyAddedLater.enabled }}x{{ end }}\n")
        if sel[0] == 0:
            sys.exit("::error::self-test: a template reading an absent key rendered; the gate is broken")
        rc, out, err = render(chart, old.stdout)
        if rc != 0:
            errors.append(f"{chart}: `helm upgrade --reuse-values` from {tag} would fail: {err.strip()[:300]}")
        elif kinds(out) != kinds(ref):
            errors.append(f"{chart}: under {tag}'s values it renders {kinds(out)} instead of {kinds(ref)}")
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"Checked: each chart renders, with the same objects, under its previous releases' values (--reuse-values); no e2e script ({len(scripts)}) uses --reuse-values.")
