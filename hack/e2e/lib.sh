#!/usr/bin/env bash
# Shared building blocks of the kind end-to-end scripts that need the database stack (backups.sh, upgrade.sh). SOURCED, not run.
# The caller defines, before calling: NAME KCFG WK NS OUT CERT_MANAGER_VERSION CNPG_CHART_VERSION PLUGIN_CHART_VERSION RUSTFS_IMAGE,
# the helpers kc hm now step pass fail die waitfor, and the umbrella Helm env (HELM_*_HOME).

# kind cluster, with an explicit kubeconfig (refuses an existing cluster of the same name)
stack_kind() {
  echo "start $(now); kind $(kind version); helm $(helm version --short)"
  kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
  kind create cluster --name "$NAME" --kubeconfig "$KCFG" --wait 180s || exit 1
  [ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
}

# cert-manager (release manifest)
stack_certmanager() {
  kc apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" > "$WK/cm.log" 2>&1 || { tail "$WK/cm.log"; die "cert-manager apply"; }
  for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
    kc -n cert-manager rollout status deploy/$d --timeout=300s >/dev/null || die "cert-manager $d not Ready"
  done
  pass "cert-manager $CERT_MANAGER_VERSION Ready"
}

# CloudNativePG from its OCI chart
stack_cnpg() {
  CNPG_APP=$(helm show chart "oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg" --version "$CNPG_CHART_VERSION" 2>/dev/null | awk '/^appVersion:/{print $2}' | tr -d '"')
  hm install cnpg oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg --version "$CNPG_CHART_VERSION" -n cnpg-system --create-namespace --wait --timeout 8m > "$WK/cnpg.log" 2>&1 \
    && pass "cloudnative-pg chart $CNPG_CHART_VERSION (OCI)" || { tail -20 "$WK/cnpg.log"; die "cloudnative-pg chart"; }
  CNPG_IMG=$(kc -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')
  CNPG_RUN=$(kc -n cnpg-system get pods -l app.kubernetes.io/name=cloudnative-pg -o jsonpath='{.items[0].status.containerStatuses[0].image}')
  echo "EVIDENCE CloudNativePG operator image: $CNPG_IMG (running: $CNPG_RUN); chart appVersion $CNPG_APP"
  case "$CNPG_IMG" in *":$CNPG_APP"|*":$CNPG_APP@"*) pass "CloudNativePG operator runs $CNPG_APP";; *) fail "operator image $CNPG_IMG is not $CNPG_APP";; esac
}

# plugin-barman-cloud from its OCI chart, with its own cert-manager Certificates
stack_plugin() {
  # From upstream's OCI chart (oci://ghcr.io/cloudnative-pg/charts/plugin-barman-cloud), into the CNPG operator's namespace, with its default certificate settings (it creates its own
  # cert-manager Issuer and server/client Certificates).
  hm install plugin-barman-cloud oci://ghcr.io/cloudnative-pg/charts/plugin-barman-cloud --version "$PLUGIN_CHART_VERSION" -n cnpg-system --wait --timeout 8m > "$WK/plugin.log" 2>&1 \
    && pass "plugin-barman-cloud chart $PLUGIN_CHART_VERSION installed" || { tail -20 "$WK/plugin.log"; die "plugin chart"; }
  kc -n cnpg-system wait --for=condition=Available deploy/plugin-barman-cloud --timeout=300s >/dev/null && pass "plugin Deployment Available" || die "plugin Deployment not Available"
  kc -n cnpg-system wait --for=condition=Ready certificate/barman-cloud-server certificate/barman-cloud-client --timeout=120s >/dev/null 2>&1 && pass "plugin's own cert-manager Certificates Ready" || fail "plugin Certificates not Ready"
  kc get crd objectstores.barmancloud.cnpg.io >/dev/null 2>&1 && pass "ObjectStore CRD served (barmancloud.cnpg.io)" || die "ObjectStore CRD missing"
}

# in-cluster S3-compatible store (RustFS) in namespace $NS, with generated credentials in the Secret store-creds
stack_rustfs() {
  kc create namespace "$NS" >/dev/null
  # generated here, passed straight to the Secret, never echoed or written to a file
  AK=$(openssl rand -hex 8); SK=$(openssl rand -hex 16)
  kc -n "$NS" create secret generic store-creds --from-literal=ACCESS_KEY_ID="$AK" --from-literal=ACCESS_SECRET_KEY="$SK" >/dev/null
  unset AK SK
  cat > "$WK/rustfs.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rustfs
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: rustfs
  template:
    metadata:
      labels:
        app: rustfs
    spec:
      securityContext:
        runAsUser: 0
      containers:
        - name: rustfs
          image: $RUSTFS_IMAGE
          ports:
            - containerPort: 9000
          env:
            - name: RUSTFS_VOLUMES
              value: /data
            - name: RUSTFS_ADDRESS
              value: ":9000"
            - name: RUSTFS_ACCESS_KEY
              valueFrom:
                secretKeyRef:
                  name: store-creds
                  key: ACCESS_KEY_ID
            - name: RUSTFS_SECRET_KEY
              valueFrom:
                secretKeyRef:
                  name: store-creds
                  key: ACCESS_SECRET_KEY
          readinessProbe:
            tcpSocket:
              port: 9000
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: rustfs
  namespace: $NS
spec:
  selector:
    app: rustfs
  ports:
    - port: 9000
      targetPort: 9000
YAML
  kc apply -f "$WK/rustfs.yaml" >/dev/null
  kc -n "$NS" rollout status deploy/rustfs --timeout=300s >/dev/null && pass "RustFS Ready ($RUSTFS_IMAGE)" || die "RustFS not Ready"
}
