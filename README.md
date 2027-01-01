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
VER=26.8.3
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloaks.k8s.keycloak.org-v1.yml
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloakrealmimports.k8s.keycloak.org-v1.yml
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloakoidcclients.k8s.keycloak.org-v1.yml
kubectl apply -f https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/$VER/kubernetes/keycloaksamlclients.k8s.keycloak.org-v1.yml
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
| `keycloak.http.certificate.{enabled,issuerRef,extraDnsNames,duration,allowSingleInstance}` | `false`, ClusterIssuer `krateo-private-ca`, `[]`, `""`, `false` | TLS for internal connections as an option: cert-manager issues Keycloak's serving certificate into `tlsSecretName`. Every renewal restarts Keycloak, so the render is refused with `keycloak.instances` below 2 unless `allowSingleInstance: true` (about 11 s without a sign-in page with one instance, none with two; see [configuration](docs/configuration.md)). The issuer must be a certificate authority with a name: a certificate signed directly by a `SelfSigned` issuer has an empty issuer name and Keycloak does not start with it |
| `keycloak.ingress.enabled` / `.className` | `true` / `""` | operator-managed ingress |
| `keycloak.proxyHeaders` | `xforwarded` | which proxy headers Keycloak trusts (`""`, `forwarded`, `xforwarded`) |
| `keycloak.networkPolicy.{http,https,management}` | `{}` | who may connect to the Keycloak pods (NetworkPolicy peers, through the operator's own policy); empty = every source |
| `keycloak.scheduling` | `{}` | where the Keycloak pods run (`priorityClassName`, `affinity`, `tolerations`, `topologySpreadConstraints`), passed to the CR as given; the operator's default is a soft spread over zones and nodes, your own topology spread constraints replace both of its defaults (see [configuration](docs/configuration.md)) |
| `keycloak.update.{strategy,revision}` | `""`, `""` | how the operator applies a change to the running pods: `RecreateOnImageChange` (the operator's default: a new image tag stops all pods), `Auto` (rolling when the Keycloak version is the same or a newer patch of the same minor line), `Explicit` (rolling while `revision` is unchanged; `revision` required with it and refused otherwise); empty renders nothing (see [configuration](docs/configuration.md)) |
| `keycloak.shutdown.{delaySeconds,timeoutSeconds}` | `5`, unset (Keycloak's own 10) | how a pod stops: it goes on answering for `delaySeconds` until no node sends it new connections, then waits at most `timeoutSeconds` for open requests; together less than 30 (see [configuration](docs/configuration.md)) |
| `keycloak.outgoingHttp.connectTimeoutSeconds` | `5` | how long Keycloak tries to connect to another service over HTTP (back-channel sign-out, outside sign-in providers, signing keys), 0 to 60; `0` = no limit; not LDAP, mail or the database (see [configuration](docs/configuration.md)) |
| `keycloak.podDisruptionBudget.enabled` | `false` | a PodDisruptionBudget for the Keycloak pods (`maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow`, Kubernetes 1.27 or later); the operator creates none |
| `keycloak.resources`, `db.cloudnativepg.resources` | `{}` (nothing rendered) | resource requests and limits of the Keycloak pod (`spec.resources` of the Keycloak custom resource) and of the database pod (`spec.resources` of the CloudNativePG Cluster). See [Resource requests](#resource-requests-for-keycloak-and-its-database) |
| `keycloak.truststores` | `[]` | private certificate authorities Keycloak trusts for its own outgoing connections (mail, LDAP, outside providers), in addition to the public ones: entries `{name, configMap or secret: {name}}`; a changed source restarts Keycloak, a missing one without `optional: true` holds up the start |
| `db.provider` | `cloudnativepg` | `cloudnativepg` (renders a CNPG `Cluster`) or `external` |
| `db.cloudnativepg.instances` | `1` | Postgres replicas (`>=3` for HA) |
| `bootstrapAdmin.enabled` | `true` | render the first-login admin Secret |

Set `hostname-strict=false` via `keycloak.additionalOptions` when in-cluster callers (like
the config KOG) reach the server by its Service name. The full surface and invariants are in
[docs/configuration.md](docs/configuration.md).

## Resource requests for Keycloak and its database

`keycloak.resources` and `db.cloudnativepg.resources` set requests and limits (`cpu`, `memory`); both are empty by default and the render is unchanged. Without a CPU request a pod gets the smallest CPU share there is: on a node whose CPUs are all in use it is served last. Keycloak's password check costs a lot of CPU, so a sign-in then takes seconds. The Keycloak pod has the operator's memory default (request 1700Mi, limit 2Gi) and no CPU request; the database pod has neither.

Measured on a 4-CPU test machine (kind, one node, one Keycloak instance and one database instance on it, a busy pod next to them that requests 1 CPU and runs twice as many loops as the node has CPUs, so every CPU is in use and the kernel shares by request, 60 real sign-ins per round with the realm's default password hashing, one run per row, differences below about 0.3 s are noise). Seconds for a sign-in: half of them took at most / 95% took at most:

| Keycloak CPU request | database request | 1 at a time | 5 at once | 20 at once | failed sign-ins (of 60, each) |
|---|---|---|---|---|---|
| (idle node, none) | none | 0.09 / 0.10 | 0.19 / 0.25 | 0.70 / 1.11 | 0 |
| none | none | 0.97 / 2.18 | 3.18 / 4.25 | 11.80 / 15.20 | 0 |
| 100m | none | 0.36 / 0.62 | 1.09 / 1.64 | 3.52 / 4.82 | 0 |
| 250m | none | 0.23 / 0.37 | 0.53 / 0.75 | 1.43 / 5.11 | 0 |
| 500m | none | 0.17 / 0.36 | 0.40 / 0.59 | 1.49 / 5.41 | 0 |
| 500m | 100m | 0.11 / 0.15 | 0.31 / 0.47 | 1.04 / 1.57 | 0 |
| 500m | 250m | 0.10 / 0.13 | 0.29 / 0.38 | 1.15 / 1.79 | 0 |
| 400m | 100m | 0.16 / 0.21 | 0.41 / 0.53 | 1.44 / 2.10 | 0 |
| 350m | 150m | 0.16 / 0.22 | 0.47 / 0.62 | 1.48 / 2.35 | 0 |
| 250m | 250m | 0.18 / 0.30 | 0.57 / 0.73 | 1.79 / 2.30 | 0 |
| 750m | 250m | 0.13 / 0.16 | 0.31 / 0.42 | 0.96 / 1.54 | 0 |
| 500m | 250m (repeat of the 500m / 250m row further up, measured again in the second set of pairs) | 0.14 / 0.22 | 0.37 / 0.49 | 1.23 / 1.98 | 0 |

Every sign-in in every row succeeded and no pod restarted after its first start. The CPU request took effect (the container's `cpu.weight` grew with it).

- **Give the database a CPU request too.** With 500m for Keycloak the 95th percentile at 20 sign-ins at once fell from 5.4 s to 1.6 s with 100m for the database.
- **A start, with about 500m for both together:** Keycloak `requests.cpu: 400m`, database `requests.cpu: 100m`. **With about 1000m for both:** 750m and 250m.
- **Database memory request:** the database pod used 115 to 173 MiB at rest and at most 209 MiB at 20 sign-ins at once (the pod's memory including the file cache). A request of `512Mi` is about 2.4 times that peak. A memory limit for the database is not recommended: an out-of-memory kill of the only database pod is worse than no limit.
- **Setting only `requests.cpu` for Keycloak keeps the operator's memory request and limit** (measured at the pod: 1700Mi and 2Gi).
- **No CPU limit.** A limit throttles a pod even on a node with free CPU. Set requests only.

Example for a node with about 500m to spare:

```yaml
keycloak:
  resources:
    requests:
      cpu: 400m
db:
  cloudnativepg:
    resources:
      requests:
        cpu: 100m
        memory: 512Mi
```

**A change restarts the pods.** Measured with one instance each and a real sign-in every second: changing the Keycloak resources alone (the pod is replaced) left sign-in unavailable for about 9 seconds; changing the database resources alone (CloudNativePG replaces the pod) made the password check fail for about 8 seconds while the sign-in page itself kept answering, and Keycloak reconnected without a restart; changing both in the same upgrade took about 9 seconds, not the sum. Sessions survived all three (a refresh token issued before the change still worked afterwards). With two Keycloak instances the Keycloak part is expected to be a rolling update, as for a renewed certificate (not measured). Set both keys together, in an upgrade that restarts the pods anyway.

Not measured: whether `db.cloudnativepg.resources` reaches the backup plugin's sidecar (the Cluster's `spec.resources` is for the database container; the sidecar is configured in the `ObjectStore`, which this chart does not expose for resources).

## A private certificate authority for Keycloak (`keycloak.truststores`)

For the connections Keycloak opens itself (a mail server, LDAP, an outside sign-in provider) with a certificate from your own authority.
Keycloak keeps trusting the public authorities; an entry adds yours.

```yaml
keycloak:
  truststores:
    - name: mail-ca
      secret:
        name: mail-ca          # or: configMap: {name: ...}; exactly one of the two per entry
```

- **Create the ConfigMap or Secret before you name it here.** A source that is missing and not marked `optional: true` stops Keycloak from starting, also on a running installation: the pod is replaced, stays in `ContainerCreating`, and nothing answers until the source exists. Measured on one instance: with the entry switched on and the ConfigMap missing, Keycloak answered once in 120 s; 36 s after the ConfigMap was created it answered again, and was Ready 38 s after. A fresh installation does not start either: its pod stayed in `ContainerCreating` for as long as the ConfigMap was missing, and it was Ready 81 s after the ConfigMap was created. The Keycloak object shows `HasErrors` naming the missing ConfigMap.
- **Which keys are read:** every file in the source, whatever its key is called. The source is mounted as a folder; Keycloak reads PEM files and PKCS12 files (`.p12`, `.pfx`, `.pkcs12`, no password). Put only the authority's public certificate in it, never a private key. A file that is no certificate beside it (a ConfigMap with an extra text key) did not stop Keycloak from starting.
- **A change restarts Keycloak.** Adding an entry replaced the pod after 3 s, and changing the content of a source replaced it too. With the certificate of a new authority put in, a server of that authority was trusted 51 s after the change, and the authority that had been taken out was no longer trusted.
- **`optional: true`** lets Keycloak start while the source does not exist yet.
- The chart refuses an entry with both sources or neither, a name or a source used twice, and a Secret name over 45 characters, a ConfigMap name over 42, or either with a dot (the pod's volume name is built from it).

## How big the database volume should be

`db.cloudnativepg.storage.size` defaults to `1Gi`, which is a demo size. The volume holds the data **and** the write-ahead log (WAL, the
`pg_wal` directory), and the WAL is the part that surprises:

- CloudNativePG's own default is `wal_keep_size = 512MB`: that much WAL is kept on disk even when nothing needs it. On a `1Gi` volume
  that is half of it before a single row is written.
- PostgreSQL also keeps the WAL since the last checkpoint, up to `max_wal_size` (PostgreSQL's default is 1GB), so a busy moment can use more.
- With archiving on (`backup.objectStore`), WAL that could not be archived yet stays on disk; while the archive fails it keeps growing.
  The archiving alerts (`backup.objectStore.alerts`) exist for that.
- When the volume is full PostgreSQL stops, and Keycloak with it.

**A starting size.** Leave room for the data, `wal_keep_size` and a busy checkpoint: a few Gi (5Gi is a reasonable floor for a production
single instance) rather than 1Gi, or give the WAL its own volume (below) and size the data volume for the data alone.

**How to see it filling.** On the pod: `kubectl -n <ns> exec <cluster>-1 -c postgres -- df -h /var/lib/postgresql/data` (and, with a WAL
volume, `/var/lib/postgresql/wal`); the size of the WAL itself: `kubectl exec <cluster>-1 -c postgres -- du -sh /var/lib/postgresql/data/pgdata/pg_wal/.`
(this follows the symlink to the WAL volume, if there is one). To be told before it is full, alert on the kubelet's PVC metrics, for example
`kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes > 0.8` per `persistentvolumeclaim` (a Prometheus rule; the chart does not render one).

**How to enlarge it.** Raise `db.cloudnativepg.storage.size` (and `walStorage.size`) and upgrade. CloudNativePG resizes the PVCs. This works only
if the StorageClass allows it: `kubectl get storageclass <name> -o jsonpath='{.allowVolumeExpansion}'` must print `true`. A volume can be
enlarged, never made smaller. If the class does not allow expansion, CloudNativePG's storage documentation describes the manual way (a new
instance on a bigger volume); plan for that before it is full.

**A separate WAL volume** (`db.cloudnativepg.walStorage`, off by default): `walStorage: {size: 2Gi, storageClass: ""}` gives `pg_wal` its own PVC
(CNPG's `spec.walStorage`), so a full WAL cannot fill the data volume and the other way round. `storageClass` is optional and needs `size`.
It applies to the restored Cluster of `db.cloudnativepg.recovery` too. Measured by `hack/e2e/wal-storage.sh` on CloudNativePG 1.29.1 (kind, one instance, 200,000 rows in the database):

- **Adding it to a running cluster is accepted, and it restarts the database.** CNPG recreates the instance with the new volume: the database
  was away for **19 s at the longest** (a query every second; 17 failed attempts), 31 s until the cluster was healthy again. **Sign-ins fail during
  that time, so plan it** (a quiet moment, or more than one instance). All 200,000 rows and their checksum were unchanged, and `pg_wal`
  was afterwards a symlink into the new volume.
- **Taking it away again is refused:** CNPG answers `walStorage cannot be disabled once configured`. The Cluster stays as it was. **Every later
  `helm upgrade` that leaves `walStorage.size` empty fails with that message until the setting is back.** Decide before you add it.
- **Raising `storage.size` on a StorageClass that cannot expand is accepted and does nothing:** on kind's default class
  (`allowVolumeExpansion: false`) the Cluster took 2Gi and the PVC stayed at 1Gi. After every raise, check
  `kubectl get pvc -l cnpg.io/cluster=<name> -o custom-columns=NAME:.metadata.name,REQUEST:.spec.resources.requests.storage,CAPACITY:.status.capacity.storage`.
- **The WAL on a young database:** `wal_keep_size = 512MB`, `max_wal_size = 1GB`, `min_wal_size = 80MB`; `pg_wal` held 33 MB and 2 files, so
  it grows toward about 1.5 GB (512MB kept plus what a checkpoint cycle needs), and more while archiving fails.

**What to start with.** Keycloak's event table is the part that grows (login events are kept for the retention you set, for example 730 days).
Synthetic rows shaped like it (a login event with a 200-byte JSON detail and the realm and time index) measured **550 bytes a row on disk and 662 bytes of
WAL a row**; the database before any event is about 7 MB. At that size, kept for 730 days:

| events a day | rows and index after 730 days |
|---|---|
| 100 | 38 MB |
| 1,000 | 382 MB |
| 10,000 | 3.8 GB |
| 100,000 | 38 GB |

(Your events differ in size; measure `pg_total_relation_size('event_entity')`.) So: for up to about 1,000 events a day, a **5Gi data volume plus a
3Gi `walStorage`** is a comfortable start; for about 10,000 a day, **10Gi plus 3Gi**; always on a StorageClass with `allowVolumeExpansion: true`.
The 3Gi WAL volume is twice the roughly 1.5 GB the WAL reaches by itself; if archiving is on and may be down for a long time, make it larger.

`wal_keep_size` protects standbys that fall behind; with one instance there is none, so there it only takes space. This chart does not expose
PostgreSQL's parameters, so plan the room for it.

## Backups and point-in-time restore (CNPG database)

`db.cloudnativepg.backup.objectStore` (off by default) archives the Keycloak database's WAL and base backups to an
object store through the **CloudNativePG barman-cloud plugin** (CNPG-I), so the database can be restored to any
moment inside the retention window. It is the supported replacement for the in-tree `spec.backup.barmanObjectStore`.

> **Switching backups on for a database that already exists takes TWO `helm upgrade`s, not one.** The first backup the
> schedule takes at once would fail, because the operator has not yet recreated the database pod with the plugin.
> 1. `helm upgrade` with `objectStore.enabled: true`; wait for `kubectl wait --for=condition=ContinuousArchiving
>    cluster/<clusterName> --timeout=15m` (the database restarts once).
> 2. `helm upgrade` again with one `onDemandBackups` entry; wait until that `Backup` is `completed`.
>
> Only then do backups and point-in-time restore work. Details: "Backups on demand, and enabling on an existing cluster".
> A new install needs neither step.

**Cluster prerequisites** (once, beside CloudNativePG): CloudNativePG **>= 1.30**, **cert-manager**, and the plugin
installed in the operator's namespace. Tested with **plugin-barman-cloud v0.16.0** (the latest release; it requires CloudNativePG 1.30 or later, tested on 1.30.1 and 1.31.0 in CI)
and cert-manager v1.21.4, installed from upstream's Helm chart `plugin-barman-cloud` 0.9.0 (appVersion v0.16.0) into the
CloudNativePG operator's namespace, with its default certificate settings (it creates its own cert-manager Issuer and
Certificates):

```bash
helm install plugin-barman-cloud oci://ghcr.io/cloudnative-pg/charts/plugin-barman-cloud --version 0.9.0 -n cnpg-system --wait
```

Enabled, the chart refuses to render when `barmancloud.cnpg.io/v1/ObjectStore` is not served, naming the plugin; for an
offline `helm template` pass `--api-versions barmancloud.cnpg.io/v1/ObjectStore`. The credentials are Secret
**references** only (`{name, key}`); the schema has no field for a literal value. Exactly one kind: `s3`
(`accessKeyId` + `secretAccessKey`, optional `region`) or `google` (`applicationCredentials`, a key Secret). The chart does not
rely on ambient credentials (a cloud metadata server or node identity): `google.gkeEnvironment` was removed from
`objectStore` and from `recovery.source.store`, and setting it to `true` is refused (breaking for anyone who set it to true:
switch to `google.applicationCredentials` or to s3 credentials). `false`, the default of earlier releases, is inert and
still accepted, so an upgrade that carries old values is unaffected. Azure is not offered: its credential model has five alternatives and does not map onto the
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
`sidecar.checksumsWhenRequired: true` renders exactly those two variables. `s3AddressingStyle` (`auto`, `virtual` or `path`, passed to the plugin as is) selects path-style for stores that need it. It is off by default (the ObjectStore is then
unchanged); CI enables it against the in-cluster store and checks the variables reach the sidecar, but CI cannot reach
GCS, so whether GCS needs it, and that the rest of the path works there, is not verified by CI. The native `google`
credential kind (a `gs://` path) is the alternative and does not use boto3.

**Credential Secret from an External Secrets Operator ExternalSecret.** Instead of creating the credential Secret
yourself, the chart can produce it: `db.cloudnativepg.backup.objectStore.externalSecret.enabled: true` renders one
`ExternalSecret` (`external-secrets.io/v1`) named `<clusterName>-objectstore-credentials`, with `target.creationPolicy:
Owner`, producing a Secret of the same name (keys `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` and optionally `REGION` for `s3`,
`credentials.json` for `google`). The ObjectStore points at that Secret automatically, so leave `s3.*` / `google.*`
(references to a Secret you supply) empty: the two are mutually exclusive and the render refuses both together. `key` is the
**remote** key in your store and `property` an optional field of it. Needs the External Secrets Operator serving
`external-secrets.io/v1` (the render fails naming it otherwise; offline, pass `--api-versions external-secrets.io/v1/ExternalSecret`).
Exactly one of `s3` (both `accessKeyId.key` and `secretAccessKey.key`) or `google` (`applicationCredentials.key`);
It requires `objectStore.enabled`. Like the
ObjectStore and the Cluster, the ExternalSecret carries `helm.sh/resource-policy: keep`, so the kept Cluster keeps its
credential after an uninstall.

```yaml
db:
  cloudnativepg:
    backup:
      objectStore:
        enabled: true
        destinationPath: s3://example-bucket/keycloak
        endpointURL: https://s3.example.invalid
        externalSecret:
          enabled: true
          refreshInterval: 1h
          secretStoreRef:
            kind: ClusterSecretStore     # or SecretStore
            name: example-store
          s3:
            accessKeyId:
              key: example/keycloak-backup     # remote key
              property: access_key             # optional field of it
            secretAccessKey:
              key: example/keycloak-backup
              property: secret_key
```

CI exercises this with ESO 3.0.0 and its kubernetes provider reading a seeded Secret: the ExternalSecret becomes Ready, the
produced Secret has the expected key names and the remote values, and WAL archiving and a base backup succeed through it.

**Relation to volume snapshots.** `backup.volumeSnapshot.className` is a separate, independent path (CSI snapshots of
the PVC). Both can be enabled; they do not share state. Only the object store gives point-in-time recovery, because it
holds the WAL stream.

### The database is never deleted by Helm

Every CloudNativePG `Cluster` this chart renders (the main one and the recovery one) and the `ObjectStore` carry
`helm.sh/resource-policy: keep`. Removing a `Cluster` makes CloudNativePG delete its PVCs, i.e. the Keycloak database, so
a `helm uninstall`, a `db.provider` change or a `db.cloudnativepg.clusterName` change must not do it as a side effect.
Removing a cluster is an explicit `kubectl delete cluster.postgresql.cnpg.io <name>`, never a values change. The other
side of it: after an uninstall the kept objects remain, and installing again under the same names needs them removed or
adopted first. Do not `kubectl delete` the main Cluster while the chart still renders it: the next upgrade recreates it
empty.

**After a Composition is deleted.** Deleting the Composition removes Keycloak and the objects this chart made for it, but not the
database: the `Cluster`, its volume (PVC and PV), its pod, and the Secrets, Services, ServiceAccount, Role, RoleBinding and
PodDisruptionBudget that CloudNativePG made for it stay on purpose. On a kind test cluster, 19 objects were left (the kept
`Cluster` and what belongs to it, plus the cluster IPs of its three Services), and nothing else. To remove the database too, delete
the `Cluster` yourself (`kubectl delete cluster.postgresql.cnpg.io <clusterName> -n <namespace>`): this deletes its volume and the
data is gone for good, so check that a backup exists and can be restored first. To create the Composition again under the same
names, adopt or remove the kept objects first.

### Backups on demand, and enabling on an existing cluster

`db.cloudnativepg.backup.objectStore.onDemandBackups` is a list of names. Each entry renders a CloudNativePG `Backup`
named `<clusterName>-<entry>` (method `plugin`, exactly the `ScheduledBackup`'s spec) and is taken once. It is the tool for
two cases: the base backup after enabling the object store on an **existing** cluster, and a fresh base backup right before
an upgrade.

```yaml
db:
  cloudnativepg:
    backup:
      objectStore:
        onDemandBackups:
          - before-upgrade
```

Names are DNS labels, unique, and refused unless `objectStore.enabled`. Every `Backup` carries
`helm.sh/resource-policy: keep`, so removing an entry deletes no object. A `Backup` is a request and its record: the barman-cloud plugin's documentation manages the stored base backups and WAL
through the `ObjectStore`'s `retentionPolicy` and does not say that deleting a `Backup` object removes stored data; the CI
job restores from the store after deleting the `Backup` to verify that on the test stack. To take another one, add another name.

**Enabling the object store on an existing Cluster.** `scheduledBackup.immediate: true` (the default) is right for a fresh
install, where the Cluster is created with the plugin. On an existing Cluster the `ScheduledBackup`'s immediate `Backup`
fires when the `ScheduledBackup` is created, before the operator has recreated the instance pod with the plugin sidecar
(minutes later); it can fail with `requested plugin is not available: barman-cloud.cloudnative-pg.io` and leaves
`LastBackupSucceeded=False`, and there is then no base backup until the next scheduled one. CloudNativePG has no
`ScheduledBackup` field that waits for the plugin (its spec is suspend, immediate, schedule, cluster, backupOwnerReference,
target, method, pluginConfiguration, online and onlineConfiguration). So:

1. `helm upgrade` with `objectStore.enabled: true`. The operator recreates the instance pod (a restart).
2. Wait for `kubectl wait --for=condition=ContinuousArchiving cluster/<clusterName> --timeout=15m`.
3. `helm upgrade` again adding an `onDemandBackups` entry (e.g. `after-enable`), and wait for the `Backup` to be
   `completed`. `kubectl get objectstore <clusterName>-objectstore -o jsonpath='{.status}'` then shows
   `firstRecoverabilityPoint` and `lastSuccessfulBackupTime`; point-in-time recovery works from then on.

CI (`e2e-backups`, "enable on an existing cluster") installs with the object store off, enables it, records what the
immediate `Backup` does, and then does steps 2 and 3 and a point-in-time restore.

### Restoring to a point in time

A restore is two values changes and nothing is overwritten. `db.cloudnativepg.recovery` renders a **second** Cluster next
to the untouched main one, bootstrapped (`bootstrap.recovery`) from the object store through the plugin; `serve` then
selects which Cluster Keycloak connects to.

1. **Restore** (values):

   ```yaml
   db:
     cloudnativepg:
       recovery:
         enabled: true
         clusterName: keycloak-db-restored     # required; must differ from clusterName
         imageName: ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie   # required: the SOURCE Cluster's image, see below
         target:
           time: "2026-01-01T12:00:00+00:00"   # UTC RFC 3339; or lsn, or name; none = latest archived WAL
         # source.objectStore defaults to this chart's own ObjectStore, source.serverName to clusterName
   ```

   The target must lie after the first completed base backup and before the last archived WAL. The recovery Cluster is
   sized like the main one (`instances`, `storage`) and does **not** archive.

   **`recovery.imageName` is required and the render refuses without it.** A physical restore cannot cross a PostgreSQL
   major version, and the operator's default image for *new* clusters may be a newer major than the source's:
   CloudNativePG 1.31 defaults new clusters to PostgreSQL 19, while a cluster created earlier keeps the 18 image it was
   created with. A recovery Cluster left to the default would start on 19 against an 18 backup. Read the source's image
   from the live Cluster and use it as is: `kubectl get cluster keycloak-db -o jsonpath='{.status.image}'`.
2. **Verify** the data on it before anything points at it:
   `kubectl wait --for=condition=Ready cluster/keycloak-db-restored --timeout=10m`, then
   `kubectl exec keycloak-db-restored-1 -c postgres -- psql -U postgres -d keycloak`. Keycloak still uses the main one.
3. **Switch**: `db.cloudnativepg.serve: recovery` points the `Keycloak` CR's database host and Secret at
   `keycloak-db-restored-rw` and `keycloak-db-restored-app`. It is refused unless `recovery.enabled`. Scale Keycloak down
   (`keycloak.instances`) in the same change if no writes may reach the old database meanwhile.
4. **Roll back**: `serve: main`. Both Clusters stay; nothing is deleted, and `recovery.*` (including `imageName`) stays in the values.

`recovery.archive.enabled: true` makes the recovery Cluster archive WAL to this chart's ObjectStore under its **own**
`serverName` (default its clusterName). The render refuses the source's serverName (the Cluster would write into the
archive it restores from) and the main cluster's. It also renders a `ScheduledBackup` named `<recovery clusterName>-objectstore`
(method `plugin`, with the settings of `backup.objectStore.scheduledBackup`), so the restored database has its own full backups
next to its WAL; without `archive` there is no schedule (a full backup without WAL archiving could not restore anything). The
first full backup is requested when the schedule is created (`scheduledBackup.immediate`, default `true`); check it with
`kubectl get backup`. A point-in-time restore from the restored database's own backups uses
the restored Cluster's name as the source's `serverName` (CI does that: `e2e-backups`).

**After a restore, there are two ways to go on, and they exclude each other for the same database:**

| | Keep serving the restored Cluster beside the main one | Promote the restored Cluster to be the main |
|---|---|---|
| Values | `recovery.enabled: true`, `recovery.archive.enabled: true`, `serve: recovery` (or `main`) | `clusterName` = the restored name, `recovery.enabled: false`, `serve: main` (below) |
| Backups of the restored database | its own schedule `<restored>-objectstore`, its own folder (`archive.serverName`, default the restored name); only with `recovery.archive.enabled` | with archive while restored: the same schedule object, now rendered by the main template. Without archive: a new schedule, see "Restored without archive" below |
| The old main | still scheduled and archiving | kept as a Cluster but **no longer scheduled** and no longer in the chart |
| Rolling back | `serve: main` | not by values: the old Cluster is no longer part of the manifest |

**Promoting the restored cluster to be the main** (once verified and served). In ONE `helm upgrade`:

1. set `db.cloudnativepg.clusterName` to the restored Cluster's name, `recovery.enabled: false` and `serve: main`;
2. set `db.cloudnativepg.backup.objectStore.serverName` to **the folder the restored database already uses**: its
   `recovery.archive.serverName`, or its cluster name when that was left empty (which is also what an empty
   `backup.objectStore.serverName` gives, so leave it empty in that case);
3. if the restore set `recovery.serviceAccount`, set `db.cloudnativepg.serviceAccount` to the same word, or to `existing`. The account is the same
   one in every case, but with `operator` CloudNativePG 1.31 closes it (docs/configuration.md, "The ServiceAccount of the database");
4. set `db.cloudnativepg.imageName` to the restored Cluster's image, which is `recovery.imageName`. Without it the field would leave the Cluster, and
   CloudNativePG would put in its own default: with 1.31 that is PostgreSQL 19, without a way back. The render refuses a promotion without it, which
   it sees from `recovery.clusterName`: leave that one in your values;
5. empty `backup.objectStore.onDemandBackups` unless you want one more base backup per entry: the entries render again under
   the new cluster name (this applies to a restore WITH archive; for one without, see "Restored without archive" below).

```yaml
db:
  cloudnativepg:
    clusterName: keycloak-db-restored
    imageName: ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie   # = recovery.imageName
    serve: main
    recovery:
      enabled: false
      clusterName: keycloak-db-restored
    backup:
      objectStore:
        serverName: ""          # empty = keycloak-db-restored = the folder it archived to while it was restored
```

What this does: the restored Cluster becomes the chart's main Cluster and archives through its own ObjectStore
(`<restored>-objectstore`, a new object with the same bucket and credentials). If it archived while it was restored
(`recovery.archive.enabled`), **its schedule is taken over, not recreated** (same name, same object): there is no second
schedule and no new first backup, because the base backup and the WAL it already wrote are in the same folder. The old main
drops out of the manifest and is **kept as a Cluster, but its ScheduledBackup is deleted**: after the promotion the old
database is no longer backed up (it keeps archiving WAL to its own folder until you delete it with `kubectl delete`). The
old archive stays in the bucket under the old serverName.

**Restored without archive.** Restore with `recovery.archive.enabled: true` whenever you intend to promote. If the restore ran
without it, the restored database gets the plugin only at the promotion, and the new schedule's immediate backup fires too
early, exactly as when backups are switched on for an existing database (see the box at the top): it can fail, and there is then
no base backup until the next scheduled one. So after such a promotion wait for
`kubectl wait --for=condition=ContinuousArchiving cluster/<restored name> --timeout=15m`, then add one `onDemandBackups` entry
and wait for that `Backup` to be `completed`. Do not empty the list in that case: the entry is what takes the first base backup.

**Step 2 matters.** If `backup.objectStore.serverName` still holds the folder of the OLD main (say `old-folder`), the promoted
Cluster archives into that folder, the old main's, while the old main may still be running. If `recovery.archive.serverName` was
a name of its own and you leave `backup.objectStore.serverName` empty, the promoted Cluster switches to a different folder: the
chain of base backups and WAL in the old folder ends there, and a point-in-time restore across the switch is no longer possible.
A new folder can be what you want (after a major upgrade, for example); just do it knowingly.

The CI job exercises the promotion (the Cluster stays Ready with its data, Keycloak serves it, its schedule is the same object
with the same uid, exactly one exists, it archives through its own ObjectStore, and a point-in-time restore across the switch
has the rows written before and after it).

**Pin the main Cluster's image in production.** Set `db.cloudnativepg.imageName` to the live
`kubectl get cluster <clusterName> -o jsonpath='{.status.image}'`. The operator stores its default image in an existing
Cluster when it is created, so an in-place operator upgrade does not change it, and pinning the same string is a no-op
(measured in CI: no restart, no image change); but a Cluster created later, a reinstall, or a recovery without an explicit
image starts on whatever the operator's default is at that time. Once `imageName` is in the values, never take it out: the field then leaves
the Cluster and the operator puts in its default. The chart does not default `imageName` for the main
Cluster: a new default could trigger a major upgrade on installs created under older operators.

The same, by hand without values, is a recovery `Cluster` with `bootstrap.recovery.source` pointing at an
`externalClusters` entry whose plugin parameters are `barmanObjectName: <clusterName>-objectstore` and
`serverName: <the source's serverName>`, plus `recoveryTarget.targetTime`, and an explicit `spec.imageName` (the source's image, as above); the CI job
`e2e-backups` does that too and asserts the rows.

### Alerting on archiving

Continuous WAL archiving can stop while the scheduled base backups still succeed: the recovery point is then the last archived
WAL, not the last base backup, and the gap can grow up to a day without anything failing loudly. With
`db.cloudnativepg.backup.objectStore.alerts.enabled: true` (off by default; needs `objectStore.enabled`, otherwise the render is
refused) the chart renders two `Alert` objects (`observability.krateo.io/v1alpha1`, the kind of the platform's alert-provider,
evaluated by HyperDX as ClickHouse SQL over `otel_logs`), in the release namespace:

| Alert | Fires when | Reads (JSON field `msg`, plugin-barman-cloud v0.16.0 sidecar) |
| --- | --- | --- |
| `<clusterName>-wal-archiving-failing` | at least `failureThreshold` (default 6) failed attempts in `interval` (default 15m) | `Failed archiving WAL: PostgreSQL will retry` |
| `<clusterName>-wal-archiving-stopped` | no WAL file archived in `absenceWindow` (default 15m): `thresholdType: below`, threshold 1 | `Archived WAL file` |

Both are scoped to the release namespace and the Cluster's pods (`k8s.pod.name` matching `^<clusterName>-[0-9]+$`, container logs,
`telemetry.source = ''`), carry severity High and a runbook (the Cluster's `ContinuousArchiving` condition, `pg_stat_archiver`, the sidecar's
`Barman cloud WAL archiver exception` line with the store's answer; it says not to delete the pod, the PVC or WAL files). The first
catches a failure that logs (wrong or rotated credentials, missing bucket, unreachable endpoint); the second catches what logs
nothing (no sidecar, a Cluster that never archives, lines that never reach the collector). PostgreSQL retries a failing file 3 times
within seconds and again about a minute later, so the default of 6 means two bursts: a failure that lasts, not one blip.

Prerequisites, none installed by this chart:

- the Alert CRD: install the `alert-provider-crds` chart (tested with 0.2.99) and run the alert-provider and HyperDX (the
  platform's observability stack) before enabling this; without the CRD the install fails on the unknown kind;
- container logs of the Cluster's pods in HyperDX (the collector's log collection on), with the `k8s.namespace.name` and `k8s.pod.name`
  resource attributes the platform's default alerts read.

Keep in mind:

- `absenceWindow` must exceed CloudNativePG's `archive_timeout` (5min; the chart refuses 5m or less). PostgreSQL switches the WAL segment
  on `archive_timeout` only if there was WAL activity since the last one, so a database nobody writes to can archive nothing for longer
  than the window. Measured (`hack/e2e/idle-archiving.sh`, workflow `e2e-idle-archiving`, one run on CloudNativePG 1.30.1): a Keycloak server
  that was left running with no logins archived a WAL file every 5.0 minutes for 45 minutes (9 archives, max and p95 gap 5.0 min), so the
  15m default is three times the measured gap. The database still received about 36 commits a minute from the idle Keycloak and its WAL advanced
  by a few hundred bytes a minute, plus a timed checkpoint every 5 minutes; which of them forces each switch was not separated. A database
  WITHOUT a running Keycloak, or with a different workload, was not measured: raise `absenceWindow` (up to `1d`; the daily base backup
  ends with a WAL switch) if it can sit fully idle.
- A planned outage of the store or of the database makes both fire: declare a `MaintenanceWindow` (alert-provider) instead of
  disabling the alerts.
- The alerts watch the main Cluster only (`db.cloudnativepg.clusterName`); a recovery Cluster with `recovery.archive.enabled` is not covered.
- `thresholdType: above` is `value >= threshold` in HyperDX (the Alert CRD's description), so `failureThreshold: 6` means "6 or more".

What the CI proves (`hack/e2e/backups.sh`, arm "archiving breaks") and what it does not. There is no HyperDX or collector in CI.
Proven: the rendered Alerts are admitted by the real Alert CRD (server-side dry-run, and a mutated one is refused); the Alerts' own
`spec.where`, read back from the cluster, is run by `clickhouse-local` (24.8.14.39, the version the platform runs; the official release
asset, pinned by sha512) over the real logs of the archiving pod in three windows: healthy (failure rows 0, success rows >= 1), with the
destination credential replaced by a wrong value (failure rows >= `failureThreshold`, success rows 0, `ContinuousArchiving` False) and
restored (success rows >= 1, `failed_count` stops rising, `ContinuousArchiving` True), with scope and literal mutation controls. Not proven:
that the collector ships these lines with those attributes, and that HyperDX evaluates the Alert; the rows are built from `kubectl logs`.
`hack/check-archiving-alert.py` gates the render: off is byte-identical to 0.10.0, on renders two scoped Alerts, the refusals hold.

### Moving the destination of a live cluster

Changing `db.cloudnativepg.backup.objectStore.destinationPath` (and, if needed, the credentials) on a running Cluster is a
`helm upgrade -f <values>` and nothing else. Measured by the CI job `e2e-backups` on both CloudNativePG legs (1.30.1 and 1.31.0,
plugin v0.16.0, an empty destination bucket that already exists): the ObjectStore is updated in place; the instance pod is NOT
recreated (same uid, zero restarts, same containers) and `ContinuousArchiving` stays `True` throughout; the archiver reports no
failure (`pg_stat_archiver.failed_count` 0) and the sidecar logs no error or "expected empty archive" check after the change (the
empty-archive check runs only for the first archive of a Cluster); the next WAL segments land in the new bucket and nothing new
is written to the old one; a base backup requested afterwards (`onDemandBackups`) completes in the new bucket and the
ObjectStore's recovery window restarts from it.

What it means: the old bucket keeps its backups and WAL but is no longer part of the recovery window. Point-in-time recovery is
possible only from the new bucket's first base backup onwards, so request one right after the move (`onDemandBackups`, README
"Backups on demand"). To restore something older, point a recovery at the old bucket with `recovery.source.store` below.

### Restoring from a copy in another bucket

Archiving writes to one bucket (the staging bucket, `db.cloudnativepg.backup.objectStore`). Some operators copy only
COMPLETED base backups and their WAL, once and write-once, into a second bucket whose retention lock stops any object being
replaced or deleted (barman cannot archive there directly: it writes `base/<id>/backup.info` twice). A restore then has to
read the locked copy. Set `db.cloudnativepg.recovery.source.store` and the chart renders a second, recovery-only
`ObjectStore` `<clusterName>-recovery-source` with its own destination and credentials, and the recovery Cluster reads from it:

```yaml
db:
  cloudnativepg:
    backup:
      objectStore:            # unchanged: archiving keeps going to the staging bucket
        enabled: true
        destinationPath: s3://staging-bucket/keycloak
        # ... credentials as before
    recovery:
      enabled: true
      clusterName: keycloak-db-restored
      imageName: <the source's image, kubectl get cluster <clusterName> -o jsonpath='{.status.image}'>
      target:
        time: "2026-01-01T12:00:00+00:00"
      source:
        serverName: keycloak-db      # the folder of the copied Cluster; empty = clusterName
        store:
          enabled: true
          destinationPath: s3://locked-copy-bucket/keycloak
          endpointURL: https://store.example.invalid
          s3:
            accessKeyId:
              name: restore-credentials
              key: ACCESS_KEY_ID
            secretAccessKey:
              name: restore-credentials
              key: ACCESS_SECRET_KEY
```

The keys, for installers: `db.cloudnativepg.recovery.source.store.enabled`, `.destinationPath`, `.endpointURL`,
`.s3AddressingStyle`, `.s3.{accessKeyId,secretAccessKey,region}` (Secret references), `.google.applicationCredentials`,
`.externalSecret.*` (the same option as the archiving store, producing `<clusterName>-recovery-source-credentials`) and
`.sidecar.checksumsWhenRequired`. The folder inside the bucket stays `recovery.source.serverName`. When the store is enabled,
`recovery.source.objectStore` defaults to it; naming a different ObjectStore there is refused (naming the store's own name is
accepted). The store needs `recovery.enabled`.

What it is NOT: it has no `retentionPolicy`, no schedule, no WAL or data compression keys (the schema refuses them) and it is
only ever referenced from the recovery Cluster's `externalClusters`, never from a Cluster's `spec.plugins`, so the plugin
neither archives to it nor expires anything in it (plugin-barman-cloud v0.16.0: retention runs only for the ObjectStore a
Cluster's archiving `spec.plugins` entry names, `internal/cnpgi/instance/retention.go:83-104`, which reads
`config.NewFromCluster(cluster)` and fetches `GetBarmanObjectKey()`, the archiving store, not the recovery one).

**Read-only credentials are enough.** On a restore the plugin runs, against the recovery source only, `barman-cloud-backup-list`
(`barman-cloud` v0.7.0 `pkg/command/backuplist.go:104`, called at `restore.go:391`), `barman-cloud-wal-restore` for the backup's first WAL
(`internal/cnpgi/restore/restore.go:212-243`), `barman-cloud-restore`
(`restore.go:169-196`) and then `barman-cloud-wal-restore` for every WAL PostgreSQL asks for
(`internal/cnpgi/common/wal.go:291-308`: no current primary yet = the recovery store). In barman 3.20.1
(`src/barman/clients/cloud_backup_list.py`, `cloud_restore.py`, `cloud_walrestore.py`) none calls `setup_bucket()` (which can
create the bucket) or uploads anything. The one command that can write is `barman-cloud-check-wal-archive`
(`cloud_check_wal_archive.py:58` calls `cloud_interface.setup_bucket()`, i.e. CreateBucket if the bucket is missing), and the
plugin runs it only against the Cluster's ARCHIVING store (`restore.go:105-117` and `249-297`, only when the recovery Cluster
itself archives: `recovery.archive.enabled`), never against the recovery source. So grant the restore identity `s3:GetObject`,
`s3:ListBucket` and `s3:GetBucketLocation` on the copy bucket and nothing else. The CI job `e2e-backups` restores with exactly
such an identity (created in RustFS through its admin API), proves it cannot write, and asserts the bucket listing is unchanged
after the restore.

Also refuse the rest explicitly, with a `Deny` statement in the identity's policy: a `Deny` holds whatever else the identity is
given, and whatever a storage service grants by default. For this identity, on the bucket and everything in it:
`s3:PutObject`, `s3:DeleteObject`, `s3:DeleteObjectVersion`, `s3:PutObjectRetention`, `s3:PutObjectLegalHold`,
`s3:BypassGovernanceRetention`, `s3:PutBucketObjectLockConfiguration`, `s3:PutLifecycleConfiguration` and
`s3:PutBucketVersioning`. Then try one of them with the identity on a test object before you rely on it.

**Copying a backup.** Copy the objects of one completed backup, `<serverName>/base/<backup-id>/`, with `backup.info` LAST (a
copy interrupted before it is not a backup: the catalog entry is what makes it one), and the whole `<serverName>/wals/` tree,
keeping the keys unchanged. A restore from a copy that lacks the first WAL the backup needs, or lacks `backup.info`, FAILS
LOUDLY and never produces a half-restored Cluster; CI asserts both (`first needed WAL`, `no target backup found`).

## Upgrading Keycloak (operator and server)

Upgrade the `keycloak-operator` chart first (it ships the CRDs, which `helm upgrade` delivers, then the operator Deployment),
then the `keycloak` chart, each with explicit values and never `--reuse-values`.

1. **Take a fresh base backup first** (`db.cloudnativepg.backup.objectStore` enabled): add an entry to
   `db.cloudnativepg.backup.objectStore.onDemandBackups` (e.g. `pre-26-8-3`), wait for the `Backup` to be `completed`, and note the time. That is the point you can return to.
2. **Keycloak database migrations are one-way.** The first start of a newer server migrates the schema in place
   (`migration_model`); an older server cannot run against the migrated database.
3. **Rollback is a restore, not a downgrade.** Set `db.cloudnativepg.recovery.enabled`, `recovery.clusterName` and
   `recovery.target.time` (a time before the upgrade, after the backup) and `recovery.imageName` (the main Cluster's `status.image`, read before the upgrade), wait for the restored Cluster, then
   `db.cloudnativepg.serve: recovery` together with the old `keycloak.image` (see "Restoring to a point in time").
   Changes made after that time are not in the restored database.

CI proves the path: the `e2e-upgrade` job installs the released charts (0.9.0, operator 26.6.3), seeds a realm with session settings,
password policy and brute-force protection, a confidential client, a group, a user and a live session, upgrades both charts from the
working tree, and reads everything back (the realm fields identical, the user and group with the same ids, sign-in, the password policy
still enforced, archiving and a new base backup). It then restores the pre-upgrade point (both charts back to the released ones, with the recovery values) and shows the restored database
carries the old `migration_model`, and serves it with the old image. Whether a refresh token from before the upgrade still works is
reported by the job, not asserted.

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
