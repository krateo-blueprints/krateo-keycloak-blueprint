{{- define "keycloak.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.reuseOrGenerate -- a bootstrap credential: the admin user's password, or the admin
     service account's client secret. Called as (list $lookedUpSecret "<data key>" $explicit).

     Precedence:
       1. an explicit, non-empty value                              -> used as given
       2. the Secret already in the cluster carries <data key>      -> REUSED, byte for byte
       3. otherwise                                                 -> generated (32 alphanumerics)

     TAKES THE LOOKED-UP SECRET AS A PARAMETER AND NEVER CALLS `lookup` ITSELF. `helm template`
     disables lookup, so a decision sitting inline next to its own lookup could only ever render
     its generate arm, and the reuse arm, the one that runs on every upgrade of a live install,
     would be the untested one. hack/check-bootstrap-password.py hands this helper a found Secret
     and nothing at all, for every data key the chart uses, and asserts each arm (pattern:
     krateo-platformops/installer#782).

     WHY REUSE MATTERS. The operator applies spec.bootstrapAdmin only on the server's FIRST start;
     afterwards the credential lives in Keycloak's database. A regenerated Secret would not change
     the live credential, it would make the Secret lie about it, and the next reader would be
     locked out with nothing saying why.
     --------------------------------------------------------------------------------------- */}}
{{- define "keycloak.reuseOrGenerate" -}}
{{- $found := index . 0 -}}
{{- $key := index . 1 -}}
{{- $explicit := index . 2 -}}
{{- if $explicit -}}
{{- $explicit -}}
{{- else if and $found $found.data (hasKey $found.data $key) -}}
{{- index $found.data $key | b64dec -}}
{{- else -}}
{{- randAlphaNum 32 -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.dbCluster -- the name of the CloudNativePG Cluster Keycloak connects to (its -rw Service and
     -app Secret). db.cloudnativepg.serve: main (default) is db.cloudnativepg.clusterName; recovery is
     db.cloudnativepg.recovery.clusterName and is refused unless recovery.enabled. Read with dig, so an upgrade
     with --reuse-values from a release without the keys serves the main cluster.
     --------------------------------------------------------------------------------------- */}}
{{- define "keycloak.dbCluster" -}}
{{- $c := .Values.db.cloudnativepg | default dict -}}
{{- $serve := dig "serve" "main" $c -}}
{{- if eq $serve "main" -}}
{{- $c.clusterName -}}
{{- else if eq $serve "recovery" -}}
{{- if not (dig "recovery" "enabled" false $c) -}}
{{- fail "db.cloudnativepg.serve=recovery needs db.cloudnativepg.recovery.enabled=true (there is no recovery cluster to serve)" -}}
{{- end -}}
{{- required "db.cloudnativepg.recovery.clusterName is required when serve=recovery" (dig "recovery" "clusterName" "" $c) -}}
{{- else -}}
{{- fail "db.cloudnativepg.serve must be main or recovery" -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.objectStoreCredentials -- validates one ObjectStore's destination and credentials (an s3 or google Secret
     reference, or an ExternalSecret that produces the Secret) and returns the resolved values through the `out` dict.
     Shared by the archiving ObjectStore (templates/objectstore-cnpg.yaml) and the recovery-only one
     (templates/objectstore-recovery-source-cnpg.yaml), so both refuse the same things with the same messages.
     Called with a dict: root ($), os (the values map), p (the values path used in messages), esName (the name of
     the Secret an ExternalSecret produces), out (a dict, filled: dest s3 g given useS3 useGoogle es esS3 esG esUseS3
     esUseGoogle remote). It renders nothing; call it as {{ $_ := include ... }}.
     --------------------------------------------------------------------------------------- */}}
{{- define "keycloak.objectStoreCredentials" -}}
{{- $root := .root }}
{{- $os := .os }}
{{- $p := .p }}
{{- /* the key prefix of the messages, as fixed text: the archiving store or the recovery-only store (the only two callers) */ -}}
{{- $px := ternary "db.cloudnativepg.backup.objectStore" "db.cloudnativepg.recovery.source.store" (eq $p "db.cloudnativepg.backup.objectStore") }}
{{- $esName := .esName }}
{{- $out := .out }}
{{- $dest := $os.destinationPath | default "" }}
{{- if not $dest }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.destinationPath is required when enabled (s3://... or gs://...)") }}
{{- end }}
{{- /* a reference is "given" when name or key is set; a given one needs both */ -}}
{{- $s3 := $os.s3 | default dict }}
{{- $g := $os.google | default dict }}
{{- /* gkeEnvironment (GKE Workload Identity through the node metadata server) was removed: an ambient credential tied to one
     provider. false (the default of earlier releases) is inert and still accepted, so an upgrade carrying old values keeps
     working; anything else is refused rather than silently ignored. */ -}}
{{- if kindIs "map" $g }}
{{- if and (hasKey $g "gkeEnvironment") (ne (toString (get $g "gkeEnvironment")) "false") }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.google.gkeEnvironment was removed: the chart does not rely on ambient credentials (a cloud metadata server or node identity). Use s3 credentials or google.applicationCredentials (a key Secret) instead") }}
{{- end }}
{{- end }}
{{- $refs := dict "s3" $s3 "google" $g }}
{{- range $label := list "google" "s3" }}
{{- $m := get $refs $label }}
{{- if not (kindIs "map" $m) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.%s must be an object of Secret references; a literal value is not accepted") $label) }}
{{- end }}
{{- /* the known credential fields are named in the sentence; any other field that is a literal gets the general sentence below */ -}}
{{- range $credKey := (ternary (list "applicationCredentials") (list "accessKeyId" "secretAccessKey") (eq $label "google")) }}
{{- if and (hasKey $m $credKey) (not (kindIs "map" (get $m $credKey))) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.%s.%s must be a Secret reference {name, key}; a literal value is not accepted") $label $credKey) }}
{{- end }}
{{- end }}
{{- range $k, $v := $m }}
{{- if and (not (kindIs "map" $v)) (not (and (eq $label "google") (eq $k "gkeEnvironment"))) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.%s: every field must be a Secret reference {name, key}; one is a literal value, which is not accepted (its name is left out of this message)") $label) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Credential Secret from an ExternalSecret: validated here, then s3/google are REPLACED by references to the Secret the
     ExternalSecret produces, so everything below (given-checks, scheme checks, the ObjectStore) is the same path. */ -}}
{{- $es := $os.externalSecret | default dict }}
{{- $esS3 := $es.s3 | default dict }}
{{- $esG := $es.google | default dict }}
{{- $remote := dict }}
{{- $esUseS3 := false }}
{{- $esUseGoogle := false }}
{{- if $es.enabled }}
{{- $inlineVals := dict "s3.accessKeyId" $s3.accessKeyId "s3.secretAccessKey" $s3.secretAccessKey "s3.region" $s3.region "google.applicationCredentials" $g.applicationCredentials }}
{{- range $label := list "google.applicationCredentials" "s3.accessKeyId" "s3.region" "s3.secretAccessKey" }}
{{- $m := get $inlineVals $label }}
{{- if or (dig "name" "" ($m | default dict)) (dig "key" "" ($m | default dict)) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret.enabled produces the credential Secret itself: %s must be empty (a Secret reference of your own and an ExternalSecret are mutually exclusive)") $label) }}
{{- end }}
{{- end }}
{{- if not (dig "secretStoreRef" "name" "" $es) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret.secretStoreRef.name is required when externalSecret.enabled") }}
{{- end }}
{{- $esVals := dict "s3.accessKeyId" $esS3.accessKeyId "s3.secretAccessKey" $esS3.secretAccessKey "s3.region" $esS3.region "google.applicationCredentials" $esG.applicationCredentials }}
{{- range $label := list "google.applicationCredentials" "s3.accessKeyId" "s3.region" "s3.secretAccessKey" }}
{{- $m := get $esVals $label }}
{{- if or (dig "key" "" ($m | default dict)) (dig "property" "" ($m | default dict)) }}
{{- if not (dig "key" "" $m) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret.%s needs the remote key (a property alone names nothing)") $label) }}
{{- end }}
{{- $_ := set $remote $label true }}
{{- end }}
{{- end }}
{{- $esUseS3 = or (hasKey $remote "s3.accessKeyId") (hasKey $remote "s3.secretAccessKey") (hasKey $remote "s3.region") }}
{{- $esUseGoogle = hasKey $remote "google.applicationCredentials" }}
{{- if and $esUseS3 $esUseGoogle }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret: both an s3 and a google remote key are set; set exactly one credential kind") }}
{{- end }}
{{- if not (or $esUseS3 $esUseGoogle) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret: no remote key set; set s3 (accessKeyId and secretAccessKey) or google (applicationCredentials)") }}
{{- end }}
{{- if and $esUseS3 (not (and (hasKey $remote "s3.accessKeyId") (hasKey $remote "s3.secretAccessKey"))) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret.s3 needs both accessKeyId.key and secretAccessKey.key") }}
{{- end }}
{{- $esApi := "external-secrets.io/v1/ExternalSecret" }}
{{- if not ($root.Capabilities.APIVersions.Has $esApi) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.externalSecret.enabled needs the kind ExternalSecret (%s), which this cluster does not serve: install the External Secrets Operator (a release serving external-secrets.io/v1) first. For an offline render (helm template) pass --api-versions %s") $esApi $esApi) }}
{{- end }}
{{- if $esUseS3 }}
{{- $s3 = dict "accessKeyId" (dict "name" $esName "key" "ACCESS_KEY_ID") "secretAccessKey" (dict "name" $esName "key" "ACCESS_SECRET_KEY") }}
{{- if hasKey $remote "s3.region" }}{{ $_ := set $s3 "region" (dict "name" $esName "key" "REGION") }}{{ end }}
{{- else }}
{{- $g = dict "applicationCredentials" (dict "name" $esName "key" "credentials.json") }}
{{- end }}
{{- end }}
{{- $given := dict }}
{{- $givenVals := dict "s3.accessKeyId" $s3.accessKeyId "s3.secretAccessKey" $s3.secretAccessKey "s3.region" $s3.region "google.applicationCredentials" $g.applicationCredentials }}
{{- range $label := list "google.applicationCredentials" "s3.accessKeyId" "s3.region" "s3.secretAccessKey" }}
{{- $m := get $givenVals $label }}
{{- if or (dig "name" "" ($m | default dict)) (dig "key" "" ($m | default dict)) }}
{{- $_ := set $given $label true }}
{{- if not (and (dig "name" "" $m) (dig "key" "" $m)) }}
{{- fail (printf (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.%s needs both name and key") $label) }}
{{- end }}
{{- end }}
{{- end }}
{{- $useS3 := or (hasKey $given "s3.accessKeyId") (hasKey $given "s3.secretAccessKey") (hasKey $given "s3.region") }}
{{- $useGoogle := hasKey $given "google.applicationCredentials" }}
{{- if and $useS3 $useGoogle }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore: more than one credential kind given (s3 and google); set exactly one") }}
{{- end }}
{{- if not (or $useS3 $useGoogle) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore: no credentials given; set exactly one of s3 (accessKeyId, secretAccessKey) or google (applicationCredentials)") }}
{{- end }}
{{- if $useS3 }}
{{- if not (and (hasKey $given "s3.accessKeyId") (hasKey $given "s3.secretAccessKey")) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.s3 needs both accessKeyId and secretAccessKey") }}
{{- end }}
{{- if not (hasPrefix "s3://" $dest) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.s3 credentials need a destinationPath starting with s3://") }}
{{- end }}
{{- end }}
{{- if and $useGoogle (not (hasPrefix "gs://" $dest)) }}
{{- fail (replace "db.cloudnativepg.backup.objectStore" $px "db.cloudnativepg.backup.objectStore.google credentials need a destinationPath starting with gs://") }}
{{- end }}
{{- range $k, $v := dict "dest" $dest "s3" $s3 "g" $g "given" $given "useS3" $useS3 "useGoogle" $useGoogle "es" $es "esS3" $esS3 "esG" $esG "esUseS3" $esUseS3 "esUseGoogle" $esUseGoogle "remote" $remote }}
{{- $_ := set $out $k $v }}
{{- end }}
{{- end -}}

{{- /* keycloak.yaml -- a list or map as YAML on one line (JSON is YAML), whole and unchanged or not at all. YAML also ends a line at U+2028 and
     U+2029, which toYaml leaves as they are and nindent does not indent; toJson writes them as escapes. A text that would be lost or changed
     stops the render, naming its key. Takes a dict: key (the path in the values) and value. */ -}}
{{- define "keycloak.yaml" -}}
{{- $json := dict "value" .value | toJson -}}
{{- if ne $json (dict "value" .value | toYaml | fromYaml | toJson) -}}
{{- fail (printf "%s cannot be written as YAML: check its text for control characters" .key) -}}
{{- end -}}
{{- toJson .value -}}
{{- end -}}

{{- /* keycloak.networkPolicy -- the Keycloak CR's spec.networkPolicy from keycloak.networkPolicy (empty when nothing is restricted).
     Each of http, https and management is a list of standard Kubernetes NetworkPolicyPeer, passed as they are. An EMPTY list means every
     source (the operator's semantics), so it renders nothing. Refused, naming the key: a peer with no field (Kubernetes reads {} as every
     source) and an ipBlock together with a selector (Kubernetes rejects the combination). */ -}}
{{- define "keycloak.networkPolicy" -}}
{{- $np := .Values.keycloak.networkPolicy | default dict -}}
{{- $out := dict -}}
{{- range $port := list "http" "https" "management" -}}
{{- $peers := get $np $port | default list -}}
{{- if not (kindIs "slice" $peers) -}}
{{- fail (printf "keycloak.networkPolicy.%s must be a list of NetworkPolicy peers" $port) -}}
{{- end -}}
{{- $pn := 0 -}}
{{- range $peer := $peers -}}
{{- $pn = add1 $pn -}}
{{- if not (kindIs "map" $peer) -}}
{{- fail (printf "keycloak.networkPolicy.%s, entry number %d must be a NetworkPolicy peer (ipBlock, or namespaceSelector and/or podSelector)" $port $pn) -}}
{{- end -}}
{{- if not $peer -}}
{{- fail (printf "keycloak.networkPolicy.%s, entry number %d is an empty peer, which Kubernetes reads as every source: name a podSelector, a namespaceSelector or an ipBlock (to allow every source, leave the list empty)" $port $pn) -}}
{{- end -}}
{{- if and (hasKey $peer "ipBlock") (or (hasKey $peer "podSelector") (hasKey $peer "namespaceSelector")) -}}
{{- fail (printf "keycloak.networkPolicy.%s, entry number %d combines ipBlock with a selector, which Kubernetes does not accept: use two peers" $port $pn) -}}
{{- end -}}
{{- end -}}
{{- if $peers -}}
{{- $_ := set $out $port $peers -}}
{{- end -}}
{{- end -}}
{{- if $out -}}
{{- include "keycloak.yaml" (dict "key" "keycloak.networkPolicy" "value" $out) -}}
{{- end -}}
{{- end -}}

{{- /*
The CNPG spec.walStorage block, rendered only when db.cloudnativepg.walStorage.size is set. A storageClass without a size is a
mistake (nothing would be rendered and the class silently ignored), so it fails the render naming both keys.
Input: dict "c" (.Values.db.cloudnativepg).
*/ -}}
{{- define "keycloak.walStorage" -}}
{{- $w := dig "walStorage" dict .c -}}
{{- if and (not $w.size) $w.storageClass -}}
{{- fail "db.cloudnativepg.walStorage.storageClass is set but db.cloudnativepg.walStorage.size is empty: no WAL volume would be rendered and the class would be ignored. Set walStorage.size, or unset the storageClass" -}}
{{- end -}}
{{- if $w.size }}
  walStorage:
    size: {{ $w.size | quote }}
    {{- with $w.storageClass }}
    storageClass: {{ . | quote }}
    {{- end }}
{{- end -}}
{{- end -}}

{{- /*
The CNPG spec.affinity block: how strictly the database pods are kept on different machines. Nothing is rendered while both keys are empty, and then
the operator's own rule applies (preferred, over kubernetes.io/hostname). Every Cluster this chart renders gets the same block: they have the same
number of instances, and a Cluster that later becomes the main one keeps its rule, so its primary does not restart for it.
Input: dict "c" (.Values.db.cloudnativepg).
*/ -}}
{{- define "keycloak.dbAffinity" -}}
{{- $a := dig "affinity" dict .c | default dict -}}
{{- $type := $a.podAntiAffinityType | default "" -}}
{{- if not (has $type (list "" "preferred" "required")) -}}
{{- fail "db.cloudnativepg.affinity.podAntiAffinityType must be preferred or required (or empty: the operator's own rule, preferred)" -}}
{{- end -}}
{{- if or $type $a.topologyKey }}
  affinity:
    {{- with $type }}
    podAntiAffinityType: {{ . | quote }}
    {{- end }}
    {{- with $a.topologyKey }}
    topologyKey: {{ . | quote }}
    {{- end }}
{{- end -}}
{{- end -}}

{{- /*
The CNPG spec.postgresql.synchronous block: a write is confirmed only once one standby has it too. Only the word is a value; method any and number 1
are fixed, so there is no combination in which the loss of ONE instance stops all writes:
  preferred  needs two instances: a standby that is not ready leaves the list, and the primary goes on alone
  required   needs three: with two, the loss of the standby would stop every write, and with it every sign-in
Input: dict "c" (.Values.db.cloudnativepg).
*/ -}}
{{- define "keycloak.dbSynchronous" -}}
{{- $s := dig "synchronous" dict .c | default dict -}}
{{- $word := $s.dataDurability | default "" -}}
{{- $n := int .c.instances -}}
{{- if not (has $word (list "" "preferred" "required")) -}}
{{- fail "db.cloudnativepg.synchronous.dataDurability must be preferred or required (or empty: asynchronous replication)" -}}
{{- end -}}
{{- if and $word (lt $n 2) -}}
{{- fail (printf "db.cloudnativepg.synchronous.dataDurability is %s, but db.cloudnativepg.instances is %d: synchronous replication needs a second instance to confirm a write. Set instances to 2 or more, or leave dataDurability empty" $word $n) -}}
{{- end -}}
{{- if and (eq $word "required") (lt $n 3) -}}
{{- fail (printf "db.cloudnativepg.synchronous.dataDurability is required, but db.cloudnativepg.instances is %d: when one of two instances is lost, every write would wait for it, and nobody could sign in. Set dataDurability to preferred, or instances to 3 or more" $n) -}}
{{- end -}}
{{- if $word }}
  postgresql:
    synchronous:
      method: any
      number: 1
      dataDurability: {{ $word | quote }}
{{- end -}}
{{- end -}}

{{- /*
CNPG spec.primaryUpdateMethod: how the primary is replaced when its pod has to change. Nothing is rendered while the word is empty, and then the
operator's default applies (restart). No combination is refused: with one instance the operator restarts it whatever the word says, and this chart
renders no PostgreSQL parameters, which the operator refuses to change together with the image under switchover.
Input: dict "c" (.Values.db.cloudnativepg).
*/ -}}
{{- define "keycloak.dbPrimaryUpdateMethod" -}}
{{- $word := dig "primaryUpdateMethod" "" .c | default "" -}}
{{- if not (has $word (list "" "restart" "switchover")) -}}
{{- fail "db.cloudnativepg.primaryUpdateMethod must be restart or switchover (or empty: the operator's default, restart)" -}}
{{- end -}}
{{- if $word }}
  primaryUpdateMethod: {{ $word | quote }}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.checkCertificateInstances -- refuses a serving certificate (keycloak.http.certificate.enabled) with fewer
     than two instances, unless keycloak.http.certificate.allowSingleInstance is true. Every renewal changes the Secret the
     operator hashes into the pod template, so Keycloak restarts at every renewal; with one instance that is a gap with no
     sign-in page and a sign-in in progress starts over, with two the restart is rolling and neither happens. Read with dig
     and default, so an upgrade with --reuse-values from a release without the keys behaves as the defaults (instances 1,
     allowSingleInstance false). Called from templates/certificate.yaml only when the certificate is enabled.
     --------------------------------------------------------------------------------------- */}}
{{- define "keycloak.checkCertificateInstances" -}}
{{- $n := int (.Values.keycloak.instances | default 1) -}}
{{- if and (lt $n 2) (not (dig "http" "certificate" "allowSingleInstance" false .Values.keycloak)) -}}
{{- fail "keycloak.http.certificate.enabled needs keycloak.instances of 2 or more (it is below 2 here; unset or 0 counts as 1): every renewal of the certificate restarts Keycloak, and with one instance sign-in is unavailable for the length of the restart and a sign-in in progress has to start over. Set keycloak.instances: 2 (the restart is then rolling), or keycloak.http.certificate.allowSingleInstance: true to accept the gap" -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.dbServiceAccountName -- spec.serviceAccountName of one database Cluster: nothing for "operator" (the default), the Cluster's own name
     for "existing" and "create". Only that name: the operator gives its Role <cluster> once, to the account the Cluster has when it is created,
     and goes back to the account <cluster> when the field is gone. With one name for all three words the rights are always there.
     Parameters: key (for the message), mode, cluster. */}}
{{- define "keycloak.dbServiceAccountName" -}}
{{- if has .mode (list "existing" "create") }}{{ .cluster }}
{{- else if not (eq (toString .mode) "operator") }}{{ fail (printf "%s must be operator, existing or create" .key) }}
{{- end }}
{{- end -}}

{{/* ---------------------------------------------------------------------------------------
     keycloak.dbServiceAccount -- the ServiceAccount of one database Cluster, for the word "create".
     An account the operator made is taken over, not refused: that is the repair of a database whose account CloudNativePG 1.31 has closed. Plain Helm
     asks for --take-ownership there. The account then still has the Cluster as its owner (ownerReference) and goes when the Cluster is deleted.
     automountServiceAccountToken is written although true is Kubernetes' default: CloudNativePG 1.31 sets it to false while the word is "operator",
     and Helm corrects only fields the chart states.
     Parameters: root, cluster. */}}
{{- define "keycloak.dbServiceAccount" -}}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ .cluster | quote }}
  labels:
    {{- include "keycloak.labels" .root | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
automountServiceAccountToken: true
{{ end -}}
