# krateo-keycloak-blueprint

Krateo blueprint that deploys and manages a **Keycloak server** through the **official
Keycloak Operator** (`k8s.keycloak.org/v2alpha1`), backed by a CloudNativePG or external
Postgres. This is the **lifecycle** half of the Keycloak work; the **configuration** half
(realms, clients, mappers as CRs) is the sibling
[`keycloak-provider-kog`](https://github.com/krateo-blueprints/keycloak-provider-kog).

## What is this

A single Helm chart (`helm/keycloak/`) plus the sibling `CompositionDefinition`
(`helm/keycloak/compositiondefinition.yaml`) that registers it with Krateo. Applying the resulting
`Keycloak` composition CR renders:

- a **`Keycloak` operator CR** — the server the official Keycloak Operator reconciles
  (instances, hostname, DB wiring, http/TLS, ingress, proxy headers, bootstrap admin), running by default
  the [Krateo Keycloak image](https://github.com/krateo-blueprints/krateo-keycloak-theme) (official Keycloak plus the
  `krateo` login/email theme, pinned by digest, started `--optimized`; under `keycloak.http.relativePath` the
  chart starts it unoptimized, which is slower: see `docs/configuration.md`);
- the **database**, per `db.provider`:
  - `cloudnativepg` (default) — a CloudNativePG `Cluster`; CNPG provisions the Postgres,
    the `keycloak` database + owner role, and the `<cluster>-app` credentials Secret +
    `<cluster>-rw` Service the `Keycloak` CR consumes;
  - `external` — bring your own reachable Postgres (a dev-convenience credentials Secret,
    or reference an existing one with `db.secret.create: false`);
- a bootstrap-admin **Secret** for first login and creating the KOG service-account client.

It deliberately bundles **neither operator** (Keycloak or CloudNativePG) — both are
one-time cluster prerequisites. The official Operator is chosen over Bitnami's chart,
which moved behind a paid subscription in Aug 2025 and ships unmaintained `bitnamilegacy`
images.

## Install

Install the prerequisite operators once, cluster-wide:

```bash
# Keycloak Operator (any keycloak-k8s-resources tag; matches operator.version)
VER=26.6.3
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloaks.k8s.keycloak.org-v1.yml
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloakrealmimports.k8s.keycloak.org-v1.yml
kubectl apply -n keycloak-system -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/kubernetes.yml

# CloudNativePG (default db.provider)
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.29/releases/cnpg-1.29.1.yaml
```

Then register the blueprint and apply a composition CR:

```bash
kubectl apply -f compositiondefinition.yaml   # the stamped CD attached to the GitHub release (gh release download X.Y.Z -p compositiondefinition.yaml)
kubectl apply -f samples/keycloak.yaml
kubectl -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5m
```

For a throwaway/CI run you can install the chart directly instead — see
[docs/usage.md](docs/usage.md).

> On memory-constrained nodes the operator's Quarkus pod can fail its default
> `startupProbe` and CrashLoopBackOff. If it won't reach Ready, relax the probe:
> `kubectl -n keycloak-system patch deploy keycloak-operator --type=json -p='[{"op":"replace","path":"/spec/template/spec/containers/0/startupProbe/failureThreshold","value":30}]'`

## Configure

Everything is `helm/keycloak/values.yaml`, fully typed by `helm/keycloak/values.schema.json`. The
headline knobs:

| key | default | effect |
|---|---|---|
| `keycloak.hostname` | `https://keycloak.example.com` | the stable external base URL the OIDC clients reach, **including `https://`** — Keycloak builds the issuer from it (federation is hostname-sensitive) |
| `keycloak.instances` | `1` | server replicas |
| `keycloak.http.httpEnabled` / `.tlsSecretName` | `true` / `""` | plain HTTP vs terminate TLS at Keycloak |
| `keycloak.ingress.enabled` / `.className` | `true` / `""` | operator-managed ingress |
| `keycloak.proxyHeaders` | `xforwarded` | proxy header mode when TLS terminates in front |
| `db.provider` | `cloudnativepg` | `cloudnativepg` (renders a CNPG `Cluster`) or `external` |
| `db.cloudnativepg.instances` | `1` | Postgres replicas (`>=3` for HA) |
| `bootstrapAdmin.enabled` | `true` | render the first-login admin Secret |

Set `hostname-strict=false` via `keycloak.additionalOptions` when in-cluster callers (like
the config KOG) reach the server by its Service name. The full surface and invariants are in
[docs/configuration.md](docs/configuration.md).

## Backups and point-in-time restore (CNPG database)

`db.cloudnativepg.backup.objectStore` (off by default) archives the Keycloak database's WAL and base backups to an
object store through the **CloudNativePG barman-cloud plugin** (CNPG-I), so the database can be restored to any
moment inside the retention window. It is the supported replacement for the in-tree `spec.backup.barmanObjectStore`.

**Cluster prerequisites** (once, beside CloudNativePG): CloudNativePG **>= 1.30**, **cert-manager**, and the plugin
installed in the operator's namespace. Tested with **plugin-barman-cloud v0.16.0** (the latest release; it requires
CloudNativePG 1.30 or later, tested on 1.30.1) and cert-manager v1.21.4:

