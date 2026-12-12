#!/usr/bin/env python3
"""CI gate for the default Krateo Keycloak image and spec.startOptimized.

The operator starts a custom image with --optimized and then ignores every build-time option in the
Keycloak CR. The Krateo image is built for the root path, so:
  1. default                         -> image is the Krateo image pinned tag@digest; startOptimized true
  2. relativePath /keycloak          -> startOptimized false (http-relative-path is a build-time option)
  3. startOptimized=true + relativePath -> render refused, naming both keys
  4. startOptimized=false at the root   -> false (explicit wins)
  5. override image, root path          -> image passes through, startOptimized unset (operator default)
  6. override image + relativePath      -> startOptimized false
  7. the Krateo image always repeats metrics-enabled=true in additionalOptions (optimized or not: the operator creates the
     ServiceMonitor from the CR's options, and an unoptimized start loses the baked option), once, unless the user set it
     (kept unchanged); not added for another image
  8. startupProbe set                   -> rendered into spec.startupProbe; unset by default
  9. self-test: a default render with startOptimized stripped is detected by the case-1 check
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/keycloak")
DEFAULT = "ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.2@sha256:7be78c9e0a204f112e0411b0fa3b72dacc027dff2c0e13c938d7b7684f9e4f6d"
REL = ["--set", "keycloak.http.relativePath=/keycloak", "--set", "keycloak.hostname=https://portal.example.com/keycloak"]


def render(*args):
    work = Path(tempfile.mkdtemp(prefix="image-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        p = subprocess.run(["helm", "template", "t", str(dst), *args], capture_output=True, text=True)
        spec = None
        if p.returncode == 0:
            spec = next(d for d in yaml.safe_load_all(p.stdout) if d and d.get("kind") == "Keycloak")["spec"]
        return p.returncode, spec, p.stderr
    finally:
        shutil.rmtree(work, ignore_errors=True)


def case1_ok(spec):
    return spec.get("image") == DEFAULT and spec.get("startOptimized") is True


errors = []

rc, spec, err = render()
if rc != 0 or not case1_ok(spec):
    errors.append(f"default must render the pinned Krateo image with startOptimized true (rc={rc}): {spec and (spec.get('image'), spec.get('startOptimized'))} {err.strip()[:200]}")
elif "startupProbe" in spec:
    errors.append("default must not render startupProbe")
if rc == 0 and case1_ok({k: v for k, v in spec.items() if k != "startOptimized"}):
    errors.append("self-test: stripping startOptimized was NOT detected")
if not re.fullmatch(r"ghcr\.io/krateo-blueprints/krateo-keycloak:[0-9.]+-[0-9.]+@sha256:[0-9a-f]{64}", DEFAULT):
    errors.append("self-test: DEFAULT is not tag@digest")

rc, spec, err = render(*REL)
if rc != 0 or spec.get("startOptimized") is not False or spec.get("image") != DEFAULT:
    errors.append(f"relativePath must render startOptimized false (rc={rc}): {spec and spec.get('startOptimized')} {err.strip()[:200]}")

rc, spec, err = render("--set", "keycloak.startOptimized=true", *REL)
if rc == 0 or "keycloak.startOptimized=true cannot be combined with keycloak.http.relativePath" not in err:
    errors.append(f"startOptimized=true with relativePath must be refused (rc={rc}): {err.strip()[:200]}")

rc, spec, err = render("--set", "keycloak.startOptimized=false")
if rc != 0 or spec.get("startOptimized") is not False:
    errors.append(f"explicit startOptimized=false must render false (rc={rc}): {err.strip()[:200]}")

OVR = "registry.example.com/kc/custom:1.0"
rc, spec, err = render("--set", f"keycloak.image={OVR}")
if rc != 0 or spec.get("image") != OVR or "startOptimized" in spec:
    errors.append(f"override image must pass through with startOptimized unset (rc={rc}): {spec and (spec.get('image'), spec.get('startOptimized'))} {err.strip()[:200]}")

rc, spec, err = render("--set", f"keycloak.image={OVR}", *REL)
if rc != 0 or spec.get("image") != OVR or spec.get("startOptimized") is not False:
    errors.append(f"override image with relativePath must render startOptimized false (rc={rc}): {err.strip()[:200]}")

def metrics(spec):
    return [o for o in (spec.get("additionalOptions") or []) if o.get("name") == "metrics-enabled"]

rc, spec, err = render(*REL)
if rc != 0 or metrics(spec) != [{"name": "metrics-enabled", "value": "true"}]:
    errors.append(f"unoptimized Krateo image must repeat metrics-enabled=true once (rc={rc}): {spec and metrics(spec)}")
rc, spec, err = render(*REL, "--set", "keycloak.additionalOptions[0].name=metrics-enabled", "--set-string", "keycloak.additionalOptions[0].value=false")
if rc != 0 or metrics(spec) != [{"name": "metrics-enabled", "value": "false"}]:
    errors.append(f"a user's metrics-enabled must not be overridden or duplicated (rc={rc}): {spec and metrics(spec)}")
rc, spec, err = render(*REL, "--set", "keycloak.startOptimized=false")
if rc != 0 or len(metrics(spec)) != 1:
    errors.append(f"explicit startOptimized=false must repeat metrics-enabled once (rc={rc})")
rc, spec, err = render()
if rc != 0 or spec.get("startOptimized") is not True or metrics(spec) != [{"name": "metrics-enabled", "value": "true"}]:
    errors.append(f"optimized Krateo image at the root must repeat metrics-enabled=true once (rc={rc}): {spec and metrics(spec)}")
rc, spec, err = render("--set", "keycloak.additionalOptions[0].name=metrics-enabled", "--set-string", "keycloak.additionalOptions[0].value=false")
if rc != 0 or metrics(spec) != [{"name": "metrics-enabled", "value": "false"}]:
    errors.append(f"optimized: a user's metrics-enabled must not be overridden or duplicated (rc={rc}): {spec and metrics(spec)}")
rc, spec, err = render("--set", "keycloak.startOptimized=true")
if rc != 0 or len(metrics(spec)) != 1:
    errors.append(f"explicit startOptimized=true must repeat metrics-enabled once (rc={rc})")
for desc, a in (("override image, root", ["--set", f"keycloak.image={OVR}"]), ("override image", ["--set", f"keycloak.image={OVR}", *REL])):
    rc, spec, err = render(*a)
    if rc != 0 or metrics(spec):
        errors.append(f"{desc}: metrics-enabled must not be added (rc={rc}): {spec and metrics(spec)}")
# Negative control: the pre-fix template (metrics-enabled only on an unoptimized start) must FAIL the optimized check.
_orig = Path("helm/keycloak/templates/keycloak.yaml")
_fixed = _orig.read_text()
_mut = _fixed.replace("{{- if $krateoImg }}\n  {{- $hasMetrics", '{{- if and $krateoImg (eq $eff "false") }}\n  {{- $hasMetrics')
if _mut == _fixed:
    errors.append("self-test: the mutant did not change the template (anchor drifted)")
else:
    try:
        _orig.write_text(_mut)
        rc, spec, err = render()
        if rc != 0 or metrics(spec) == [{"name": "metrics-enabled", "value": "true"}]:
            errors.append("self-test: the pre-fix template (unoptimized only) was NOT detected by the optimized check")
    finally:
        _orig.write_text(_fixed)

rc, spec, err = render("--set", "keycloak.startupProbe.failureThreshold=900", "--set", "keycloak.startupProbe.periodSeconds=2")
if rc != 0 or spec.get("startupProbe") != {"failureThreshold": 900, "periodSeconds": 2}:
    errors.append(f"startupProbe must render into spec.startupProbe (rc={rc}): {spec and spec.get('startupProbe')} {err.strip()[:200]}")

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("Checked the image: default is the pinned Krateo image (tag@digest) started optimized; relativePath starts unoptimized; "
      "metrics-enabled=true repeated for the Krateo image (optimized or not; the pre-fix template is detected); explicit true + relativePath refused; override image passes through; startupProbe rendered; self-test detects a missing startOptimized.")
