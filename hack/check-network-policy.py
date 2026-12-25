#!/usr/bin/env python3
"""CI gate for keycloak.networkPolicy: who may connect to the Keycloak pods, through the operator's own NetworkPolicy
(spec.networkPolicy of the Keycloak CR).

  off      the default ({}), an absent key and empty lists render no spec.networkPolicy at all (the operator's policy, open to every source, stays).
  render   http, https and management lists reach spec.networkPolicy exactly as given (selectors, ipBlock with except, matchExpressions);
           a list left empty is not rendered (an empty list means every source).
  refusal  an empty peer {} and an ipBlock together with a selector fail the render naming the key and the entry number (template, schema skipped);
           the schema refuses an empty peer, an unknown field in a peer or in networkPolicy, a bad operator, an over-long string, a peer that is not an object.
  schema   the node uses no if/then/else/anyOf/oneOf/allOf/not.
Usage: hack/check-network-policy.py   (from the repo root; needs helm and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/keycloak")
errors = []
work = Path(tempfile.mkdtemp(prefix="np-"))
NP = "keycloak.networkPolicy"


def stamp():
    dst = work / "chart"
    shutil.copytree(CHART, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, values=None, *extra, schema=True):
    args = ["helm", "template", "r", str(chart), "--set", "keycloak.ingress.enabled=false", *extra]
    if values is not None:
        f = work / f"v{len(list(work.glob('v*.yaml')))}.yaml"
        f.write_text(yaml.safe_dump(values))
        args += ["-f", str(f)]
    if not schema:
        args.append("--skip-schema-validation")
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def cr(out):
    for d in yaml.safe_load_all(out):
        if d and d.get("kind") == "Keycloak":
            return d


def refused(chart, label, needle, values, schema=True):
    rc, _, err = helm(chart, values, schema=schema)
    if rc == 0 or needle not in err:
        errors.append(f"{label}: expected a refusal containing {needle!r}, got rc={rc} {err.strip()[:200]}")


GW = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "example-gateway"}}, "podSelector": {"matchLabels": {"app.kubernetes.io/name": "example-gateway"}}}
IPB = {"ipBlock": {"cidr": "10.0.0.0/8", "except": ["10.1.0.0/16"]}}
EXPR = {"podSelector": {"matchExpressions": [{"key": "app", "operator": "In", "values": ["example-scraper"]}]}}
try:
    chart = stamp()
    # off
    for label, v in (("default", None), ("empty map", {"keycloak": {"networkPolicy": {}}}),
                     ("empty lists", {"keycloak": {"networkPolicy": {"http": [], "https": [], "management": []}}})):
        rc, out, err = helm(chart, v)
        k = cr(out) if rc == 0 else None
        if k is None or "networkPolicy" in k["spec"]:
            errors.append(f"off: {label}: spec.networkPolicy must be absent (rc={rc} {err[:150]})")
    # render
    given = {"http": [GW, IPB], "management": [EXPR]}
    rc, out, err = helm(chart, {"keycloak": {"networkPolicy": {**given, "https": []}}})
    k = cr(out) if rc == 0 else None
    if k is None or k["spec"].get("networkPolicy") != given:
        errors.append(f"render: spec.networkPolicy is not what was given: {None if k is None else k['spec'].get('networkPolicy')} {err[:150]}")
    # the other CR fields are untouched by the key (same CR minus networkPolicy)
    rc0, out0, _ = helm(chart)
    k0 = cr(out0)
    if k and k0:
        k2 = json.loads(json.dumps(k)); k2["spec"].pop("networkPolicy", None)
        if k2 != k0:
            errors.append("render: the Keycloak CR differs from the default one in more than spec.networkPolicy")
    # refusals by the template (schema skipped), naming the key
    refused(chart, "empty peer", f"{NP}.http, entry number 2 is an empty peer", {"keycloak": {"networkPolicy": {"http": [GW, {}]}}}, schema=False)
    refused(chart, "empty peer on management", f"{NP}.management, entry number 1 is an empty peer", {"keycloak": {"networkPolicy": {"management": [{}]}}}, schema=False)
    refused(chart, "ipBlock with a selector", f"{NP}.https, entry number 1 combines ipBlock with a selector",
            {"keycloak": {"networkPolicy": {"https": [{**IPB, "podSelector": {"matchLabels": {"a": "b"}}}]}}}, schema=False)
    refused(chart, "ipBlock with a namespace selector", f"{NP}.http, entry number 1 combines ipBlock with a selector",
            {"keycloak": {"networkPolicy": {"http": [{**IPB, "namespaceSelector": {}}]}}}, schema=False)
    refused(chart, "peer not an object", f"{NP}.http, entry number 1 must be a NetworkPolicy peer", {"keycloak": {"networkPolicy": {"http": ["x"]}}}, schema=False)
    # refusals by the schema
    refused(chart, "schema: empty peer", "networkPolicy", {"keycloak": {"networkPolicy": {"http": [{}]}}})
    refused(chart, "schema: unknown field in a peer", "additional properties", {"keycloak": {"networkPolicy": {"http": [{"podSelectr": {}}]}}})
    refused(chart, "schema: unknown key in networkPolicy", "additional properties", {"keycloak": {"networkPolicy": {"extra": []}}})
    refused(chart, "schema: bad operator", "networkPolicy", {"keycloak": {"networkPolicy": {"http": [{"podSelector": {"matchExpressions": [{"key": "a", "operator": "Like"}]}}]}}})
    refused(chart, "schema: over-long cidr", "networkPolicy", {"keycloak": {"networkPolicy": {"http": [{"ipBlock": {"cidr": "1" * 44}}]}}})
    refused(chart, "schema: ipBlock without cidr", "networkPolicy", {"keycloak": {"networkPolicy": {"http": [{"ipBlock": {"except": ["10.0.0.0/24"]}}]}}})
    refused(chart, "schema: unknown field in a selector", "additional properties", {"keycloak": {"networkPolicy": {"http": [{"podSelector": {"matchLabel": {}}}]}}})
    node = json.load(open(CHART / "values.schema.json"))["properties"]["keycloak"]["properties"]["networkPolicy"]
    text = json.dumps(node)
    for kw in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not"):
        if f'"{kw}"' in text:
            errors.append(f"schema: the networkPolicy node uses {kw}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("Checked: off renders nothing; the lists reach spec.networkPolicy as given; empty peers and ipBlock+selector are refused naming the key; closed schema.")
