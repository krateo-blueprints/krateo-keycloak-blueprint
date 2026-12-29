#!/usr/bin/env python3
"""Negative control for hack/check-availability.py: a broken template must turn the gate red.

Each mutation is applied to a COPY of the chart and the gate runs against it (CHART_DIR); the gate must exit non-zero. A gate that
stays green on a broken chart checks nothing. The unmutated chart is not run here (hack/check-availability.py does that).
Usage: hack/check-availability-negative.py   (from the repo root; needs helm, git and pyyaml; renders dozens of times per mutation)
"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path

SRC = Path("helm/keycloak")
MUTATIONS = (
    ("the budget no longer allows unhealthy pods to be evicted", "templates/poddisruptionbudget.yaml", "  unhealthyPodEvictionPolicy: AlwaysAllow\n", ""),
    ("the budget allows two pods down", "templates/poddisruptionbudget.yaml", "\n  maxUnavailable: 1\n", "\n  maxUnavailable: 2\n"),
    ("scheduling is rendered under a wrong key", "templates/keycloak.yaml", "  scheduling: {{", "  schedulings: {{"),
    ("the update strategy is rendered under a wrong key", "templates/keycloak.yaml", "    strategy: {{ $strategy }}", "    stratagy: {{ $strategy }}"),
)
failed = []
work = Path(tempfile.mkdtemp(prefix="availability-negative-"))
try:
    for n, (label, rel, old, new) in enumerate(MUTATIONS):
        dst = work / f"m{n}" / "keycloak"
        shutil.copytree(SRC, dst)
        f = dst / rel
        text = f.read_text()
        if text.count(old) != 1:
            failed.append(f"{label}: the text to break was not found exactly once in {rel}")
            continue
        f.write_text(text.replace(old, new))
        p = subprocess.run([sys.executable, "hack/check-availability.py"], env={**os.environ, "CHART_DIR": str(dst)}, capture_output=True, text=True)
        if p.returncode == 0:
            failed.append(f"{label}: the gate stayed GREEN on a broken chart")
        else:
            print(f"red as it must be: {label}")
finally:
    shutil.rmtree(work, ignore_errors=True)
for f in failed:
    print(f"::error::{f}")
if failed:
    sys.exit(1)
print("check-availability negative control: every broken chart turned the gate red")
