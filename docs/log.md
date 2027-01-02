---
type: Log
title: keycloak-blueprint — log
description: Curated chronological history of krateo-keycloak-blueprint — notable changes and decisions, not a generated changelog.
resource: oci://ghcr.io/krateo-blueprints/charts/keycloak
tags: [log, history, keycloak]
timestamp: 2026-08-11T00:00:00Z
---

# Log

Curated history; release notes live in GitHub Releases.

## 2027-01-02 — 0.24.0: the operator without the built-in role view

**keycloak-operator**: the RoleBinding `keycloak-operator-view` is gone. It gave the operator the cluster's built-in role `view` in its namespace, and the operator does not use it: with an API server's audit log on, every one of its requests (install, realm import, changes of the Keycloak object, of a Secret and a ConfigMap, a restart, deleted objects, removal) was allowed by its other bindings, and without it nothing was refused. New gate `hack/check-operator-rights.py`: every binding of the chart names a role the chart brings. **keycloak**: unchanged. Upgrade and way back: nothing to do; an upgrade deletes the binding, going back makes it again, and no pod restarts for it.

## 2027-01-01 — 0.23.0: a database with two instances that survives the loss of a machine

**keycloak**: new `db.cloudnativepg.affinity.podAntiAffinityType` and `.topologyKey` (default empty: nothing rendered), passed to the `Cluster`'s `spec.affinity`. Without them CloudNativePG only prefers different machines, so two instances can share one; `required` never allows that. Setting or changing it replaces every database pod once, the primary included.

**keycloak**: new `db.cloudnativepg.primaryUpdateMethod` (default empty: nothing rendered), passed to the `Cluster`'s `spec.primaryUpdateMethod`. With `switchover` a standby becomes the primary before the old one is replaced; the operator's default, `restart`, stops the primary in place and waits for open connections first. With one instance both are a restart. A change restarts nothing.

**keycloak**: new `db.cloudnativepg.synchronous.dataDurability` (default empty: nothing rendered, replication stays asynchronous), rendered as the `Cluster`'s `spec.postgresql.synchronous` with method `any` and number 1: a write is confirmed only once one standby has it too. `preferred` needs two instances and lets the primary go on alone while no standby is ready. `required` is refused with fewer than three: with two, the loss of one would stop every write. Both are refused with one instance. A change restarts nothing. All three keys count for every `Cluster` the chart renders. Checked by `hack/check-db-instances.py` (lint, with a negative control) and measured by `hack/e2e/db-instances.sh`; see docs/configuration.md, "More than one database instance".

Measured on a test cluster, longest time without a confirmed write, CloudNativePG 1.30.0 / 1.31.0: from one instance to two in one upgrade 196 / 196 s with `restart`, 8 / 4 s with `switchover`; the primary's machine drained 7 / 5 s; the primary's machine dead 70 to 75 / 70 to 77 s; the standby's machine dead 0 / 0 s asynchronous, 48 / 47 s with `preferred`; the primary's machine dead with the operator's only pod on it 387 / 380 s. With two operator pods on different machines (CloudNativePG 1.30.1 / 1.31.0) that last case takes 72 / 73 s. With a slow line to the standby the loss of the primary's machine cost 18 / 16 confirmed writes asynchronously and none with `preferred`. Back to the chart version before: 193 / 193 s directly, 7 / 5 s if `affinity` is emptied with `switchover` first. Recommended for two instances: `affinity.podAntiAffinityType: required`, `primaryUpdateMethod: switchover`, `synchronous.dataDurability: preferred`.

## 2027-01-01 — 0.22.0: a limit for connecting to other services, a ServiceAccount for the database that the operator leaves alone

**keycloak**: new `keycloak.outgoingHttp.connectTimeoutSeconds` (default `5`, 0 to 60, `0` = no limit): how long Keycloak tries to connect to another service over HTTP. Keycloak itself has no limit; the operating system gives up after about two minutes. It counts for all of Keycloak's own HTTP connections, sign-in through outside providers included, not for LDAP, mail or the database. An entry for the same option in `keycloak.additionalOptions` is kept and wins, in both spellings Keycloak reads. **The default changes the pods, so Keycloak restarts once on upgrade**, one pod at a time with the operator's default update strategy and an unchanged image. An image of your own with a Keycloak before 26.3 ignores the option. An upgrade with `--reuse-values` does not get the new default.

**keycloak**: new `db.cloudnativepg.serviceAccount` (default `operator`): who looks after the ServiceAccount of the database pods, which is always named like the `Cluster`. `operator` renders nothing: CloudNativePG generates and manages the account, as before. `existing` names it in the `Cluster` (`spec.serviceAccountName`), so the operator leaves it as it is; for a database that exists already. `create` does the same and makes the account, which is kept when the release is removed; for a new database. The restored database has its own key, `db.cloudnativepg.recovery.serviceAccount`, which is not inherited. `create` also takes over an account the operator made and opens it, which repairs a database that does not start after the way back from CloudNativePG 1.31 to 1.30; plain Helm needs `--take-ownership` for that. Off by default: the database objects render as in 0.21.0.