```bash
kubectl apply -f https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml
kubectl -n cnpg-system rollout status deploy/barman-cloud
```

Enabled, the chart refuses to render when `barmancloud.cnpg.io/v1/ObjectStore` is not served, naming the plugin; for an
offline `helm template` pass `--api-versions barmancloud.cnpg.io/v1/ObjectStore`. The credentials are Secret
**references** only (`{name, key}`); the schema has no field for a literal value. Exactly one kind: `s3`
(`accessKeyId` + `secretAccessKey`, optional `region`) or `google` (`applicationCredentials` or
`gkeEnvironment: true`). Azure is not offered: its credential model has five alternatives and does not map onto the
same shape, so use the plugin's own `ObjectStore` for it.

```yaml
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://example-bucket/keycloak
        endpointURL: https://s3.example.invalid     # only for S3-compatible stores that are not AWS
        retentionPolicy: 30d
        s3:
          accessKeyId:
            name: backup-store-credentials
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: backup-store-credentials
            key: ACCESS_SECRET_KEY
```

It renders an `ObjectStore` named `<clusterName>-objectstore`, the Cluster's `spec.plugins` entry
(`barman-cloud.cloudnative-pg.io`, `isWALArchiver: true`) and a `ScheduledBackup` (`method: plugin`, default
`0 0 2 * * *`, an immediate first base backup). The data lands under `<serverName>/` in the bucket (`serverName`
defaults to the cluster name). The retention policy is a recovery window: the plugin deletes backups and WAL older than
it, after the next base backup completes.

**Google Cloud Storage through its S3 interoperability endpoint.** Use the `s3` credential kind with HMAC keys
(a service account's access key and secret, stored in a Secret you create) and the GCS endpoint:

```yaml
        destinationPath: s3://example-bucket/keycloak
        endpointURL: https://storage.googleapis.com
        sidecar:
          checksumsWhenRequired: true
```

The plugin's sidecar image (v0.16.0) pins **barman 3.20.1 with boto3 1.43.126** (`containers/sidecar-requirements.txt`
in the plugin repository). boto3 >= 1.36 sends default request checksums and validates response checksums, which some
non-AWS S3 endpoints reject. The plugin documents the workaround in its Object Store Providers page: the
`ObjectStore`'s `instanceSidecarConfiguration.env` (a first-class field of the CRD) set to
`AWS_REQUEST_CHECKSUM_CALCULATION=when_required` and `AWS_RESPONSE_CHECKSUM_VALIDATION=when_required`.
`sidecar.checksumsWhenRequired: true` renders exactly those two variables. It is off by default (the ObjectStore is then
unchanged); CI enables it against the in-cluster store and checks the variables reach the sidecar, but CI cannot reach
GCS, so whether GCS needs it, and that the rest of the path works there, is not verified by CI. The native `google`
credential kind (a `gs://` path) is the alternative and does not use boto3.

**Relation to volume snapshots.** `backup.volumeSnapshot.className` is a separate, independent path (CSI snapshots of
the PVC). Both can be enabled; they do not share state. Only the object store gives point-in-time recovery, because it
holds the WAL stream.

### Restoring to a point in time

The order of operations (the CI job `e2e-backups` runs steps 2 to 4 and checks the rows):

