# keycloak

A Keycloak server for a cluster: a `Keycloak` object for the Keycloak operator, a CloudNativePG database for it, and the secrets, the
network policy and (as options) the certificate and the disruption budget that go with them. Everything it can be set to is in
[configuration and usage](https://github.com/krateo-blueprints/krateo-keycloak-blueprint/tree/main/docs/configuration.md).

## Before you install

- **The `keycloak-operator` chart, in the namespace you install this one in.** It must be running before the Keycloak object is made;
  see its README for the namespace it watches.
- **The CloudNativePG operator**, installed once per cluster. Without it the chart cannot make its database. To use a database you run
  yourself, set `db.provider: external` and point `db.host`, `db.port` and `db.secret` at it (a Secret with the user and password).
- **A hostname.** `keycloak.hostname` is the full address people use, with `https://` (the default is a placeholder).

## The smallest install

```console
helm install keycloak oci://ghcr.io/krateo-blueprints/charts/keycloak --version X.Y.Z \
  --namespace my-namespace --set keycloak.hostname=https://keycloak.example.com
```

That gives one Keycloak instance, one database instance with a 1Gi volume, and a generated admin Secret `keycloak-bootstrap-admin`.
Set `keycloak.instances` to 2 or more before you let people depend on it: with one instance every restart is a gap in sign-in (about
12 seconds on a test cluster).

## What stays after you delete it

Measured with `helm uninstall keycloak` on a test cluster (one Keycloak instance, one database instance), looked at three minutes later:

- **Removed:** the `Keycloak` object and its StatefulSet and pod, both Services, the network policy, and the Secrets
  `keycloak-bootstrap-admin` and `keycloak-bootstrap-service`.
- **Stays: the database.** The CloudNativePG `Cluster` `keycloak-db` carries `helm.sh/resource-policy: keep`, so that removing the
  chart never removes the people and realms in it. With it stay its pod, its volume claim and volume, its Secrets (`keycloak-db-app`,
  `-ca`, `-replication`, `-server`), its Services and its small disruption budget.
- Not made by this chart and not touched: the operators and their namespaces.

Install again with the **same release name and namespace** and the old database comes back: a user made before the delete signed in
afterwards. **The admin Secret is made again with a new password, and it does not fit the old database.** The password the Secret held
before keeps working; the new one is refused (measured: HTTP 200 for the old one, 400 for the new). So keep the old admin password
if you plan to install again, or sign in with it and change it.

To remove the database too, which deletes the volume and everything in Keycloak, delete the Cluster yourself:

```console
kubectl delete cluster.postgresql.cnpg.io keycloak-db --namespace my-namespace
```

Not measured: the same delete with backups to an object store switched on (the backup objects in the store stay; nothing here
removes them), and an install with another release name or namespace over a kept database.