**keycloak**: the render now refuses a promoted restored Cluster without an image: `db.cloudnativepg.recovery.clusterName` is the same as `db.cloudnativepg.clusterName`, `recovery.enabled` is false and `db.cloudnativepg.imageName` is empty. Without the image the field left the Cluster at the promotion and CloudNativePG put in its own default, with 1.31 PostgreSQL 19, without a way back. Set `imageName` to the image the Cluster runs (`recovery.imageName` right after the restore). An installation promoted earlier without it is stopped once with this message.

## 2026-12-31 — 0.21.0: `keycloak.image` 26.8.3-0.4.0, a link to the privacy notice as an option

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.4.0`, pinned by digest: the same Keycloak 26.8.3, only pages change. The sign-in pages can show a link to the installation's privacy notice (the realm attribute `krateoPrivacyNotice`; without it there is no link), the link "Try another way" is shown only when there is another way to choose, the Italian pages are complete, and the page that sets up an authenticator app asks for the code last. Keycloak restarts once on upgrade. To go back, install the previous chart version (one more restart).

**keycloak**: new `keycloak.shutdown.delaySeconds` (default `5`) and `keycloak.shutdown.timeoutSeconds` (unset: Keycloak's own 10 seconds). A pod that stops goes on answering for the delay, until no node sends it new connections; Keycloak's own delay of 1 second was too short (under load 18 of 24 rolling changes left a request without an answer). The two must add up to less than the 30 seconds a pod has to stop, otherwise the render is refused; a `shutdown-delay` or `shutdown-timeout` entry in `keycloak.additionalOptions` is kept and wins, and a `shutdown-timeout` entry of 25 seconds or more now needs a shorter `delaySeconds`. **The default changes the pods, so Keycloak restarts once on upgrade, also with `keycloak.image` set in your values.** Whether that first change is rolling: with the operator's default update strategy the new image of this release stops all pods, also with two instances (as every new image does); with your own unchanged image, or with `Explicit` and an unchanged revision, the pods are replaced one at a time; with `Auto` the operator decides, as for every change. In that first change the old pods still stop with the old delay. An image of your own with a Keycloak before 26.6 ignores the option and starts as before. An upgrade with `--reuse-values` does not get the new default.

## 2026-12-29 — 0.20.1: text fields are checked and quoted

**keycloak**: text fields are checked and quoted: names and Secret keys have a pattern and a maximum length in `values.schema.json`, and the templates quote them; a value that cannot be written as YAML unchanged stops the render, naming its key. The rendered objects are unchanged. `keycloak.http.certificate.extraDnsNames` now takes a wildcard name (`*.example.com`). The gates that compare a render with a release or with `origin/main` compare the objects, not the text (`hack/rendered.py`).

## 2026-12-26 — 0.20.0: a schedule of full backups for the restored database

**keycloak**: with `db.cloudnativepg.recovery.enabled` and `db.cloudnativepg.recovery.archive.enabled` the chart now also renders a `ScheduledBackup` named `<recovery clusterName>-objectstore` for the restored Cluster (method `plugin`, the settings of `backup.objectStore.scheduledBackup`). No new key. Without `recovery.archive.enabled` (the default) the render is byte for byte the same as 0.19.0, and with it the only difference is that one document. After the promotion of the restored Cluster (`clusterName` set to its name) the main template renders the same object: it is taken over, not doubled. The README now says, as numbered steps, what the promotion needs: set `backup.objectStore.serverName` to the folder the restored database already uses (or leave both empty), and that the old main loses its schedule. Checked by `hack/check-object-store-backups.py` (lint) and the `e2e-backups` workflow (schedule, first full backup, point-in-time restore from the restored database's own backup, promotion without a second schedule, and the case of a serverName left unchanged).

## 2026-12-26 — 0.19.0: a serving certificate with one instance must be accepted (BREAKING for that case)

**keycloak**: new `keycloak.http.certificate.allowSingleInstance` (default `false`). With `keycloak.http.certificate.enabled: true` and `keycloak.instances` below 2 the render now stops, naming both ways out: `keycloak.instances: 2`, or `allowSingleInstance: true`. **BREAKING for an installation that has the certificate on with one instance:** its next upgrade is refused until one of the two is set. Why: every renewal of the certificate restarts Keycloak (the operator hashes the Secret into the pod template). Measured once each, on a renewal: with one instance the sign-in page was unavailable for 11 s and a sign-in in progress had to start over ("Your login attempt timed out"); with two the restart was rolling, the sign-in page was never unavailable and the sign-in in progress completed; open sessions continued in both. With the certificate off, or with two instances, the render is unchanged. Checked by `hack/check-single-instance.py` (lint).

**keycloak**: new `keycloak.scheduling` (default `{}`: nothing rendered, the render is unchanged) passes `priorityClassName`, `affinity`, `tolerations` and `topologySpreadConstraints` to the Keycloak CR. The operator's own default is a soft spread over zones and nodes; your own topology spread constraints replace both of its defaults. Checked by `hack/check-availability.py` (lint).

**keycloak**: new `keycloak.update.strategy` (`RecreateOnImageChange`, `Auto`, `Explicit`; default empty: nothing rendered, the operator's default applies) and `keycloak.update.revision` (required with `Explicit`, refused with any other strategy). The docs say plainly that with the operator's default every change of the image tag stops all pods, also with two instances.

**keycloak**: new `keycloak.podDisruptionBudget.enabled` (default `false`: nothing rendered) renders a `PodDisruptionBudget` for the Keycloak pods (`maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow`, which needs Kubernetes 1.27 or later); the operator creates none. A node drain then takes one pod at a time and waits for it to come back; a single instance does not block a drain.

**keycloak**: `keycloak.additionalOptions` entries now take `secret: {name, key}` instead of `value`, so a sensitive option is never in the values in clear text. Exactly one of the two per entry; both or neither fails the render with the entry number; an empty string as `value` stays valid; without `secret` the render is byte for byte the same. A changed Secret restarts the pods as a rolling update (read in the operator 26.8.3).

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.3.1`, pinned by digest. The default image carries the sign-in pages 0.3.1 (the authenticator app set-up fits a small window).

