#!/usr/bin/env python3
"""Negative control for hack/check-db-instances.py: a broken chart must turn the gate red, and for the expected reason.

Each mutation is applied to a COPY of the chart and the gate runs against it (CHART_DIR); it must exit non-zero and name what is broken. The
unmutated copy runs first and must be green, otherwise red would prove nothing.
Usage: hack/check-db-instances-negative.py   (from the repo root; needs helm, git and pyyaml; renders dozens of times per mutation)
"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path

SRC = Path("helm/keycloak")
H, M, R, V = "templates/_helpers.tpl", "templates/cluster-cnpg.yaml", "templates/cluster-recovery-cnpg.yaml", "values.schema.json"
MUTATIONS = (  # what is broken, file, old, new, what the gate must say
    ("nothing", None, None, None, None),
    ("required is accepted with two instances", H, '(eq $word "required") (lt $n 3)', '(eq $word "required") (lt $n 2)', "required with two instances: NOT refused"),
    ("synchronous is accepted with one instance", H, "{{- if and $word (lt $n 2) -}}", "{{- if and $word (lt $n 1) -}}", "preferred with one instance: NOT refused"),
    ("two standbys have to confirm", H, "      number: 1\n", "      number: 2\n", "synchronous preferred, two: expected"),
    ("the durability word is lost", H, "      dataDurability: {{ $word | quote }}\n", "", "synchronous preferred, two: expected"),
    ("the spread is rendered under a wrong key", H, "    podAntiAffinityType: {{ . | quote }}", "    podAntiAffinity: {{ . | quote }}", "required: expected"),
    ("the place is lost", H, "    topologyKey: {{ . | quote }}\n", "", "preferred over zones: expected"),
    ("an empty key renders a block", H, "{{- if or $type $a.topologyKey }}", "{{- if true }}", "off (default, 1 instance(s)): expected"),
    ("the main Cluster has no spread", M, '  {{- include "keycloak.dbAffinity" (dict "c" .Values.db.cloudnativepg) }}\n', "", "required: expected"),
    ("the second Cluster has no spread", R, '  {{- include "keycloak.dbAffinity" (dict "c" $c) }}\n', "", "required, with a second Cluster: expected"),
    ("the second Cluster is not synchronous", R, '  {{- include "keycloak.dbSynchronous" (dict "c" $c) }}\n', "", "synchronous preferred, two, with a second Cluster: expected"),
    ("the update method is lost on the main Cluster", M, '  {{- include "keycloak.dbPrimaryUpdateMethod" (dict "c" .Values.db.cloudnativepg) }}\n', "", "switchover: expected"),
    ("the update method is lost on the second Cluster", R, '  {{- include "keycloak.dbPrimaryUpdateMethod" (dict "c" $c) }}\n', "", "switchover, with a second Cluster: expected"),
    ("the schema takes any word", V, '"dataDurability": { "type": "string", "enum": ["", "preferred", "required"]', '"dataDurability": { "type": "string", "maxLength": 9', "schema: another word for the durability"),
)
failed = []
work = Path(tempfile.mkdtemp(prefix="db-instances-negative-"))
try:
    for n, (label, rel, old, new, says) in enumerate(MUTATIONS):
        dst = work / f"m{n}" / "keycloak"
        shutil.copytree(SRC, dst)
        if rel:
            text = (dst / rel).read_text()
            if text.count(old) != 1:
                failed.append(f"{label}: the text to break was found {text.count(old)} times in {rel}, not once")
                continue
            (dst / rel).write_text(text.replace(old, new))
        p = subprocess.run([sys.executable, "hack/check-db-instances.py"], env={**os.environ, "CHART_DIR": str(dst)}, capture_output=True, text=True)
        if rel is None:
            if p.returncode:
                sys.exit(f"::error::the gate is red on the unbroken chart, so the control proves nothing:\n{p.stdout}{p.stderr}")
            print("green as it must be: the unbroken chart")
        elif p.returncode == 0:
            failed.append(f"{label}: the gate stayed GREEN on a broken chart")
        elif says not in p.stdout:
            failed.append(f"{label}: red, but for another reason: {(p.stdout + p.stderr)[:400]}")
        else:
            print(f"red as it must be: {label}")
finally:
    shutil.rmtree(work, ignore_errors=True)
for f in failed:
    print(f"::error::{f}")
if failed:
    sys.exit(1)
print(f"check-db-instances negative control: {len(MUTATIONS) - 1} broken charts, each red for its own reason")
