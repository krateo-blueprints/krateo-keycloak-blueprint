---
type: Runbook
title: keycloak-blueprint — release
description: How a release ships — a plain-semver tag on a main commit that passed lint publishes both charts to GHCR and the Marketplace index (blueprints and operators channels) through the shared release-oci workflow.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak
tags: [release, oci, ghcr, helm]
timestamp: 2026-08-11T00:00:00Z
---

# Release

Tag a commit on `main` whose `lint` run passed with a plain semver (`X.Y.Z`, no `v`). Nothing is bumped by hand:
`version: CHART_VERSION` in each chart's `Chart.yaml` and `spec.chart.version: CHART_VERSION` in
`helm/keycloak/compositiondefinition.yaml` are stamped from the tag.

```console
$ git tag X.Y.Z && git push origin X.Y.Z
```

## What a tag ships

[`release.yaml`](../.github/workflows/release.yaml), on a `[0-9]+.[0-9]+.[0-9]+` tag, runs four jobs around the
org-wide reusable
[`release-oci`](https://github.com/krateo-platformops/.github/blob/main/.github/workflows/release-oci.yaml)
(repository standard rule R5):

1. `preflight` refuses the tag unless the tagged commit has a completed, successful run of `lint.yaml`
   (which runs every gate in `hack/`);
2. `release-oci` (`index_channel: auto`, restricted to `keycloak` and `keycloak-operator`; `oci_repo`
   `oci://ghcr.io/krateo-blueprints/charts`) refuses a tag not on `main`, a version that is not plain `X.Y.Z` and a
   missing `PACKAGES_TOKEN`; stamps and ships the CompositionDefinition inside the keycloak archive; derives each
   chart's channel (keycloak has a CompositionDefinition: **blueprints**; keycloak-operator has none: **operators**)
   and gates each archive for it; pushes both charts to GHCR (refusing to replace a published version whose
   contents differ), checks they are anonymously pullable, and publishes the bytes pulled back from GHCR to the
   Marketplace index;
3. `packages-are-our-charts` checks the built packages are exactly `keycloak` and `keycloak-operator` at the tag;
4. `release-assets` attaches the stamped `compositiondefinition.yaml` to the GitHub release.

The CompositionDefinition lives in `helm/keycloak/`, beside the chart's `Chart.yaml`: `release-oci` looks for it only
in a chart's own directory or its parent, so a copy at the repository root would be missed and keycloak would be
published to the operators index.

## Verify

```console
$ helm show chart oci://ghcr.io/krateo-blueprints/charts/keycloak --version X.Y.Z | head -3
$ helm show chart oci://ghcr.io/krateo-blueprints/charts/keycloak-operator --version X.Y.Z | head -3
```

Check that each OCI archive's sha256 equals its index entry's digest (blueprints index for keycloak, operators index
for keycloak-operator).

## PR-time checks

`.github/workflows/lint.yaml` runs the shared `lint-docs` job (the Krateo Documentation
Standard) on every PR. `.github/workflows/security.yml` runs the shared security scan.

## Version pinning downstream

Consumers register the blueprint by an explicit `spec.chart.version`; nothing tracks a
mutable tag. The OCI chart tag is immutable — the release workflow publishes only the
semver tag, and the `CompositionDefinition` asks for exactly that version.