**keycloak**: new `keycloak.resources` and `db.cloudnativepg.resources` (default `{}`: nothing rendered, the render is unchanged) set resource requests and limits for Keycloak and its database. Without a CPU request a pod is served last on a node whose CPUs are all in use; the README has measured sign-in times and a recommendation. A change replaces the pods: set both keys together with an upgrade that restarts them anyway.

**keycloak-operator**: a second installation in the same cluster is refused, with a message that says where to find the first one (`templates/once.yaml`). The cluster roles have fixed names, so two installations would share them. The installation that owns them installs, upgrades and rolls back as before; the check reads one ClusterRole and renders nothing.

## 2026-12-24 — 0.18.1: a README in the `keycloak-operator` package

**keycloak-operator**: the package carries a README: install it in the namespace it watches (the chart grants the operator's rights only there), the values, and what stays after the chart is deleted (the four CRDs and every Keycloak object). **keycloak**: unchanged. Documentation only; no template or value changes.

## 2026-12-24 — 0.18.0: `keycloak.truststores`, a private certificate authority for Keycloak's outgoing connections

**keycloak**: new `keycloak.truststores` (default `[]`: nothing rendered, the render is unchanged) renders the Keycloak CR's `spec.truststores`. Each entry names a ConfigMap or a Secret holding the public certificate of a private authority; Keycloak then trusts it for the connections it opens itself (a mail server, LDAP, an outside sign-in provider), in addition to the public authorities it trusts anyway. The chart refuses both sources, neither, a name used twice and one source named twice. A changed source restarts Keycloak; a missing one without `optional: true` stops Keycloak from starting, also on a running installation (measured: the pod is replaced and stays in ContainerCreating until the source exists). The refusal also covers a Secret name over 45 characters, a ConfigMap name over 42, or either with a dot. Checked by `hack/check-truststores.py` (lint).

## 2026-12-24 — 0.17.0: `keycloak.image` 26.8.3-0.3.0, Italian next to English

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.3.0`, pinned by digest: the same Keycloak 26.8.3, only pages and mails change. They have Italian texts next to the English ones; a language shows only when the realm lists it (`internationalizationEnabled`, `supportedLocales`), so without these settings everything stays English. A first sign-in through an outside identity provider that cannot be completed ends with one plain sentence. Keycloak restarts once on upgrade; the database is not migrated.

## 2026-12-23 — 0.16.0: `keycloak.image` 26.8.3-0.2.2, a way out of the one-time code page

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.2`, pinned by digest: the same Keycloak 26.8.3, only pages change. The one-time code page ends with a way back (or "Cancel and close this window" in the step-up popup), and a sign-in page left open says "This page has expired" instead of "Cookie not found". Keycloak restarts once on upgrade; the database is not migrated.

## 2026-12-22 — 0.15.0: `keycloak.image` 26.8.3-0.2.1, a better set-up mail

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.1`, pinned by digest: the same Keycloak 26.8.3, only the text of the set-up mail changes. The set-up mail fits people an administrator invited and names the authenticator app. Keycloak restarts once on upgrade; the database is not migrated.

## 2026-12-22 — 0.15.0: `db.cloudnativepg.walStorage` and a guide to the database volume

**keycloak**: new `db.cloudnativepg.walStorage.{size,storageClass}` (default empty: nothing rendered) renders CNPG's `spec.walStorage` on the Cluster and the restored Cluster, so a full WAL cannot fill the data volume. `storageClass` without `size` is refused. CloudNativePG cannot remove the volume again once it is added. The README gains "How big the database volume should be": what the kept WAL takes (CNPG's `wal_keep_size` default is 512MB), how to see the volume fill, how to enlarge it, and what to start with, with measured numbers. Checked by `hack/check-wal-storage.py` (lint) and the kind arm `hack/e2e/wal-storage.sh`.

## 2026-12-22 — Krateo's second-factor pages, security notices and account page

**keycloak**: `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.0`, pinned by digest: the same Keycloak
26.8.3 with theme 0.2.0. New in Krateo's look: setting up and using an authenticator app or a security key, "This page has expired", the pages
for people from another sign-in system, and the account page (a realm uses it with `accountTheme: krateo`). The security notices by email stay off
until a realm switches the `email` events listener on. An upgrade restarts Keycloak once; the database is not migrated.

## 2026-12-22 — 0.13.0: `keycloak.networkPolicy`, who may connect to Keycloak

**keycloak**: new `keycloak.networkPolicy.{http,https,management}` (default `{}`: nothing rendered, byte-identical render) passes NetworkPolicy peers to `spec.networkPolicy` of the Keycloak CR, narrowing the operator's own policy (a second policy would add nothing). An empty list means every source. An empty peer and an `ipBlock` with a selector are refused. The `proxyHeaders` comment now names the real modes. Checked by `hack/check-network-policy.py` and the kind arm `hack/e2e/network-policy.sh`.

## 0.12.0 — BREAKING: no ambient credentials; `google.gkeEnvironment` removed

**keycloak**: the chart no longer relies on ambient credentials (a cloud metadata server or node identity).
`db.cloudnativepg.backup.objectStore.google.gkeEnvironment` and `db.cloudnativepg.recovery.source.store.google.gkeEnvironment` are removed
from the values (the schema keeps the key only to accept `false`). **Breaking for anyone who set the key to `true`**: it is refused by the template, with a message naming the key and the replacements (the schema keeps the key as a plain boolean, so the message is the same with or without schema validation). `false`, the default of releases up to 0.11.0, is accepted and renders exactly like the key absent, so upgrades carrying old values are unaffected.
Use `google.applicationCredentials` (a key Secret) or `s3` credentials, both Secret references. Renders that never set the key are unchanged.

## 2026-12-19 — backups: alert when WAL archiving fails or stops

**keycloak**: `db.cloudnativepg.backup.objectStore.alerts` (`enabled` default false, `interval` 15m, `failureThreshold` 6, `absenceWindow` 15m,
`runbook`) renders two `Alert` objects (`observability.krateo.io/v1alpha1`): `<clusterName>-wal-archiving-failing` counts the plugin
sidecar's `Failed archiving WAL: PostgreSQL will retry` lines, `<clusterName>-wal-archiving-stopped` fires when no `Archived WAL file`
line is seen in `absenceWindow` (alert-provider has `thresholdType: below` for a log count; a metric alert has no absence, so logs it is).
Gap closed: archiving could stop while the base backups still succeeded, silently stretching the real RPO to the last base backup, up to 24 h.
Off by default, the render is byte-identical to 0.10.0; the CRD is not installed by the chart (`alert-provider-crds`). The predicates were run
by clickhouse-local over the real logs of a healthy, a credential-broken and a restored archiving window in e2e-backups; HyperDX itself is not in CI.
Default `absenceWindow` 15m set from a measurement (workflow `e2e-idle-archiving`, run 50536626163, 2026-12-19, CloudNativePG 1.30.1): an idle Keycloak server (no logins, about 36 commits a minute of its own) left for 45 min archived every 5.0 min (9 archives, max and p95 gap 5.0 min, WAL advancing a few hundred bytes a minute plus a timed checkpoint every 5 min); 15m is three times that. A database without a running Keycloak was not measured.
## 2026-12-19 — backups: a recovery-only object store (restore from a copy); moving the destination

**keycloak**: `db.cloudnativepg.recovery.source.store` renders a second, recovery-only `ObjectStore`
`<clusterName>-recovery-source` (own destination, credentials, optional ExternalSecret, checksum passthrough) and makes
`recovery.source.objectStore` default to it, for a restore from a copy of the archive in another bucket (e.g. a write-once,
retention-locked one filled by an external job that copies only completed backups and WAL; barman cannot archive there itself).
It has no retention, schedule or compression keys and is never in a Cluster's `spec.plugins`: plugin-barman-cloud v0.16.0 runs
retention only for the archiving store, and a restore needs only read access to the recovery source (`backup-list`,
`wal-restore`, `restore`; the one writing command, `check-wal-archive`, runs only against the archiving store). Credential
validation moved into one shared helper (`keycloak.objectStoreCredentials`), so the archiving and the recovery-only store
refuse the same things with the same messages; every render with the new keys off is byte-identical to 0.9.0. e2e-backups
gained two arms (`hack/e2e/backups-copy.sh`): the destination moved on a live cluster (measured, README), and a PITR restore
from a copy through a read-only S3 identity, with controls (a copy missing the WAL or `backup.info` fails loudly).

## 2026-12-19 — Keycloak 26.8.3: operator, server image, CRDs and an upgrade e2e (security)

Keycloak 26.6.3 carries GHSA-4gv3-mc9p-5wqc (critical). `helm/keycloak-operator` re-vendors keycloak-k8s-resources 26.8.3 (appVersion,
operator image and `keycloakImage` 26.8.3). Upstream 26.8.3 adds two CRDs, `KeycloakOIDCClient` and `KeycloakSAMLClient`, and the
controllers for them (each with a ClusterRole bound by a namespaced RoleBinding, and its own `QUARKUS_OPERATOR_SDK_CONTROLLERS_*_NAMESPACES`
env, driven here from `watchNamespaces`); the chart now renders four CRDs. The Keycloak CRD gains `schedulingGroup.podGroupName` and
`userAnnotations`; the KeycloakRealmImport CRD gains verifiable-credential and organization-link fields. `keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.1.3` (theme 0.1.3), pinned by digest. New values keys: none.
New CI job `e2e-upgrade` (`hack/e2e/upgrade.sh`): the released 0.9.0 stack with object-store backups, seeded state and a live session, both
charts upgraded from the working tree, everything read back, then the pre-upgrade point restored side by side (the rollback path).
The shared stack setup of the kind e2e scripts moved to `hack/e2e/lib.sh` (sourced by `backups.sh` and `upgrade.sh`).

## 2026-12-19 — backups: on-demand base backups; enabling on an existing cluster

**keycloak**: `db.cloudnativepg.backup.objectStore.onDemandBackups` (list of names, default empty) renders one kept
`Backup` (method plugin) per name. Found on a live cluster: enabling the object store on an EXISTING Cluster fires the
`ScheduledBackup`'s immediate `Backup` before the operator recreates the instance pod with the plugin sidecar, so it fails
with "requested plugin is not available" and no base backup exists until the next schedule. CloudNativePG has no
ScheduledBackup field to wait for the plugin; the procedure (enable, wait for ContinuousArchiving, add an entry) is in the
README and exercised by an e2e-backups arm.

## 2026-12-12 — 0.5.3: metrics-enabled always rendered for the Krateo image

The chart appended `metrics-enabled: "true"` to `spec.additionalOptions` only on an unoptimized start. With the default
image at the root path (`startOptimized: true`) it was omitted, and the operator, which decides about the ServiceMonitor
from the CR's options and not from the image, set `HasErrors` ("A ServiceMonitor will not be created because
`metrics-enabled` is not true") and created none even with the Prometheus Operator present. The chart now always renders
`metrics-enabled=true` for the Krateo image; a user's own `metrics-enabled` entry is kept unchanged and not duplicated.
Safe on an optimized start: Keycloak 26.6.3 (`Picocli.validateBuildtime`) refuses only build-time options whose value
differs from the persisted one, and this equals the baked value. Gated by `hack/check-image.py` (including a negative
control that the pre-fix template fails) and by `hack/e2e/image.sh` (no `HasErrors` mentioning metrics-enabled, no
build-options-differ line in the server log, each with a positive control). Released as one 0.5.3 tag: `keycloak` and
`keycloak-operator` share the version line.

## 2026-12-12 — default image: Krateo Keycloak 26.6.3-0.1.2

`keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.2`, pinned by digest
(`sha256:7be78c9e0a204f112e0411b0fa3b72dacc027dff2c0e13c938d7b7684f9e4f6d`). Theme 0.1.2: the installation-name chip
ignores a display name that only re-capitalises the realm's name. Build options unchanged.

## 2026-12-12 — default image: Krateo Keycloak 26.6.3-0.1.1

`keycloak.image` moves to `ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.1`, pinned by digest
(`sha256:31ae1c246fc1f2c63d0debb2486dc99bf05d0c2031d5c0babccf2b92346a74f1`). Theme 0.1.1 adds stable automation
hooks (the message banner carries `data-krateo="alert"` and `data-krateo-alert-type`, documented in the theme's
`docs/automation.md`); the image's build options are unchanged, so `startOptimized` and every other value behave
as in 0.5.0.

## 2026-12-12 — default image is the Krateo Keycloak image; spec.startOptimized rendered

`keycloak.image` now defaults to `ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.0` pinned by digest: the official
Keycloak plus the `krateo` login/email theme, pre-built (`db=postgres`, `health-enabled`, `metrics-enabled`) for the root
path. The operator starts a custom image with `--optimized` and ignores build-time options in the custom resource, so the
chart renders `spec.startOptimized` explicitly: `true` for this image at the root path, `false` when
`keycloak.http.relativePath` is set (`http-relative-path` is a build-time option; the server re-augments at every start,
slower; the chart repeats the image's baked `metrics-enabled=true` in `additionalOptions`, which a re-augmentation would otherwise drop), unset for another override. New values `keycloak.startOptimized` (explicit; `true` with a `relativePath` is refused)
and `keycloak.startupProbe` (`spec.startupProbe`). Gated by `hack/check-image.py` (lint) and the kind end-to-end
`hack/e2e/image.sh` (`e2e.yaml`). Behaviour change: installs that left `keycloak.image` empty now get the Krateo image;
set `keycloak.image: ""` to keep the operator's own.

## 2026-12-01 — retracted-versions.yaml: keycloak 0.1.4 to 0.2.4 must not be pinned

**retracted-versions.yaml** at the repo root lists published chart versions that must not be pinned. A tag cannot be
withdrawn, so this is how a release is marked bad where a pinning session will see it: installer's CI refuses a pin on a
listed version once this repo is declared in installer's `.github/retraction-sources.yaml`. An empty list means no known
actively-harmful version; an absent file means no information.

Entries, all chart `keycloak`, all with `use: 0.4.1`:
- **0.1.4 and 0.2.0**: the default bootstrap admin password `change-me` (fixed in 0.2.1, #11) plus the root `required`.
- **0.2.1 to 0.2.4**: the root `required: [keycloak, db]` that froze demo (fixed in 0.2.5, #15).

## 2026-12-01 — keycloak-operator: managed-by is Helm, not quarkus

**keycloak-operator**: `templates/operator.yaml` carried upstream's hardcoded
`app.kubernetes.io/managed-by: quarkus` on the ServiceAccount, the Service, the Deployment and the
Deployment's pod template. Helm installs these objects, so the label was false, and Helm 4's uninstall deletes
only resources labelled `managed-by=Helm`: under Helm 4, removing the operator would have left those three
objects behind. The label is now `{{ .Release.Service }}` (renders `Helm`), the third documented modification in
`helm/keycloak-operator/VENDOR.md`. Charts here do not override `managed-by`. Rendered output differs only in
those four lines; the selectors still hold only `app.kubernetes.io/name`. No version change; it ships with the
next release.

## 2026-12-20 — keycloak: recovery needs an explicit PostgreSQL image

**keycloak**: `db.cloudnativepg.recovery.imageName` is required when `recovery.enabled`; the render refuses without it and
says how to read the source's image (`kubectl get cluster <main> -o jsonpath='{.status.image}'`). A physical restore cannot
cross a PostgreSQL major, and CloudNativePG 1.31 defaults the image of NEW clusters to PostgreSQL 19 while a cluster created
earlier keeps the 18 image it was created with (measured in CI, `e2e-cnpg-upgrade`): a recovery Cluster without an image would
start on 19 against an 18 backup. The recovery Cluster no longer inherits `db.cloudnativepg.imageName`. The main Cluster's
`imageName` gets no default (a new default could trigger a major upgrade on existing installs); the README recommends pinning
it to the live `status.image`.

## 2026-12-20 — keycloak: object-store credential Secret from an ExternalSecret

**keycloak**: `db.cloudnativepg.backup.objectStore.externalSecret` (off by default) renders one External Secrets Operator
`ExternalSecret` (`external-secrets.io/v1`, `<clusterName>-objectstore-credentials`, creationPolicy Owner, kept) and points the
ObjectStore at the Secret it produces. Mutually exclusive with the `s3.*` / `google.*` Secret references; the render
refuses both together, no remote key, an incomplete s3 pair, s3 and google together, `gkeEnvironment`, a missing
`secretStoreRef.name`, no `objectStore.enabled`, and a cluster without the ExternalSecret kind. Every render with it off is
byte-identical to 0.6.0 (`hack/check-object-store-backups.py`, BASE_TAG 0.6.0). `e2e-backups` runs an arm whose credentials come
only through the ExternalSecret (ESO 3.0.0, kubernetes provider).

## 2026-12-19 — keycloak: opt-in object-store backups with point-in-time restore (barman-cloud plugin)

**keycloak**: `db.cloudnativepg.backup.objectStore` renders an `ObjectStore`, the Cluster's `spec.plugins`
entry and a `ScheduledBackup` (method plugin) through the CNPG barman-cloud plugin (v0.16.0, CloudNativePG >= 1.30,
cert-manager). Credentials are Secret references only, exactly one kind (`s3` or `google`); no credentials, two
kinds, a missing name/key or a cluster without the plugin refuses to render. Off by default and the default render
is unchanged apart from the keep annotation below (`hack/check-object-store-backups.py`: feature off equals the keys being absent, and the only difference from the last release is that annotation). The README documents the
restore recipe; the `e2e-backups` workflow proves it on kind (a recovery to a target time holds the earlier row and
not the later one, a recovery without a target holds both).

Also: every Cluster the chart renders and the ObjectStore now carry `helm.sh/resource-policy: keep` (an uninstall, a
`db.provider` or `clusterName` change used to delete the Cluster and CNPG its PVCs), and `db.cloudnativepg.recovery` /
`serve` restore side by side (a second Cluster, then a values switch).

## 2026-11-15 — keycloak: opt-in CNPG volume-snapshot backups; reuse-values gate covers every release

**keycloak**: `db.cloudnativepg.backup.volumeSnapshot.className` renders the Cluster's
`spec.backup.volumeSnapshot.className`, so a CNPG `Backup` with `method: volumeSnapshot` can snapshot the
Keycloak database and a new Cluster can restore from it. Empty (the default) renders nothing, so existing
installs are unchanged. The path was measured on a disposable GKE cluster (CNPG 1.30.1, a
`pd.csi.storage.gke.io` VolumeSnapshotClass) with the same field set by hand on a Cluster this chart
rendered: the Backup completed, the restored Cluster held the same users (IDs read from both databases),
and a later `helm upgrade` of this chart kept the hand-set field. With the value, the chart owns the field
instead of leaving an out-of-band patch on a Helm-owned object. The key is read with `dig`, so an upgrade
with `--reuse-values` from a release without it renders unchanged.

**CI**: `hack/check-reuse-values.py` listed keycloak-operator's releases by hand up to 0.2.7 and never
checked the `keycloak` chart. It now reads every plain-SemVer release tag from git for both charts (from
0.2.4), so a release is covered when it is tagged, and fails loudly on a checkout without tags. Both charts
render the same objects under every release's values (0.2.4 to 0.4.0).

## 2026-11-13 — 0.4.0: Keycloak under a path prefix (`keycloak.http.relativePath`)

For a gateway that exposes the platform on one host at per-component paths (the installer's path-mode
exposure on a shared GKE test cluster, where no Keycloak subdomain is available), the keycloak chart can serve Keycloak
under a prefix: `keycloak.http.relativePath` renders Keycloak's `http-relative-path` (the operator CRD
has no native field). The render refuses unless `keycloak.hostname` ends with the same path, because
Keycloak builds the issuer from `hostname`; a mismatch would mint tokens whose issuer the gateway does
not serve, failing as an authentication error. `http-relative-path` through `additionalOptions` is
refused in favour of the key. Measured on a disposable GKE cluster (keycloak-operator 0.3.0, CNPG
0.29.1, Keycloak 26.6.3, relativePath `/keycloak`): discovery under `/keycloak` 200, root 404, issuer
`https://portal.example.test/keycloak/realms/master`, operator probes moved to `/keycloak/health/ready`
on 9000. CI gate `hack/check-relative-path.py`. New key, default empty, so existing installs render
unchanged.

## 2026-11-12 — 0.3.0: keycloak-operator's CRDs ship from templates/

**keycloak-operator**: the two Keycloak CRDs move from `crds/` to `files/crds/` and are rendered by
`templates/crds.yaml` with `helm.sh/resource-policy: keep`, so `helm upgrade` delivers CRD changes and
an uninstall never deletes them. The vendored files stay byte-identical to upstream. The 0.2.6
ownership-bridge Job is removed: Helm owns the CRDs once they are templates, and the Job could never
help a direct upgrade (Helm checks ownership before hooks). Upgrade path from 0.2.5 or earlier: 0.2.7,
then 0.3.0 (0.2.7 also works with `--reuse-values`; 0.2.6 did not). CI gate `hack/check-operator-crds.py`: no `crds/` directory, rendered CRDs equal the
vendored files plus `keep`, files match VENDOR.md's upstream sha256.

## 2026-11-12 — 0.2.7: the CRD bridge survives `helm upgrade --reuse-values`

**keycloak-operator**: `helm upgrade --reuse-values` from 0.2.5 (or 0.2.4) to 0.2.6 failed with
`nil pointer evaluating interface {}.enabled`: reuse-values upgrades with the previous release's
values, which have no `crdOwnershipBridge`, and does not apply the new chart's defaults. Measured on GKE
while validating 0.3.0. The bridge template now reads the key with defaults (enabled, the same pinned
kubectl image). CI gate `hack/check-reuse-values.py` renders each chart with its values.yaml replaced
by a previous release's, the reuse-values shape, and requires the same objects as a default render.

## 2026-11-11 — 0.2.6: Keycloak's own serving certificate; CRD ownership bridge

**keycloak**: `keycloak.http.certificate` has cert-manager issue Keycloak's serving certificate into
`keycloak.http.tlsSecretName`. Measured on GKE with krateo-private-ca 0.1.0: the request was approved
by the CA's issuance policy, Keycloak served TLS on 8443 with it, and a client in another namespace
that trusts only the published CA bundle got HTTP 200 with verification OK (issuer
`https://keycloak-service.<ns>.svc.cluster.local:8443/realms/master`); the system trust store was
refused.

**keycloak-operator**: a post-install/post-upgrade Job stamps the release's Helm ownership on the two
CRDs installed from `crds/`, so the release that renders them from `templates/` (0.3.0) can adopt
them. Measured: 0.2.4 → templates/ directly fails with `invalid ownership metadata`; 0.2.4 → 0.2.6
stamps both CRDs; 0.2.6 → templates/ adopts them (both in the release manifest, `keep`). A cluster
must run 0.2.6 before 0.3.0.

Also from 0.2.5 (2026-11-11): no `values.schema.json` key that `values.yaml` defaults is `required`,
gated in lint.

## 2026-11-08 — `keycloak.hostname` is a full https URL (breaking)

`keycloak.hostname` now takes a full base URL (`https://keycloak.example.com`) and the
schema refuses a bare host. The reason is that **the default must not depend on a proxy
header the chart does not control**; it is not that a bare host always fails. With a bare
host the scheme comes from `X-Forwarded-Proto`, so it is right only where the proxy sends
that header. Found on a gated test cluster: behind a TLS-terminating Gateway that sends no
`X-Forwarded-Proto`, Keycloak 26.6.3 advertised `http://keycloak.example.com/realms/krateo`
even with `proxyHeaders: xforwarded`. The failure was **silent**: 200s, a valid
certificate, a working console. Only a consumer that validates the scheme
(selfservice's parent-SSO helper) noticed, so a deployment without one would carry an
http issuer indefinitely. That is why the schema enforces it rather than a docs note.

Verified on the same cluster with the URL form: all 13 URL-valued fields of
`/realms/krateo/.well-known/openid-configuration` are `https://keycloak.example.com/…`,
with no other host and no port. The operator already accepts a URL here and derives the
Ingress host from it (`KeycloakIngressDependentResource`, `new URL(hostname).getHost()`,
Keycloak 26.6.3).

**Migration:** prefix the existing value with `https://`, e.g.
`keycloak.example.com` → `https://keycloak.example.com`. Nothing else changes.

## 2026-08-11 — Documentation Standard adoption

The repo adopts the Krateo Documentation Standard: the invariant `docs/` bundle
(`index`, `overview`, `usage`, `configuration`, `api`, `examples`, `release`, `log`,
`llms.txt`), a runnable `examples/minimal-server`, a rewritten `README.md` with the six
standard sections, and the shared `lint-docs` check wired in via
`.github/workflows/lint.yaml`. The pre-existing `docs/ARCHITECTURE.md` and `QUICKSTART.md`
are kept as the wider Keycloak↔Krateo↔OpenStack SSO design and end-to-end walkthrough.

## 0.1.0 — first release

The blueprint ships whole: the `keycloak` chart (the `Keycloak` operator CR, the
CloudNativePG `Cluster`, the DB and bootstrap-admin Secrets) and the sibling
`CompositionDefinition` that registers it with Krateo. Design decisions worth keeping:

- **Operator for lifecycle, KOG for config.** The blueprint owns the server's lifecycle
  and stops there; realms/clients/mappers are the sibling `krateo-keycloak-operator-kog`'s
  job, so two systems never own the same realm.
- **Official Operator, not Bitnami.** Bitnami's Keycloak chart/images moved behind a paid
  subscription in Aug 2025 and now ship unmaintained `bitnamilegacy` images; the official
  Operator is the upstream-maintained, CRD-driven path.
- **Two database providers.** `cloudnativepg` (default) provisions Postgres via a CNPG
  `Cluster` and auto-wires the `-rw` Service and `-app` Secret into the `Keycloak` CR;
  `external` brings your own reachable Postgres. Neither operator is bundled — both are
  one-time cluster prerequisites.
