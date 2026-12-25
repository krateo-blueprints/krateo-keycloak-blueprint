# keycloak-operator

The official Keycloak Operator as a Helm chart: its Deployment, its rights and the four Keycloak resource definitions (CRDs). It
installs no Keycloak server. A server is made by a `Keycloak` object, for example the one the `keycloak` chart of this repository
renders. The operator's version is this chart's `appVersion`.

## Before you install

- **Install it in the namespace it watches.** `watchNamespaces` is `krateo-system` by default. For another namespace set both to the
  same name:

  ```console
  helm install keycloak-operator oci://ghcr.io/krateo-blueprints/charts/keycloak-operator --version X.Y.Z \
    --namespace my-namespace --create-namespace --set watchNamespaces=my-namespace
  ```

  The chart gives the operator its rights only in the namespace it is installed in. If `watchNamespaces` names another namespace, a
  list with other namespaces, or `JOSDK_WATCH_ALL`, you have to grant the same rights there yourself; without them the operator
  restarts again and again and never becomes ready.
- **Install it once per cluster.** Its cluster roles and the CRDs have fixed names. A second installation, with another name or in
  another namespace, is refused: the chart looks for its cluster role in the cluster. The annotations of that role say where the first
  installation is: `kubectl get clusterrole keycloak-operator-clusterrole -o jsonpath='{.metadata.annotations}'`. The check needs a cluster
  to look at, so `helm template` and tools that only render do not run it. An operator that was installed without Helm (no such
  annotations) is refused as well: remove it first.
- A small or busy node can need more time for the first start: raise `startupProbe.failureThreshold` (for example to 30, about five
  minutes).
- The operator asks for 300m CPU. An upgrade runs the old and the new pod side by side for a moment, so the node needs that much free
  twice; without it the upgrade waits.

## Values

| Key | Default | What it does |
|---|---|---|
| `watchNamespaces` | `krateo-system` | the namespace the operator looks after; see above |
| `image.repository`, `image.tag`, `image.pullPolicy` | `quay.io/keycloak/keycloak-operator`, the version in `appVersion`, `Always` | the operator's image |
| `keycloakImage` | `quay.io/keycloak/keycloak` at the version in `appVersion` | the server image for a `Keycloak` object that names none |
| `startupProbe.failureThreshold` | `3` | how many failed checks the first start may have |

## What stays after you delete it

- **The four CRDs stay, and with them every Keycloak object in the cluster**: `keycloaks`, `keycloakrealmimports`,
  `keycloakoidcclients` and `keycloaksamlclients` (all `.k8s.keycloak.org`). They carry `helm.sh/resource-policy: keep`, so that
  removing the operator never removes a Keycloak. Everything else the chart made is removed.
- A Keycloak server that is running goes on running, but without the operator nothing updates or repairs it any more.

So delete your Keycloak objects first if you want them gone, then the chart. To remove the CRDs too, which deletes every remaining
Keycloak object in the cluster:

```console
kubectl delete crd keycloaks.k8s.keycloak.org keycloakrealmimports.k8s.keycloak.org \
  keycloakoidcclients.k8s.keycloak.org keycloaksamlclients.k8s.keycloak.org
```

Installing the chart again takes the kept CRDs over when the release name and the namespace are the same as before. With another name
or namespace plain Helm refuses (`invalid ownership metadata`); Krateo takes them over.

More: [configuration and usage](https://github.com/krateo-blueprints/krateo-keycloak-blueprint/tree/main/docs).
