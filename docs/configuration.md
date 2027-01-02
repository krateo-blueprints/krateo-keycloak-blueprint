---
type: Configuration
title: keycloak-blueprint — configuration
description: The whole values.yaml surface — the Keycloak server, the two db.provider modes (cloudnativepg / external), the bootstrap admin, the operator flag — fully typed by values.schema.json, with the invariants that must hold.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak
tags: [blueprint, keycloak, values, cloudnativepg, configuration]
timestamp: 2026-08-11T00:00:00Z
---

# Configuration

Everything is `helm/keycloak/values.yaml`, fully typed by `helm/keycloak/values.schema.json`. In the
Krateo path those same values are the `spec` of the `Keycloak` composition CR
(core-provider derives the CRD schema from `values.schema.json`), so the tables below
double as the CR field reference.

## The Keycloak server (`keycloak.*`)

| key | default | effect |
|---|---|---|
| `keycloak.name` | `keycloak` | name of the rendered `Keycloak` operator CR. |
| `keycloak.instances` | `1` | server replicas (`spec.instances`). Schema-checked `minimum: 1`; optional (defaulted), so a Composition CR may omit it. |
| `keycloak.hostname` | `https://keycloak.example.com` | the external base URL users and the OIDC clients reach (`spec.hostname.hostname`). **A full `https://` URL** — Keycloak builds the token issuer from it, so the scheme never depends on proxy headers. Schema-checked (`^https://`); optional (defaulted), so a Composition CR may omit it. |
| `keycloak.image` | `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.4.0@sha256:c3bd6141...` | the Krateo Keycloak image, pinned by digest: the official Keycloak 26.8.3 plus the `krateo` login, email and account theme, pre-built with `kc.sh build` (`db=postgres`, `health-enabled=true`, `metrics-enabled=true`) for the **root path** ([krateo-keycloak-theme](https://github.com/krateo-blueprints/krateo-keycloak-theme), `docs/image.md`). An override must be built with the same build options (the operator starts a custom image `--optimized` and ignores build-time options in the custom resource), or set `keycloak.startOptimized: false`. Empty uses the operator's own Keycloak image (a full start). |
| `keycloak.startOptimized` | unset | `spec.startOptimized`. Unset decides it: `true` for the Krateo image at the root path; `false` when `keycloak.http.relativePath` is set (`http-relative-path` is a build-time option and the image is built for the root path, so the server re-augments at every start and **startup is slower**; a re-augmentation builds from the custom resource alone); omitted otherwise (the operator then assumes a custom image is already augmented). `true`/`false` forces it; `true` together with `relativePath` is refused at render. The key is a plain boolean: leave it out rather than setting `null`. |
| `keycloak.startupProbe` | `{}` | `spec.startupProbe` (`failureThreshold`, `periodSeconds`). Empty keeps the operator's default of one-second periods and 600 failures, i.e. up to ten minutes for the server to start; raise `failureThreshold` on slow nodes when the start is unoptimized. |
| `keycloak.http.httpEnabled` | `true` | allow plain HTTP (`spec.http.httpEnabled`). Set `true` when an ingress/Gateway terminates TLS upstream. |
| `keycloak.http.tlsSecretName` | `""` | a cert Secret to terminate TLS **at** Keycloak (`spec.http.tlsSecret`). Leave empty when TLS is terminated in front. |
| `keycloak.http.relativePath` | `""` | serve Keycloak under a path prefix (Keycloak's `http-relative-path`, rendered into `spec.additionalOptions`), e.g. `/keycloak`, for a gateway that exposes several components on one host at per-component paths. Starts with `/`, no trailing slash; `keycloak.hostname` must end with the same path (the render refuses otherwise), and setting `http-relative-path` through `additionalOptions` is refused. |
| `keycloak.http.certificate.enabled` | `false` | have cert-manager issue Keycloak's serving certificate into `tlsSecretName` (which must then be set). DNS names: `<keycloak.name>-service.<namespace>.svc` and `.svc.cluster.local`, plus `extraDnsNames`; usages of a server leaf; ECDSA P-256, key rotated on renewal. |
| `keycloak.http.certificate.issuerRef.{kind,name}` | `ClusterIssuer` / `krateo-private-ca` | the issuer, e.g. [krateo-private-ca](https://github.com/krateo-blueprints/krateo-private-ca), whose issuance policy must allow those names from this namespace. |
| `keycloak.http.certificate.extraDnsNames` | `[]` | additional DNS names. |
| `keycloak.http.certificate.duration` | `""` | certificate lifetime; set it when the issuer's policy bounds the duration. |
| `keycloak.http.certificate.allowSingleInstance` | `false` | with `certificate.enabled` and `keycloak.instances` below 2 the render is refused unless this is `true`. Every renewal restarts Keycloak: with one instance the sign-in page is unavailable for about 11 s and a sign-in in progress starts over; with two the restart is rolling and neither happens (measured once each; open sessions continue in both). Set `keycloak.instances: 2`, or `true` to accept the gap, e.g. when the renewal time is one you chose in a quiet period. |
| `keycloak.ingress.enabled` | `true` | render the operator-managed ingress (`spec.ingress.enabled`). |
| `keycloak.ingress.className` | `""` | ingress class; empty uses the cluster default. |
| `keycloak.proxyHeaders` | `xforwarded` | which proxy headers Keycloak trusts (`spec.proxy.headers`): `""` (none), `forwarded` or `xforwarded`. Whatever the mode, Keycloak believes those headers from any client that can open a connection to it; narrow who can with `keycloak.networkPolicy`. |
| `keycloak.networkPolicy.{http,https,management}` | `{}` (nothing rendered) | who may connect to the Keycloak pods, passed as they are to `spec.networkPolicy` of the Keycloak CR (the operator's own NetworkPolicy). Each key is a list of standard Kubernetes NetworkPolicyPeer (`podSelector` and/or `namespaceSelector`, or an `ipBlock`), ports `http` 8080, `https` 8443, `management` 9000. See below. |
| `keycloak.additionalOptions` | `[]` | extra Keycloak options rendered into `spec.additionalOptions` as `{name, value}` pairs, or `{name, secret: {name, key}}` to take the value from a Secret in the release namespace (exactly one of `value` or `secret` per entry; an empty string as `value` is valid; the render names the entry number when both or neither is set; see [Options from a Secret](#options-from-a-secret)) — e.g. `{name: hostname-strict, value: "false"}` or `{name: metrics-enabled, value: "true"}`. For the Krateo image the chart always adds `{name: metrics-enabled, value: "true"}` (optimized or not) unless you set a `metrics-enabled` entry yourself, which is kept as is: the image is built with it, and the operator creates the ServiceMonitor from the CR's options, not the image. |
| `keycloak.resources`, `db.cloudnativepg.resources` | `{}` / `{}` (nothing rendered) | resource requests and limits (`cpu`, `memory`) of the Keycloak pod and of the database pod, passed to `spec.resources` of the Keycloak custom resource and of the CloudNativePG Cluster; values measured in the README, "Resource requests for Keycloak and its database". Set only requests, no CPU limit. A change replaces the pod. |
| `keycloak.scheduling` | `{}` (nothing rendered) | `spec.scheduling`, passed through: `priorityClassName`, `affinity`, `tolerations`, `topologySpreadConstraints`. See [Scheduling](#scheduling-keycloakscheduling). |
| `keycloak.update.strategy` / `.revision` | `""` / `""` (nothing rendered) | `spec.update`: `RecreateOnImageChange`, `Auto` or `Explicit`; `revision` is required with `Explicit` and refused with any other strategy. See [Update strategy](#update-strategy-keycloakupdate). |
| `keycloak.shutdown.delaySeconds` / `.timeoutSeconds` | `5` / unset | Keycloak's `shutdown-delay` and `shutdown-timeout`, rendered into `spec.additionalOptions`; unset leaves Keycloak's own default (1 and 10 seconds). Together they must be less than 30. See [How a pod stops](#how-a-pod-stops-keycloakshutdown). |
| `keycloak.outgoingHttp.connectTimeoutSeconds` | `5` | how long Keycloak tries to connect to another service over HTTP, 0 to 60 whole seconds; `0` = no limit, nothing rendered. Rendered into `spec.additionalOptions` as `spi-connections-http-client--default--establish-connection-timeout-millis`. See [Connecting to other services](#connecting-to-other-services-keycloakoutgoinghttp). |
| `keycloak.podDisruptionBudget.enabled` | `false` | render a `PodDisruptionBudget` for the Keycloak pods: `maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow`. The operator creates none. Needs Kubernetes 1.27 or later. Measured (kind, Kubernetes 1.35): with two instances a second eviction right after the first is refused (429) and a drain of a node with one Keycloak pod finishes with no failed sign-in request; with ONE instance `disruptionsAllowed` is 1, an eviction is accepted, and a drain finished in 2 seconds with the pod Ready and in 11 seconds with it not Ready (control: a budget of `minAvailable: 1` held the drain until it was stopped after 60 seconds). |
| `keycloak.truststores` | `[]` (nothing rendered) | private certificate authorities for the connections Keycloak makes itself (a mail server, LDAP, an outside sign-in provider), in addition to the public ones it trusts anyway; rendered into `spec.truststores`. Entries `{name, configMap: {name, optional}}` or `{name, secret: {name, optional}}`, exactly one of the two. See below. |

### A private certificate authority (`keycloak.truststores`)

For the connections Keycloak opens itself: a mail server (`realm.smtp` of the realm chart), LDAP, an outside sign-in provider. Keycloak
always trusts the public authorities of its Java runtime; an entry here adds a private one to them, it does not replace them.

```yaml
keycloak:
  truststores:
    - name: mail-ca
      secret:
        name: mail-ca        # a Secret in the release namespace; any key holding PEM (.pem, .crt) or PKCS12 (.p12, .pfx, .pkcs12, no password)
```

Each entry has a `name` and exactly one of `configMap` or `secret`; the chart refuses both, neither, a name used twice, and one Secret
(or ConfigMap) named by two entries. The operator builds the pod volume name from the source name (`truststore-secret-<name>`,
`truststore-configmap-<name>`), and a volume name has at most 63 characters and no dot: a Secret name over 45 characters, a ConfigMap
name over 42, or either with a dot, is refused at render instead of failing when the pod is created. For a Secret, put only the authority's public certificate into it, never a file in which the
authority keeps its private key.

The Keycloak operator watches the sources like the Secrets it already uses: a source whose content changes restarts Keycloak (a
rolling update of its pods), and a source that does not exist and is not `optional: true` holds up the start of Keycloak until it does.

### Restricting who can connect (`keycloak.networkPolicy`)

Keycloak runs with `keycloak.proxyHeaders: xforwarded`, so it believes `X-Forwarded-For`, `-Proto` and `-Host` from any client that can open a
connection to it: a pod that reaches the Service directly can choose the address Keycloak writes into its sign-in events. Listing
`proxy-trusted-addresses` does not fix that here, because pods change address and the list would have to be the whole pod network.
The fix is to narrow who can connect.

The Keycloak operator creates a NetworkPolicy for every Keycloak resource (`spec.networkPolicy`, enabled by default) whose `http`,
`https` and `management` lists are empty. **An empty or missing list means every source.** NetworkPolicies only add permissions, so a second
policy from this chart next to the operator's would change nothing; the operator's is narrowed through the CR, and this chart passes the
lists on:

```yaml
keycloak:
  networkPolicy:
    http:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: example-gateway
        podSelector:
          matchLabels:
            app.kubernetes.io/name: example-gateway
    management:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: example-monitoring
```

- A list left empty (or the whole key at its default `{}`) renders nothing: the operator's policy stays as it is, open.
- A peer is a standard Kubernetes `NetworkPolicyPeer`. A peer with no field (`{}`) is refused (Kubernetes reads it as every source), and so is an `ipBlock`
  combined with a selector (use two peers). The schema is closed: unknown fields are refused. The `podSelector` and `namespaceSelector` of one peer are combined with AND.
- **List the gateway AND every in-cluster caller in `http` before setting anything.** A caller that is missing loses its access, and for the sign-in path
  that means no sign-in. Callers to look for: whatever serves the public address (the gateway), the components that sign in or call the admin API from
  inside the cluster, a service that fetches the discovery document or the signing keys, and the clients of any in-cluster URL you configured.
  If objects are managed through a provider that delegates calls to another component (keycloak-config-kog does this through snowplow's RESTActions),
  that component is a caller too, and so is the External Secrets Operator that fetches the provider's token. A RESTAction somebody writes themselves that calls
  Keycloak is sent by snowplow's pods as well. Pod labels and namespaces differ per installation; read them from the pods.
- Metrics and health scrapers use the **management** port (9000); list them under `management`. The kubelet's probes are not blocked by NetworkPolicy in common plugins.
- The policy covers only the Keycloak pods, not the database: the database's port 5432 stays reachable as before (backup and restore jobs depend on it).
- The operator keeps the Keycloak pods able to reach each other (clustering) whatever the lists say.
- The policy is only enforced if the cluster's network plugin implements NetworkPolicy; on one that does not, setting it has no effect.
- The restriction leaves only the listed callers able to set those headers. For the address Keycloak records in its events to be right, the gateway must also replace `X-Forwarded-For` with the address it has verified itself; a gateway that passes on what the client sent passes on a forged value.

## Database (`db.*`)

| key | default | effect |
|---|---|---|
| `db.vendor` | `postgres` | the DB vendor (`spec.db.vendor`). Schema-required. |
| `db.database` | `keycloak` | the database name. In cloudnativepg mode CNPG bootstraps it. Schema-required. |
| `db.provider` | `cloudnativepg` | how Postgres is provided. Schema enum: `cloudnativepg`, `external`. Schema-required. |

### `cloudnativepg` mode (`db.cloudnativepg.*`)

Rendered as a `postgresql.cnpg.io/v1` `Cluster` (`templates/cluster-cnpg.yaml`); the
`Keycloak` CR is wired to the `<cluster>-rw` Service and `<cluster>-app` Secret CNPG
publishes.

| key | default | effect |
|---|---|---|
| `db.cloudnativepg.clusterName` | `keycloak-db` | the `Cluster` name; drives the `<name>-rw` Service and `<name>-app` Secret the `Keycloak` CR consumes. Schema-required. |
| `db.cloudnativepg.instances` | `1` | PostgreSQL instances: one primary, the others standbys that can take over. For a database that has to survive the loss of a machine set 2 or more together with the next three keys; see "More than one database instance" below. Schema-required, `minimum: 1`. |
| `db.cloudnativepg.primaryUpdateMethod` | `""` | how the primary is replaced when its pod has to change (CNPG `spec.primaryUpdateMethod`): `restart` in place, or `switchover`, where a standby becomes the primary first. Empty: nothing is rendered and the operator's default applies, `restart`. With one instance both are a restart. A change restarts nothing. Applies to every `Cluster` the chart renders. |
| `db.cloudnativepg.affinity.podAntiAffinityType` / `.topologyKey` | `""` / `""` | how strictly the database pods are kept apart (CNPG `spec.affinity`): `required` never puts two of them in one place, `preferred` may. `topologyKey` is the node label that says what one place is; empty = the machine (`kubernetes.io/hostname`). Both empty: nothing is rendered and the operator's rule applies, `preferred` over machines. **A change replaces every database pod, the primary too.** Applies to every `Cluster` the chart renders. |
| `db.cloudnativepg.synchronous.dataDurability` | `""` | synchronous replication (CNPG `spec.postgresql.synchronous`, method `any`, number 1): `preferred` (needs 2 instances) or `required` (needs 3). Empty: nothing is rendered, replication is asynchronous. A change restarts nothing. Applies to every `Cluster` the chart renders. |
| `db.cloudnativepg.owner` | `keycloak` | role that owns the database; also the `-app` Secret username. Schema-required. |
| `db.cloudnativepg.imageName` | `""` | pin a Postgres image (e.g. `ghcr.io/cloudnative-pg/postgresql:17`); empty uses the CNPG default. In production set it to the live `kubectl get cluster <clusterName> -o jsonpath='{.status.image}'` (pinning the same string is a no-op), **before an update of the operator**. **Once set, never take it out:** the operator then puts in its own default, which can be the next PostgreSQL major (19 with CloudNativePG 1.31), and there is no way back. Required after the promotion of a restored Cluster; the render refuses it otherwise while `recovery.clusterName` still names that Cluster. The chart has no default, because a new default could trigger a major upgrade on existing installs. |
| `db.cloudnativepg.serviceAccount` | `operator` | who looks after the ServiceAccount of the database pods (CNPG `spec.serviceAccountName`): `operator` (renders nothing), `existing` or `create`. The last two keep the way back from CloudNativePG 1.31 to 1.30 open through the chart version alone. See "The ServiceAccount of the database" below. |
| `db.cloudnativepg.storage.size` | `1Gi` | PVC size. |
| `db.cloudnativepg.storage.storageClass` | `""` | storage class; empty uses the cluster default. |
| `db.cloudnativepg.walStorage.{size,storageClass}` | `""` / `""` | a separate PVC for the WAL (CNPG `spec.walStorage`); `size` empty renders nothing, `storageClass` needs `size`. Can be added to a running cluster (the instance restarts; one instance means about 20 s without a database, so plan it), never removed again: CNPG refuses, and every later upgrade with the size empty fails. Also on the restored Cluster. See the README, "How big the database volume should be" |
| `db.cloudnativepg.backup.volumeSnapshot.className` | `""` | a VolumeSnapshotClass for CNPG volume-snapshot backups of the database (GKE: driver `pd.csi.storage.gke.io`). Set it, then a CNPG `Backup` with `method: volumeSnapshot` snapshots the PVC and a new Cluster restores from it (`bootstrap.recovery.volumeSnapshots`). The class is cluster infrastructure, not rendered here. Empty renders no backup configuration. |
| `db.cloudnativepg.backup.objectStore.enabled` | `false` | object-store backups with point-in-time recovery through the CNPG barman-cloud plugin (plugin-barman-cloud v0.16.0, CloudNativePG >= 1.30, cert-manager). Renders an `ObjectStore`, the Cluster's `spec.plugins` entry and a `ScheduledBackup`; refuses to render when the plugin's `ObjectStore` kind is not served. See the README section "Backups and point-in-time restore". |
| `db.cloudnativepg.backup.objectStore.destinationPath` / `.endpointURL` / `.serverName` | `""` | `s3://` or `gs://` path (required when enabled); endpoint of an S3-compatible store; folder in the store (empty = the cluster name). |
| `db.cloudnativepg.backup.objectStore.s3.*` / `.google.*` | empty | credentials by Secret reference `{name, key}` only: `s3.accessKeyId`, `s3.secretAccessKey`, optional `s3.region`; or `google.applicationCredentials`. `google.gkeEnvironment: true` (ambient workload identity) was removed and is refused; `false` (the old default) is accepted and does nothing. Exactly one kind; none, two or a missing name/key refuses to render. There is no field for a literal secret. |
| `db.cloudnativepg.backup.objectStore.retentionPolicy` | `""` | barman recovery window (`30d`, `4w`, `3m`); empty keeps everything. |
| `db.cloudnativepg.backup.objectStore.wal.compression` / `.wal.maxParallel` / `.data.compression` | `""` / `0` / `""` | plugin compression (enums per the plugin) and WAL archive parallelism (0 = plugin default). |
| `db.cloudnativepg.backup.objectStore.externalSecret.enabled` | `false` | produce the credential Secret from an External Secrets Operator `ExternalSecret` (`external-secrets.io/v1`) named `<clusterName>-objectstore-credentials`; the ObjectStore references the Secret it produces. Mutually exclusive with `s3.*` / `google.*`; needs `objectStore.enabled`. |
| `db.cloudnativepg.backup.objectStore.externalSecret.secretStoreRef.kind` / `.name` | `ClusterSecretStore` / `""` | the store ESO reads (`ClusterSecretStore` or `SecretStore`); `name` is required when enabled. |
| `db.cloudnativepg.backup.objectStore.externalSecret.refreshInterval` | `1h` | how often ESO re-reads the remote secret. |
| `db.cloudnativepg.backup.objectStore.externalSecret.s3.accessKeyId` / `.secretAccessKey` / `.region` | `{key, property}` empty | the REMOTE `key` (and optional `property`) of each value; `accessKeyId` and `secretAccessKey` are both required for the s3 kind, `region` is optional. |
| `db.cloudnativepg.backup.objectStore.externalSecret.google.applicationCredentials` | `{key, property}` empty | the remote key of the service-account JSON key (the google kind). Exactly one of s3 / google. |
| `db.cloudnativepg.backup.objectStore.s3AddressingStyle` | `""` | passed to the plugin's `s3AddressingStyle` (`auto`, `virtual`, `path`); empty = the plugin default. For S3-compatible stores that need path-style. |
| `db.cloudnativepg.backup.objectStore.sidecar.checksumsWhenRequired` | `false` | `true` sets `AWS_REQUEST_CHECKSUM_CALCULATION` and `AWS_RESPONSE_CHECKSUM_VALIDATION` to `when_required` on the plugin sidecar (`instanceSidecarConfiguration.env`), the plugin's documented workaround for S3-compatible stores that reject boto3's default checksums (the sidecar ships boto3 1.43.126). See the README section on Google Cloud Storage. |
| `db.cloudnativepg.backup.objectStore.scheduledBackup.schedule` / `.immediate` / `.backupOwnerReference` | `0 0 2 * * *` / `true` / `self` | CNPG six-field cron; take a base backup at once (PITR needs one); `none`, `self` or `cluster`. |
| `db.cloudnativepg.backup.objectStore.onDemandBackups` | `[]` | names of base backups to take once: each renders a `Backup` `<clusterName>-<name>` (method `plugin`), kept on removal (`helm.sh/resource-policy: keep`); DNS labels, unique, needs `enabled`. The base backup after enabling on an existing Cluster, or before an upgrade. README: "Backups on demand". |
| `db.cloudnativepg.backup.objectStore.alerts.enabled` | `false` | render two `Alert` objects (`observability.krateo.io/v1alpha1`) on the WAL archiving: `<clusterName>-wal-archiving-failing` and `<clusterName>-wal-archiving-stopped`. Needs `objectStore.enabled` (refused otherwise), the Alert CRD (`alert-provider-crds`, not installed by this chart) and container logs in HyperDX. README: "Alerting on archiving". |
| `db.cloudnativepg.backup.objectStore.alerts.interval` / `.failureThreshold` | `15m` / `6` | evaluation window of the failures alert (`1m`, `5m`, `15m`, `30m`, `1h`, `6h`, `12h`, `1d`) and the number of failed archive attempts in it at which it fires (`value >= threshold`; PostgreSQL retries 3 times in a burst, so 6 is a failure that lasts). |
| `db.cloudnativepg.backup.objectStore.alerts.absenceWindow` | `15m` | the stopped alert fires when no WAL file was archived in this window (`15m` to `1d`; must exceed CloudNativePG's `archive_timeout` of 5min, so `1m` and `5m` are refused). Raise it for a database that can sit idle. |
| `db.cloudnativepg.backup.objectStore.alerts.runbook` | `""` | replaces the chart's runbook (read the `ContinuousArchiving` condition, `pg_stat_archiver` and the sidecar log; do not delete the pod) on both alerts; at most 3000 characters. |
| `db.cloudnativepg.recovery.enabled` / `.clusterName` | `false` / `""` | render a SECOND Cluster, bootstrapped (`bootstrap.recovery`) from the object store through the barman-cloud plugin, next to the untouched main Cluster. `clusterName` is required and must differ from `db.cloudnativepg.clusterName`. |
| `db.cloudnativepg.recovery.imageName` | `""` | **required when `recovery.enabled`** (the render refuses without it): the PostgreSQL image of the recovery Cluster. A physical restore cannot cross a PostgreSQL major and the operator's default image for new clusters may be newer than the source's (CloudNativePG 1.31: PostgreSQL 19). Use the source's: `kubectl get cluster <clusterName> -o jsonpath='{.status.image}'`. |
| `db.cloudnativepg.recovery.serviceAccount` | `operator` | the same for the restored Cluster; not inherited from `db.cloudnativepg.serviceAccount`. Set it together with the restore. |
| `db.cloudnativepg.recovery.source.objectStore` / `.source.serverName` | `""` / `""` | the ObjectStore to read (empty = this chart's own) and the source's folder in it (empty = the main clusterName). |
| `db.cloudnativepg.recovery.source.store.enabled` | `false` | render a second, recovery-only `ObjectStore` `<clusterName>-recovery-source` with its own destination and credentials, and make `recovery.source.objectStore` default to it: a restore from a COPY of the archive in another bucket (for example a write-once, retention-locked one), while archiving keeps writing to `backup.objectStore`. Needs `recovery.enabled`; a different explicit `recovery.source.objectStore` is refused. Never archives, no retention. README: "Restoring from a copy in another bucket". |
| `db.cloudnativepg.recovery.source.store.destinationPath` / `.endpointURL` / `.s3AddressingStyle` | `""` | `s3://` or `gs://` path of the copy (required when enabled); endpoint of an S3-compatible store; `auto`, `virtual` or `path`. The folder in the bucket is `recovery.source.serverName`. |
| `db.cloudnativepg.recovery.source.store.s3.*` / `.google.*` | empty | read credentials by Secret reference `{name, key}` only, same kinds and refusals as `backup.objectStore`; read-only credentials are enough. |
| `db.cloudnativepg.recovery.source.store.externalSecret.*` | off | the same ExternalSecret option as `backup.objectStore.externalSecret.*`, producing `<clusterName>-recovery-source-credentials`. |
| `db.cloudnativepg.recovery.source.store.sidecar.checksumsWhenRequired` | `false` | as `backup.objectStore.sidecar.checksumsWhenRequired`, for the recovery-only store. |
| `db.cloudnativepg.recovery.target.time` / `.lsn` / `.name` | `""` | the recovery target; at most one; none = the latest archived WAL. |
| `db.cloudnativepg.recovery.archive.enabled` / `.serverName` | `false` / `""` | let the recovery Cluster archive to this chart's ObjectStore under its own serverName (default its clusterName); the source's and the main's serverName are refused. It also renders a ScheduledBackup `<recovery clusterName>-objectstore` for the restored Cluster (the settings of `backup.objectStore.scheduledBackup`); the same name the main template renders after the promotion, so the schedule is taken over. At promotion set `backup.objectStore.serverName` to the folder the restored database already uses (README, "Promoting the restored cluster"). |
| `db.cloudnativepg.serve` | `main` | which Cluster the `Keycloak` CR connects to (its `-rw` host and `-app` Secret): `main` or `recovery`. `recovery` is refused unless `recovery.enabled`. |

#### More than one database instance

With `instances: 2` alone both pods can run on the same machine, and the standby may be a moment behind. Every
replacement of the primary also takes the operator's default way, a restart in place. Three keys close these gaps:

```yaml
db:
  cloudnativepg:
    instances: 2
    primaryUpdateMethod: switchover
    affinity:
      podAntiAffinityType: required
    synchronous:
      dataDurability: preferred
```

**What to choose.** For a sign-in service that has to survive the loss of a machine: exactly these values, on at least three machines that can run the
database. `required` keeps the two instances apart, `switchover` turns a planned change from more than three minutes without writes into seconds, and
`preferred` loses no confirmed write when the primary's machine dies. Its price is a wait of about 47 seconds when the standby's machine dies. Leave
`dataDurability` empty only if that wait is worse for you than losing the last writes. Take `required` for `dataDurability` only with three or more
instances, and only if no write may ever exist in one place alone. Run the database operator with two pods on different machines as well: the row about
its only pod, under "Measured" below, shows why.

**Different machines.** With `required` Kubernetes never puts two of these pods on one machine. If no other machine is free, the second pod stays
`Pending` and the database runs with one instance until there is one, so plan at least one machine more than instances if the count should stay
complete while a machine is away. A volume that exists on one machine only keeps its pod there, whatever the rule says.

**Synchronous replication.** A write is confirmed only once the standby has it too, so no confirmed write is lost with the primary. With `preferred`
the primary goes on alone when the standby is away: sign-in keeps working, and what is written in that time exists once. With `required` writes stop
for as long as no standby is there; with two instances the loss of one would stop every sign-in, so the chart accepts `required` only from three on.

- **The price of `preferred`:** the operator takes a standby off the list when its pod is not ready. A standby that stops in an orderly way leaves at
  once. When its machine fails, Kubernetes notices only after a while (50 seconds with its own defaults), and until then writes wait, also those of
  Keycloak. With asynchronous replication they would not. In the measurement below the sign-in tried every second was answered all the same.
- **`required` on a database that has fewer than three instances today:** raise `instances` first, wait until the new ones are ready, then set the
  word. In one step the writes wait until the first standby has copied the database.

**How the primary is replaced.** A new image, other resources, a changed `affinity` or an update of the operator replaces every database pod, standbys
first and the primary last. With `restart` (the operator's default) the primary stops in place: it first waits for open connections to end, up to the
`smartShutdownTimeout` of its `Cluster` (180 seconds on databases made by CloudNativePG 1.30), and takes no new ones meanwhile. With `switchover` a
standby that already runs the new pod becomes the primary, and the old one stops without that wait. With one instance there is nobody to switch to,
so both words are a restart. The operator refuses a change of the image together with PostgreSQL parameters under `switchover`; this chart renders no
parameters, so that only matters if you set some on the `Cluster` by other means.

**Changing it on a database that is in use.** `instances`, `synchronous` and `primaryUpdateMethod` restart nothing; `affinity` replaces every pod.

- **From one instance to two:** set `instances`, `primaryUpdateMethod: switchover`, `affinity` and `synchronous` in one upgrade. The operator first
  makes the second instance, by the new rule, and waits until it is ready; only then does it replace the primary, by a switchover.
- **Two instances already, without the keys:** set `primaryUpdateMethod: switchover` before `affinity`, or together with it.
- **Back to a chart version without the keys:** that version takes all of them off at once, `primaryUpdateMethod` too, so the primary restarts in
  place. First empty `affinity` with this version, wait until both instances are ready, then change the version: nothing is replaced in that step.
  The instances and the data stay.

**Disruption rule.** The operator makes a `PodDisruptionBudget` for the primary that never allows its eviction. With two or more instances a drain
first makes another instance the primary and then goes on; with one instance it waits. The chart has no key for it: this is the right rule.

**Measured** with `hack/e2e/db-instances.sh` on a test cluster (kind, Kubernetes 1.37 with its default times, PostgreSQL 18.6, 92 MB of data, two
Keycloak pods, about 90 database writes and one sign-in a second), one run per operator version. Seconds are the longest time without a confirmed
write; a sign-in is a token request with a password. Read them as a size, not as a promise: the volumes were in a folder that all machines share, so the
time a storage system needs to move a volume is not in them.

| a machine is lost or emptied, two instances on different machines | CloudNativePG 1.30.0 | CloudNativePG 1.31.0 |
|---|---|---|
| the primary's machine is drained | 7 s | 5 s |
| the primary's machine dies, four cases each (synchronous or not, fast or slow line) | 70 to 75 s | 70 to 77 s |
| the standby's machine dies, asynchronous | 0 s | 0 s |
| the standby's machine dies, `preferred` | 48 s, no failed sign-in | 47 s, no failed sign-in |
| the primary's machine dies and the operator's only pod was on it | 387 s | 380 s |
| the same with two operator pods on different machines, the one that leads on the lost machine | 72 s | 73 s |
| confirmed writes lost with the primary's machine, line to the standby 300 ms slower | asynchronous 18, `preferred` 0 | asynchronous 16, `preferred` 0 |

When the primary's machine died, sign-ins failed for 73 to 92 seconds, and for 392 and 397 seconds with the operator's only pod on it. Only
the operator makes a standby the primary, and Kubernetes starts its pod on another machine only after about six minutes. The operator's chart runs one
pod by default. With two pods on different machines the other one leads after about 15 seconds, sign-ins failed for 73 and 80 seconds, and an update of
the operator still works with two machines free. Two pods are better than keeping one pod away from the primary's machine: a pod is placed once, when it
starts, and the primary moves. The values for the operator's own chart (two pods were measured with CloudNativePG 1.30.1, where a
single pod took 387 s as well, and with 1.31.0; `matchLabelKeys` needs Kubernetes 1.31 or later):

```yaml
replicaCount: 2
affinity:
  podAntiAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
        labelSelector:
          matchLabels:
            app.kubernetes.io/name: cloudnative-pg
        matchLabelKeys:
          - pod-template-hash
```

| a planned change | CloudNativePG 1.30.0 | CloudNativePG 1.31.0 |
|---|---|---|
| one instance to two with all keys in one upgrade, `restart` | 196 s | 196 s |
| the same with `switchover` | 8 s | 4 s |
| two instances, `affinity` set, `restart` | 196 s | 196 s |
| two instances, `affinity` set or emptied, `switchover` | 7 to 8 s | 3 to 5 s |
| back to the chart version before, directly | 193 s | 193 s |
| back in two steps: `affinity` emptied with `switchover`, then the chart version before | 7 s, then 0 s | 5 s, then 0 s |

The databases were made by CloudNativePG 1.30.0 in both columns, so the 180 seconds of `smartShutdownTimeout` are in every `restart`. No planned change
lost a confirmed write.

#### The ServiceAccount of the database

The database pods run with a ServiceAccount named like their `Cluster`. One word says who looks after it; the name is always the same, so the rights
(the operator's Role and RoleBinding) are always there.

| word | what it does | for |
|---|---|---|
| `operator` | renders nothing: the operator generates and manages the account | the default |
| `existing` | the `Cluster` names the account, which exists; the operator uses it and leaves it as it is | a database that exists already |
| `create` | the same, and the chart makes the account, or takes over the one the operator made, and opens it (kept when the release is removed) | a new database, also a restored one; the repair below |

**Why.** From CloudNativePG 1.31 on the operator sets `automountServiceAccountToken: false` on the accounts it manages and mounts the token in another
way. CloudNativePG 1.30 does not know that: a pod it creates with such an account gets no token and does not start. An account that the `Cluster`
names is left alone, so the way back to 1.30 stays open. It has to be set per database; the restored Cluster has its own key
(`recovery.serviceAccount`).

- **An existing database: set `existing` before the operator is updated to 1.31.** The database pods do not restart. Once 1.31 runs, the account is
  closed already and `existing` leaves it closed: then use the repair.
- **A new database: set `create` from the start.** With `existing` the operator waits for an account that nobody makes: no pod, the phase
  `Unable to create required cluster objects` and a warning event `ServiceAccountNotFound`. Set `create` and it goes on.
- **The repair: `create` for a database whose account the operator closed.** The chart takes the account over and opens it.
  - The operator still runs 1.31: set `create`, then put the operator back to 1.30.
  - The operator already runs 1.30 and the database does not start: set `create`, then delete the pod that does not start once
    (`kubectl delete pod <clusterName>-1`), because a pod gets its token only when it is made. Putting the operator forward to 1.31 alone does not
    help: it does not replace a pod that is not ready.
  - Plain Helm stops with `exists and cannot be imported into the current release: invalid ownership metadata`. Add `--take-ownership` to that one
    `helm upgrade` (Helm 3.17 or later). Through Krateo nothing more is needed.
  - The account still has the `Cluster` as its owner, so it is removed when you delete the `Cluster`. If you make the `Cluster` again at once and it
    reports `ServiceAccountNotFound`, change any value once more: the next upgrade makes the account again.
- **Changing the word later** keeps the account and its rights. Changing to `operator` on 1.31 closes the account, and the way back is gone; changing an
  account of the chart back to `create` opens it again. An older chart version ignores `db.cloudnativepg.serviceAccount`, which has the same effect as
  `operator`; it refuses `recovery.serviceAccount`, so take that one out of your values first.
- **Pull secrets.** The operator adds its own image pull secret only to accounts it manages. If your CloudNativePG operator uses one, add it to the
  account the chart made.
- **Versions.** The field exists from CloudNativePG 1.29.0 on; these words are meant for 1.30.1 or later. Check that it arrived:
  `kubectl get clusters.postgresql.cnpg.io <clusterName> -o jsonpath='{.spec.serviceAccountName}'`.
- **Who installs the chart** needs the right to read, create and change ServiceAccounts with `create`.

### `external` mode (`db.host`, `db.port`, `db.secret.*`)

Bring your own reachable Postgres. `spec.db.host`/`port` point at these; credentials come
from `db.secret`.

| key | default | effect |
|---|---|---|
| `db.host` | `keycloak-postgres` | the external Postgres host. |
| `db.port` | `5432` | the external Postgres port. |
| `db.secret.create` | `true` | render a credentials Secret from the literals below. **Dev only** — set `false` in production and reference an existing/ESO-synced Secret. |
| `db.secret.name` | `keycloak-db` | the credentials Secret name. Schema-required. |
| `db.secret.usernameKey` / `.passwordKey` | `username` / `password` | keys within the Secret the `Keycloak` CR reads. Schema-required. |
| `db.secret.username` | `keycloak` | the username written when `create: true`. |
| `db.secret.password` | `""` | the external database's password, written when `create: true`. **Required** in that case: an empty value or `change-me` makes the render fail, because the password must match your database and cannot be generated. Use `create: false` with your own Secret to keep it out of values entirely. |

## Bootstrap admin (`bootstrapAdmin.*`)

A temporary admin for first login and creating the KOG service-account client.

| key | default | effect |
|---|---|---|
| `bootstrapAdmin.enabled` | `true` | wire `spec.bootstrapAdmin.user.secret` into the `Keycloak` CR. |
| `bootstrapAdmin.secret.create` | `true` | render the admin Secret from the literals below. Set `false` to reference an existing one. |
| `bootstrapAdmin.secret.name` | `keycloak-bootstrap-admin` | the admin Secret name. Schema-required. |
| `bootstrapAdmin.secret.username` | `admin` | the bootstrap user's name, written when `create: true`. This chart names the user, so it is never the operator's `temp-admin`. |
| `bootstrapAdmin.secret.password` | `""` (generated) | empty: the chart **generates** a 32-character password on first install and **reuses** the one already in the Secret on every upgrade. Set it only to choose one yourself. |
| `bootstrapAdmin.service.enabled` | `true` | also bootstrap an admin **service account** (a confidential client, `client_credentials`) via `spec.bootstrapAdmin.service.secret`. It is what keycloak-config-kog authenticates as, so the KOG's credential is never created by hand. |
| `bootstrapAdmin.service.secret.create` | `true` | render the service-account Secret (keys `client-id`, `client-secret`, the operator's names). Set `false` to reference an existing one. |
| `bootstrapAdmin.service.secret.name` | `keycloak-bootstrap-service` | the service-account Secret name. |
| `bootstrapAdmin.service.secret.clientId` | `krateo-bootstrap` | the client id in the master realm. |
| `bootstrapAdmin.service.secret.clientSecret` | `""` (generated) | empty: generated on first install and **reused** on every upgrade, by the same gated helper as the password. |

Both bootstrap accounts are **temporary** by Keycloak's own definition. The planned end state:
keycloak-config-kog uses the service account to create its permanent `krateo-kog` client and a
permanent human admin, switches to them, and deletes both bootstrap accounts. Until
keycloak-config-kog can authenticate with the service account directly, use it (or the user) to
create `krateo-kog` as described in [usage](./usage.md).

Read the password with
`kubectl get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d`.

**The operator applies the bootstrap admin only on the server's first start.** After that
the password lives in Keycloak's database, and changing the Secret changes nothing. That is
why the chart reuses the existing value instead of regenerating it (a regenerated Secret
would stop matching the live admin), and it is gated in CI by
`hack/check-bootstrap-password.py`.

**Installs first created with chart <= 0.2.0** that never set this value got the public
default `change-me`, and upgrading does not change a live password. The chart's NOTES print a
warning when the Secret still holds it. Change the admin password in the console.

## Operator (`operator.*`)

| key | default | effect |
|---|---|---|
| `operator.install` | `false` | convenience flag to install the Keycloak Operator + CRDs with this release. Default `false`: the operator is normally a cluster-wide prerequisite ([usage](./usage.md)). |
| `operator.version` | `26.0.0` | the operator release these prerequisite URLs target. |

## Invariants

- **`keycloak.hostname` is a stable `https://` URL.** OIDC federation (Krateo `authn`,
  Keystone/Horizon) is hostname-sensitive; a token minted against one issuer fails
  elsewhere. A bare host is refused by the schema: behind a TLS-terminating proxy that
  does not send `X-Forwarded-Proto`, it made Keycloak advertise an `http://` issuer.
- **A path prefix is set once, in `keycloak.http.relativePath`, and `hostname` carries it.** With
  `relativePath: /keycloak` and `hostname: https://portal.example.com/keycloak`, Keycloak serves only
  under `/keycloak` (the root answers 404), the issuer is `https://portal.example.com/keycloak/realms/<realm>`
  whatever path a request arrives on, and the operator moves its probes to `/keycloak/health/*` on the
  management port (measured on GKE with keycloak-operator 0.3.0 and Keycloak 26.6.3). Route
  `<prefix>/realms/` and `<prefix>/resources/` to the Service **without** rewriting the path; the admin
  console (`<prefix>/admin/`) is reached in-cluster and need not be exposed. In-cluster callers use the
  prefix too, e.g. keycloak-config-kog's `keycloak.baseUrl` `http://keycloak-service.<ns>.svc.cluster.local:8080/keycloak`.
- **Set `hostname-strict=false` when in-cluster callers use the Service name.** Add it
  via `keycloak.additionalOptions` so the config KOG can reach the server by its
  in-cluster Service rather than the public hostname.
- **In `cloudnativepg` mode the CNPG operator must be installed.** The chart renders the
  `Cluster` CR but not the operator that reconciles it; without CNPG the credentials
  Secret and `-rw` Service the `Keycloak` CR references are never created.
- **The external DB password is never defaulted.** With `db.provider: external` and
  `db.secret.create: true`, the render fails unless `db.secret.password` is set (and is not
  `change-me`). It must match your database, so the chart cannot generate it. Prefer
  `create: false` with an existing or ESO-synced Secret. The bootstrap admin password, by
  contrast, is generated (above).
- **`db.provider` picks exactly one backing store.** `cloudnativepg` renders the
  `Cluster` and ignores `db.host`/`db.secret`; `external` uses `db.host`/`db.secret` and
  renders no `Cluster`.

### Scheduling (`keycloak.scheduling`)

`keycloak.scheduling` is passed to `spec.scheduling` of the Keycloak custom resource as given (default `{}`: nothing is rendered). Its keys are the four of the operator: `priorityClassName`, `affinity`, `tolerations`, `topologySpreadConstraints`; below them the content is a standard Kubernetes one and the operator's custom resource validates it.

What the operator does by itself (Keycloak operator 26.8.3, `KeycloakDeploymentDependentResource.handleScheduling`, and its documentation, `docs/guides/operator/advanced-configuration.adoc`): when the pods have no `topologySpreadConstraints`, it adds two soft ones, one per zone (`topology.kubernetes.io/zone`) and one per node (`kubernetes.io/hostname`), `maxSkew: 1`, `whenUnsatisfiable: ScheduleAnyway`. It sets no affinity. **Soft means the scheduler may still put two pods on one node**, for example on a cluster with one node or when one node has all the room. Your own `topologySpreadConstraints` **replace both defaults**; `affinity` on its own leaves them in place.

The pods carry four labels to select on: `app: keycloak`, `app.kubernetes.io/managed-by: keycloak-operator`, `app.kubernetes.io/instance: <keycloak.name>` and `app.kubernetes.io/component: server`.

Pods on different machines, required, with the zone spread kept soft:

```yaml
keycloak:
  instances: 2
  scheduling:
    topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: DoNotSchedule
        labelSelector:
          matchLabels:
            app: keycloak
            app.kubernetes.io/managed-by: keycloak-operator
            app.kubernetes.io/instance: keycloak
            app.kubernetes.io/component: server
      - maxSkew: 1
        topologyKey: topology.kubernetes.io/zone
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels:
            app: keycloak
            app.kubernetes.io/managed-by: keycloak-operator
            app.kubernetes.io/instance: keycloak
            app.kubernetes.io/component: server
```

With fewer machines than instances, a required rule leaves a pod `Pending`, and so does a rolling update when there is no room for the replacement pod. The update Job of the `Auto` update strategy (see below) inherits this scheduling.

### Update strategy (`keycloak.update`)

`keycloak.update.strategy` is `spec.update.strategy` of the Keycloak custom resource; empty (the default) renders nothing and the operator uses its own default. What each does (Keycloak operator 26.8.3, `docs/guides/operator/rolling-updates.adoc` and `update/impl/*UpdateLogic.java`):

| strategy | a change of the image name or tag | other changes of the CR |
|---|---|---|
| `RecreateOnImageChange` (the operator's default) | **stops all pods, then starts them: downtime, also with two instances** | rolling, one pod at a time |
| `Auto` | the operator runs a Job that compares the current and the new image: rolling for the same Keycloak version or a newer patch version of the same `major.minor` line, otherwise a recreate; any failure of the Job is a recreate | the same decision |
| `Explicit` | rolling while `keycloak.update.revision` is unchanged, a recreate when it changes (also the first time `Explicit` is set) | the same |

So with the operator's default every change of `keycloak.image` stops all pods, a new theme tag included, even with `keycloak.instances: 2`. A renewal of the serving certificate is a different case: it changes neither the image, the arguments nor the environment, so it is always a rolling update whatever the strategy.

`keycloak.update.revision` is required with `Explicit` (the operator's custom resource is refused without it) and is refused with any other strategy, because only `Explicit` reads it and a key that does nothing is a trap. `Auto` starts a Job with the new image next to the pods, so it needs the image pulled and room for one more pod while it runs; the operator's service account needs rights on Jobs and Pods in the namespace, which the operator chart gives it.

**Measured** (kind, Kubernetes 1.35, two instances, a sign-in tried every second and one sign-in left open across the change, operator and Keycloak in the same namespace; `hack/e2e/availability.sh`): a change of the image tag with the default strategy left the sign-in page unavailable for 13 to 15 seconds (three runs) and the open sign-in did not complete; with `Auto` the same change was rolling, with no failed request and the open sign-in completing, the update Job took about 10 seconds and the operator needed no right beyond what its chart grants; `Explicit` recreated the first time and on a new revision (13 to 14 seconds down) and rolled with an unchanged revision (none down). A renewal of the certificate was rolling under all three strategies, with no failed request. `Auto` rolled both when it was set in the same step as the image change and when it was already set and only the image changed (and back). With `Auto`, the required spread and 3 instances on 3 machines (every machine held a Keycloak pod) the update Job still found room (its pod ran after 6 seconds and finished after 11), and the change rolled with no failed request in 80 seconds. Without room for the Job (no machine with space for one more pod) the change waits for it; for how long is not known. All rows with `keycloak.scheduling` set to the required spread over nodes; the operator's default placement was measured only in the first rows.

**Recommendation:** for a release that changes the image tag within one `major.minor` line (themes, patch versions) set `keycloak.update.strategy: Auto` together with `keycloak.instances: 2` or more. With `Auto` the operator decides per change: rolling when it finds the two images compatible, otherwise a recreate as with the default. Not measured: a change of the `major.minor` version (a recreate is expected), a Keycloak in another namespace than the operator (the operator chart grants its rights in its own release namespace only, so that layout is not supported by this chart), and the operator releases after 26.8.3.

### How a pod stops (`keycloak.shutdown`)

Kubernetes tells a pod to stop at the same moment as it takes the pod out of the Service. The nodes learn of the second a little later, so for a short while they still open connections to a pod that is already stopping. Keycloak (26.6 and later) therefore stops in two steps:

1. for `delaySeconds` it reports itself as not ready, **goes on answering**, and asks its clients to close their connections;
2. then it stops listening and waits at most `timeoutSeconds` for the requests that are still open.

Keycloak's own delay is 1 second, and that is too short. A node updates its rules at most once a second (kube-proxy's `minSyncPeriod`), and in a rolling change the next pod is told to stop right after the previous one became ready, which is itself such an update. **Measured** (kind, two instances, 100 new connections a second from four nodes, `hack/e2e/availability.sh`, row `r`): the second pod still received new connections up to 1.06 seconds after it was told to stop. With Keycloak's own delay 18 of 24 rolling changes left one or more requests without an answer (35 requests, with about 160,000 new connections in all; refused, reset or closed without an answer 1.0 to 1.1 seconds after the stop); with one request a second it was 2 of 29. The chart sets 5 seconds: with that, 59 of 60 rolling changes under the same load lost no request. In the other one 3 requests ended in a timeout, most likely because an earlier part of the test, which switches the delay off on purpose, had left entries for a pod that was gone; once the test waited for such entries to go, none of 36 changes lost a request. Without any delay all 9 changes of the control did.

- Every pod takes `delaySeconds` longer to stop, so a rolling change of two instances takes about 8 seconds longer than with Keycloak's own delay.
- The operator gives a pod 30 seconds to stop (fixed in the operator 26.8.3); then it is killed and open requests are cut off. The render is refused when the two values do not add up to less than 30. With the default timeout the delay can be up to 19 seconds.
- A load balancer that only polls the readiness, or that passes TLS through, needs a longer delay than a Service: see Keycloak's guide, "Graceful HTTP shutdown".
- A `shutdown-delay` or `shutdown-timeout` entry in `keycloak.additionalOptions` is kept and wins over the key here. It is counted in the check when it is a number of seconds (`20` or `20s`); another unit, or a value from a Secret, is not checked.
- A change of these values restarts the pods, one at a time with the operator's default update strategy. The pods that stop during that change still have the old values.
- An image of your own with a Keycloak before 26.6 does not know these options: it ignores them without a message and starts as before, so the keys have no effect there (the operator passes options as environment variables, and Keycloak reads only the ones it knows).
- The delay helps only a pod that is asked to stop. When a node or a pod disappears without warning, connections fail until the nodes notice, and a client port used in that moment can go on failing for about two minutes.
- With one instance a restart still has a gap: the new pod starts only after the old one is gone.

### Connecting to other services (`keycloak.outgoingHttp`)

Keycloak itself sets no limit for how long it tries to open an HTTP connection to another service. When an address does not answer at all, the operating system gives up after about two minutes, and until then the request in Keycloak waits. `connectTimeoutSeconds` (5 by default) is that limit.

What it covers: every HTTP connection of Keycloak's shared client:

- back-channel sign-out (each client on its own, one after the other);
- sign-in through outside providers (fetching tokens, user data and signing keys) and the sign-out there;
- signing keys, request objects and metadata that clients publish under an address;
- certificate checks (OCSP, revocation lists) and reCAPTCHA.

What it does not cover:

- LDAP, mail and the database: they have settings of their own;
- how long a service may take to answer once it is connected: Keycloak limits that already (5 seconds without data, its default).

Good to know:

- A service that needs longer than the limit to accept a connection now fails after that time: for an outside sign-in provider this means that the sign-in fails. Set a higher value if you have one.
- `0` means no limit: the option is not rendered and Keycloak behaves as it does on its own.
- An entry for this option in `keycloak.additionalOptions` is kept and wins over the key here, with `value` or with `secret`, in both spellings Keycloak reads: `spi-connections-http-client--default--establish-connection-timeout-millis` and the older `spi-connections-http-client-default-establish-connection-timeout-millis`.
- A change restarts Keycloak, one pod at a time with the operator's default update strategy.
- Keycloak reads the option under this name from 26.3.0 on. An image of your own with an older Keycloak ignores it without a message and has no limit; there, use the older spelling in `keycloak.additionalOptions`.

### Options from a Secret

A sensitive option (a password, a client secret) does not have to be in the values in clear text: give the entry `secret: {name, key}` instead of `value`. The operator passes it to the pod as an environment variable that reads that Secret key (`valueFrom.secretKeyRef`). Exactly one of `value` or `secret` per entry; the chart refuses both and neither, naming the entry number. An empty string as `value` stays valid.

```yaml
keycloak:
  additionalOptions:
    - name: log-level
      secret:
        name: my-keycloak-options
        key: log-level
```

In the Keycloak operator 26.8.3:

- The custom resource accepts `secret` with `name` and `key` (and `optional`, which this chart does not expose) on every item of `spec.additionalOptions`.
- The Secret is watched: the operator puts a hash of it on the pod template, so a changed Secret restarts the pods as a rolling update, in the same way as a renewed serving certificate. A Secret that does not exist (and is not optional) is recorded as missing on the StatefulSet, and the pod cannot start.
- Use a Secret for runtime options (passwords, URLs, log levels). An option that is baked into the image at build time is not changed this way (expected, not measured).
- Whoever can write the Secret can change the option and thereby restart the pods. Give write access to that Secret only to those who may change Keycloak's settings.
