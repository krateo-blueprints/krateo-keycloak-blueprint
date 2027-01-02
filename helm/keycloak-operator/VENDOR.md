# Vendored upstream content

Everything here derives from **keycloak/keycloak-k8s-resources @ 26.8.3**:

    https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/26.8.3/kubernetes/

| file | upstream source | sha256 (upstream) |
|---|---|---|
| `files/crds/keycloaks.k8s.keycloak.org-v1.yml` | `keycloaks.k8s.keycloak.org-v1.yml` | `20c51247cb6cbc61…` |
| `files/crds/keycloakrealmimports.k8s.keycloak.org-v1.yml` | `keycloakrealmimports.k8s.keycloak.org-v1.yml` | `8d552e1864d78117…` |
| `files/crds/keycloakoidcclients.k8s.keycloak.org-v1.yml` | `keycloakoidcclients.k8s.keycloak.org-v1.yml` | `15d9199822d19184…` |
| `files/crds/keycloaksamlclients.k8s.keycloak.org-v1.yml` | `keycloaksamlclients.k8s.keycloak.org-v1.yml` | `7c69d146f610f3c4…` |
| `templates/operator.yaml` | `kubernetes.yml` + the delta below | — |

All four CRDs were verified **byte-identical** to upstream 26.8.3 on 2026-12-19.

## The only modifications to `kubernetes.yml`

1. `namespace: keycloak` (hardcoded upstream) → `namespace: {{ .Release.Namespace }}`,
   and an explicit `namespace:` added to namespaced objects that omitted it — so the
   operator installs wherever the release targets.
2. The JOSDK controller namespace env vars are driven from `.Values.watchNamespaces`
   instead of upstream's `JOSDK_WATCH_CURRENT` sentinel, making the watched namespace
   explicit rather than implicit in the release namespace.
3. `app.kubernetes.io/managed-by: quarkus` (hardcoded upstream, on the ServiceAccount, the
   Service, the Deployment and the Deployment's pod template: four places) →
   `app.kubernetes.io/managed-by: {{ .Release.Service }}`, which renders as `Helm`. Helm installs
   these objects, so `quarkus` is false, and Helm 4's uninstall deletes only resources labelled
   `managed-by=Helm` (helm v4.3.2, `pkg/action/validate.go`): with the upstream literal, removing
   the operator under Helm 4 would leave those three objects behind. Charts in this repository
   do not override `managed-by`. The Deployment and Service selectors are unchanged (only
   `app.kubernetes.io/name`), so the label is not part of any selector.

4. The two controllers added between 26.6.3 and 26.8.3 (`KeycloakOIDCClientController`,
   `KeycloakSAMLClientController`) get the same `QUARKUS_OPERATOR_SDK_CONTROLLERS_*_NAMESPACES`
   treatment as the other two (driven from `.Values.watchNamespaces`), and the upstream
   `kc.operator.keycloak.image` env (new in 26.8) is driven from `.Values.keycloakImage`
   together with `RELATED_IMAGE_KEYCLOAK`.
5. The RoleBinding `keycloak-operator-view` (the cluster's built-in role `view`) is left out: the operator does not use it.
   Checked by `hack/check-operator-rights.py`.

Nothing else. Re-verify with:

    curl -sSL "$UPSTREAM/kubernetes.yml" | diff - templates/operator.yaml

and expect only the differences above.

## Provenance note

Before 2026-08-15 this chart existed **only as a published artifact** at
`ghcr.io/braghettos/charts/keycloak-operator:26.6.3`, with no source repository in any
org — hand-pushed, vendoring third-party CRDs, and a dependency of every provisioned
child. It was reconstructed here after verifying its CRDs against upstream. Bump by
raising `appVersion`, re-fetching both CRDs at the new tag, and re-applying the modifications above (the 26.8.3 bump added two CRDs, KeycloakOIDCClient
and KeycloakSAMLClient, which the operator's new controllers need; `templates/crds.yaml` picks up every
file under `files/crds/`).

## The CRDs are rendered from templates/ (0.3.0)

`templates/crds.yaml` is not vendored. It renders the two files under `files/crds/` as ordinary
templates, so `helm upgrade` delivers CRD changes when the operator is bumped (a chart's `crds/`
directory is installed once and never upgraded), and injects `helm.sh/resource-policy: keep` so an
uninstall never deletes the CRDs and, with them, every Keycloak and KeycloakRealmImport in the
cluster. The vendored files stay byte-identical to upstream; that annotation is the only change.

0.2.6 and 0.2.7 carried a post-install/post-upgrade Job that stamped this release's Helm ownership on the CRDs
`crds/` had installed without it. 0.3.0 removes it: Helm checks ownership before any hook runs, so
the Job could never help the upgrade that needs it, and once the CRDs are templates Helm owns them
itself. A cluster that installed the operator from `crds/` (0.2.5 or earlier) must therefore run 0.2.7
(or 0.2.6) once before 0.3.0; a direct upgrade fails with Helm's `invalid ownership metadata` error and changes
nothing.
