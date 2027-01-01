#!/usr/bin/env python3
"""CI gate: every value the chart writes as a block of YAML arrives whole or stops the render.

  whole    with ordinary text, and with a text of several lines (also ended by U+2028 and U+2029), each value reaches its object exactly as given, and
           the rest of the object stays as it is.
  refusal  with a control character in its text each value stops the render, naming its key (the schema is skipped, so the template is
           what is tested). For keycloak.networkPolicy the text is tried in every place that takes one.
  accepted with the schema on: label values may be empty, label keys may have a prefix, IPv4 and IPv6 ranges.
  schema   the same control characters in keycloak.networkPolicy are refused by the schema, except in a matchLabels key, which it does not describe
           (the template stops that one).
  source   toYaml on a value is used in the helper "keycloak.yaml" only, and every key given to that helper is covered here.
Usage: hack/check-whole-values.py [CHART_DIR]   (from the repo root; needs helm >= 3.16 and pyyaml)
"""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/keycloak")
CONTROL = ["\x7f", "\x80", "\x85"]  # YAML loses the first two and turns the third into a space
LINES = "x\ny\u2028other: 1\n- z: '2'\u2029#\"end"  # an ordinary line end, then the ones only YAML knows
errors = []


def peers(t):
    return {
        "http": [{"namespaceSelector": {"matchLabels": {"example.org/team": t}}, "podSelector": {"matchLabels": {"app": "a"}}}],
        "https": [{"podSelector": {"matchExpressions": [{"key": "app", "operator": "In", "values": [t]}]}}],
    }


def policy(peer):
    return {"http": [peer], "https": [{"podSelector": {"matchLabels": {"app": "a"}}}]}


# key -> (kind, field of its spec, value with the text t in it)
KEYS = {
    "keycloak.networkPolicy": ("Keycloak", "networkPolicy", peers),
    "keycloak.additionalOptions": ("Keycloak", "additionalOptions", lambda t: [{"name": "metrics-enabled", "value": "true"}, {"name": "shutdown-delay", "value": "5s"}, {"name": "spi-connections-http-client--default--establish-connection-timeout-millis", "value": "5000"}, {"name": "example", "value": t}]),
    "keycloak.scheduling": ("Keycloak", "scheduling", lambda t: {"priorityClassName": "a", "tolerations": [{"key": "k", "operator": "Equal", "value": t}]}),
    "keycloak.startupProbe": ("Keycloak", "startupProbe", lambda t: {"failureThreshold": 3, "periodSeconds": t}),
    "keycloak.resources": ("Keycloak", "resources", lambda t: {"requests": {"cpu": t, "memory": "1Gi"}}),
    "db.cloudnativepg.resources": ("Cluster", "resources", lambda t: {"requests": {"cpu": t, "memory": "1Gi"}}),
}
NP = "keycloak.networkPolicy"
PLACES = {
    "a matchLabels key": lambda t: policy({"podSelector": {"matchLabels": {"a" + t: "b"}}}),
    "a matchLabels value": lambda t: policy({"namespaceSelector": {"matchLabels": {"a": "b" + t}}}),
    "a matchExpressions key": lambda t: policy({"podSelector": {"matchExpressions": [{"key": "a" + t, "operator": "Exists"}]}}),
    "a matchExpressions value": lambda t: policy({"podSelector": {"matchExpressions": [{"key": "a", "operator": "NotIn", "values": ["b" + t]}]}}),
    "a cidr": lambda t: policy({"ipBlock": {"cidr": "10.0.0.0/8" + t}}),
    "an except": lambda t: policy({"ipBlock": {"cidr": "10.0.0.0/8", "except": ["10.1.0.0/16" + t]}}),
}
VALID = {
    "http": [
        {"podSelector": {"matchLabels": {"a": "", "example.org/Name_1.x": "V-1_2.z"}}, "namespaceSelector": {}},
        {"ipBlock": {"cidr": "10.0.0.0/8", "except": ["10.1.0.0/16"]}},
        {"ipBlock": {"cidr": "2001:db8:0000:0000:0000:0000:0000:0001/128"}},
        {"ipBlock": {"cidr": "::/0"}},
    ],
    "management": [{"podSelector": {"matchExpressions": [
        {"key": "a", "operator": "In", "values": ["", "b"]},
        {"key": "x-y.example.org/" + "k" * 63, "operator": "NotIn", "values": ["v" * 63]},
        {"key": "7", "operator": "Exists"},
        {"key": "kubernetes.io/metadata.name", "operator": "DoesNotExist"}]}}],
}


def nested(key, value):
    for part in reversed(key.split(".")):
        value = {part: value}
    return value


with tempfile.TemporaryDirectory() as work:
    chart = Path(work, "chart")
    shutil.copytree(CHART, chart)
    cy = chart / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))

    def render(values, schema):
        f = Path(work, "values.yaml")
        f.write_text(json.dumps(values))  # ASCII: every other character is an escape
        p = subprocess.run(["helm", "template", "r", str(chart), "-n", "example", "-f", str(f), *([] if schema else ["--skip-schema-validation"])],
                           capture_output=True, text=True)
        return p.returncode, p.stdout, p.stderr

    def arrives(label, key, value, schema):
        kind, field, _ = KEYS[key]
        rc, out, err = render(nested(key, value), schema)
        try:
            specs = [d["spec"] for d in yaml.safe_load_all(out) if d and d.get("kind") == kind] if rc == 0 else []
        except yaml.YAMLError as e:
            specs, err = [], str(e)
        got = [s.get(field) for s in specs]
        if got != [value]:
            errors.append(f"whole: {label}: {key} is not what was given: {got} {err.strip()[:200]}")
        return [sorted(s) for s in specs]

    def stops(label, key, value):
        rc, _, err = render(nested(key, value), False)
        if rc == 0 or f"{key} cannot be written as YAML" not in err:
            errors.append(f"refusal: {label}: expected the render to stop naming {key}, got rc={rc} {err.strip()[:200]}")

    for key, (_, _, value) in KEYS.items():
        plain = arrives("ordinary text", key, value("abc"), False)
        if arrives("several lines", key, value(LINES), False) != plain:
            errors.append(f"whole: several lines: {key} changes the other fields of the object")
        for c in CONTROL:
            stops(f"{key} with {c!r}", key, value("a" + c + "b"))
    for place, value in PLACES.items():
        stops(f"{place}", NP, value(CONTROL[0]))
        rc, _, err = render(nested(NP, value(CONTROL[0])), True)
        if rc == 0 or (place != "a matchLabels key" and "/keycloak/networkPolicy/" not in err):
            errors.append(f"schema: {place} with a control character was not refused as expected: rc={rc} {err.strip()[:200]}")
    arrives("everything Kubernetes accepts", NP, VALID, True)

used = set()
for f in sorted((CHART / "templates").rglob("*")):
    if f.is_file():
        text = re.sub(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", "", f.read_text(), flags=re.S)
        used |= set(re.findall(r'include "keycloak\.yaml" \(dict "key" "([^"]+)"', text))
        n = len(re.findall(r"\btoYaml\b", text))
        if n != (1 if f.name == "_helpers.tpl" else 0):
            errors.append(f"source: {f.name} uses toYaml {n} time(s): write values with the helper keycloak.yaml")
if used != set(KEYS):
    errors.append(f"source: keys given to the helper and keys covered here differ: {sorted(used ^ set(KEYS))}")

for e in errors:
    print("::error::" + e)
if errors:
    sys.exit(1)
print(f"Checked: {len(KEYS)} values arrive whole or stop the render, naming their key.")