1. Pick the target time (UTC, RFC 3339) and confirm it falls after the first completed base backup and before the last
   archived WAL: `kubectl get backup` and the bucket.
2. Apply a recovery `Cluster` under a **new name**, reading the same `ObjectStore` and `serverName` as the source:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: keycloak-db-restored
spec:
  instances: 1
  storage:
    size: 1Gi
  bootstrap:
    recovery:
      source: origin
      database: keycloak
      owner: keycloak
      recoveryTarget:
        targetTime: "2026-01-01T12:00:00+00:00"   # omit recoveryTarget to recover to the latest archived WAL
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: keycloak-db-objectstore   # <clusterName>-objectstore
          serverName: keycloak-db                      # the source's serverName (default: its cluster name)
```

3. Wait for it: `kubectl wait --for=condition=Ready cluster/keycloak-db-restored --timeout=10m`.
4. Check the data before switching anything (`kubectl exec keycloak-db-restored-1 -c postgres -- psql -U postgres -d keycloak`).
5. Point Keycloak at it. The restored cluster publishes `keycloak-db-restored-rw` and `keycloak-db-restored-app`. With
   this chart that is a values change to external mode, which reads the credentials from an existing Secret:
   `db.provider: external`, `db.host: keycloak-db-restored-rw`, `db.secret.create: false`,
   `db.secret.name: keycloak-db-restored-app` (keys `username` and `password`, the defaults). Scale Keycloak down first
   (`keycloak.instances`) if you need no writes to the old database while you switch. This switch is documented, not
   exercised by CI.
6. The recovery Cluster above does **not** archive. To keep protecting the restored database add a `spec.plugins` entry
   to it with its **own** `ObjectStore` or a different `serverName` (never the source's: one archive path holds one
   server's WAL and base backups, and a second cluster writing there mixes their lineages).

Deleting the old Cluster is a separate, deliberate step once the restored one is verified.

## Examples

- [examples/minimal-server](examples/minimal-server/README.md) — the smallest complete
  deployment: one Keycloak instance on CloudNativePG, via the Krateo composition or a
  direct `helm install`.

The full end-to-end SSO chain (Krateo portal + OpenStack Horizon on one shared Keycloak
session) is walked in [QUICKSTART.md](QUICKSTART.md).

## Docs

- [docs/index.md](docs/index.md) — the map of the doc bundle
- [docs/overview.md](docs/overview.md) — architecture: the lifecycle/config split, the two db providers, how the composition maps to operator CRs
- [docs/usage.md](docs/usage.md) — install the operators, register and apply, hand off to the KOG
- [docs/configuration.md](docs/configuration.md) — the whole `values.yaml` surface + invariants
- [docs/api.md](docs/api.md) — the composition CRD and the downstream operator resources
- [docs/examples.md](docs/examples.md) — the runnable examples
- [docs/release.md](docs/release.md) — how a release ships
- [docs/log.md](docs/log.md) — curated history
- [docs/llms.txt](docs/llms.txt) — the LLM doc index
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — the wider Keycloak↔Krateo↔OpenStack SSO design

## Develop & release

The chart lives in `helm/keycloak/`; register it with `helm/keycloak/compositiondefinition.yaml`. A release is a
single plain-semver tag (`X.Y.Z`, **no** `v` prefix) matching `helm/keycloak/Chart.yaml`'s
`version`:

```bash
git tag X.Y.Z && git push origin X.Y.Z
```

`.github/workflows/release.yaml` runs on the tag: it requires that the tagged commit passed lint, then calls
the organisation's shared `release-oci` workflow, which verifies the tag, stamps `CHART_VERSION`, packages both charts
(`keycloak` and `keycloak-operator`), pushes them to `oci://ghcr.io/krateo-blueprints/charts/` (exactly what
`helm/keycloak/compositiondefinition.yaml`'s `spec.chart.url` points at) and publishes them to the Marketplace index.
Nothing is bumped by hand: the CompositionDefinition's `spec.chart.version` is stamped from the tag, and the stamped file
is attached to the GitHub release as `compositiondefinition.yaml`. `.github/workflows/lint.yaml` runs the
shared `lint-docs` (Krateo Documentation Standard) check on every PR. Full runbook in
[docs/release.md](docs/release.md).
