#!/usr/bin/env python3
"""CI gate: every right of the operator is written down in this chart.

Each RoleBinding and ClusterRoleBinding of keycloak-operator names a role the chart itself renders. Upstream's file also binds the cluster's
built-in role `view`; the operator does not use it, so the chart leaves it out (VENDOR.md, 5). A bump that copies it back is red here.
SELF-TEST: the binding put back, and a role taken away, must both be found.
"""
import copy, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml


def render():
    with tempfile.TemporaryDirectory() as tmp:
        dst = Path(tmp) / "c"
        shutil.copytree("helm/keycloak-operator", dst)
        chart = dst / "Chart.yaml"
        chart.write_text(chart.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        p = subprocess.run(["helm", "template", "r", str(dst), "-n", "kcop"], capture_output=True, text=True)
        if p.returncode:
            sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
        return [d for d in yaml.safe_load_all(p.stdout) if d]


def foreign(docs):
    own = {(d["kind"], d["metadata"]["name"]) for d in docs if d["kind"] in ("Role", "ClusterRole")}
    bindings = [d for d in docs if d["kind"] in ("RoleBinding", "ClusterRoleBinding")]
    return len(bindings), [f'{d["metadata"]["name"]} -> {d["roleRef"]["name"]}' for d in bindings if (d["roleRef"]["kind"], d["roleRef"]["name"]) not in own]


docs = render()
n, bad = foreign(docs)
if n < 5:
    sys.exit(f"::error::only {n} bindings found: the check looks at the wrong thing")
if bad:
    sys.exit(f"::error::a binding names a role this chart does not bring: {bad}")
back = copy.deepcopy(next(d for d in docs if d["kind"] == "RoleBinding"))
back["metadata"]["name"], back["roleRef"]["name"] = "back", "view"
if foreign(docs + [back])[1] != ["back -> view"]:
    sys.exit("::error::self-test: the binding put back was not found")
gone = next(d for d in docs if d["kind"] == "ClusterRole")
if not foreign([d for d in docs if d is not gone])[1]:
    sys.exit("::error::self-test: a role taken away was not found")
print(f"ok: {n} bindings, each to a role of this chart; both self-tests found their fault")
