{{- define "imageengine.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "imageengine.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "imageengine.chart" -}}
{{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* The shared pull Secret comes first, then any pod-specific Secrets.
Omit the field altogether when there are no names. */}}
{{- define "imageengine.imagePullSecrets" -}}
{{- with prepend (.extra | default list) .ctx.Values.secrets.imagePullSecretName | compact -}}
imagePullSecrets:
  {{- range . }}
  - name: {{ . | toYaml }}
  {{- end }}
{{- end -}}
{{- end -}}

{{/*
Fetcher ServiceAccount name. With fetcher.serviceAccount.create it is
fetcher.serviceAccount.name, or "<fullname>-fetcher" when that is empty.
Without create it is fetcher.serviceAccount.name, which may be empty: the pods
then run as the namespace's default ServiceAccount and the chart sets no
serviceAccountName.
*/}}
{{- define "imageengine.fetcherServiceAccountName" -}}
{{- $sa := default (dict) .Values.fetcher.serviceAccount -}}
{{- if $sa.create -}}
{{- default (printf "%s-fetcher" (include "imageengine.fullname" .)) $sa.name -}}
{{- else -}}
{{- default "" $sa.name -}}
{{- end -}}
{{- end -}}

{{/*
OSC sharding client env vars (used by backend, fetcher, processor).
Points the client at the OSC headless Service's SRV record for Kubernetes shard
discovery (ADR 0019): it discovers every shard, sizes to replicaCount
automatically (no per-host OSC{i}_HOST list to hand-maintain — a resize is
picked up within one refresh), and derives each shard's ordinal from its pod
hostname. Routing uses rendezvous/HRW hashing by default (ADR 0020, override via
objectStorageCache.client.hash). The port name "osc" matches the headless
Service's named port, so OSCCLIENT_SRV_PORTNAME is left at its default.
Usage: {{ include "imageengine.oscShardEnv" . | nindent 12 }}
*/}}
{{- define "imageengine.oscShardEnv" -}}
{{- $full := include "imageengine.fullname" . -}}
- name: OSCCLIENT_SRV_NAME
  value: "{{ $full }}-osc-headless.{{ .Release.Namespace }}.svc.cluster.local"
- name: OSCCLIENT_HASH
  value: {{ .Values.objectStorageCache.client.hash | default "hrw" | quote }}
{{- end -}}

{{/*
OpenTelemetry tracing env for a component (ADR 0007). Emits nothing when
otel.enabled is false, so tracing stays fully opt-in. Otherwise sets the
component's *_OTEL_ENABLED flag, the OTLP endpoint (if configured; leave empty
to rely on OpenTelemetry-Operator injection), a default
OTEL_RESOURCE_ATTRIBUTES=deployment.environment=<identity.environment>
(unless the caller supplies OTEL_RESOURCE_ATTRIBUTES in otel.env, which then
wins), and any shared OTEL_* vars. otel.env follows the same scalar/map
convention as a component's env (see imageengine.renderEnv), so a collector
credential such as OTEL_EXPORTER_OTLP_HEADERS can come from a Secret.
Usage: {{ include "imageengine.otelEnv" (dict "ctx" . "enableVar" "EDGE_OTEL_ENABLED") }}
*/}}
{{- define "imageengine.otelEnv" -}}
{{- $otel := .ctx.Values.otel -}}
{{- if and $otel $otel.enabled }}
- name: {{ .enableVar }}
  value: "true"
{{- if $otel.endpoint }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: {{ $otel.endpoint | quote }}
{{- end }}
{{- /* Tag every span with the deployment environment out of the box, sourced
       from identity.environment. Skipped when the caller already sets
       OTEL_RESOURCE_ATTRIBUTES in otel.env (their value wins, no duplicate). */ -}}
{{- $env := include "imageengine.appEnv" .ctx -}}
{{- if and $env (not (hasKey (default (dict) $otel.env) "OTEL_RESOURCE_ATTRIBUTES")) }}
- name: OTEL_RESOURCE_ATTRIBUTES
  value: {{ printf "deployment.environment=%s" $env | quote }}
{{- end }}
{{- include "imageengine.renderEnv" $otel.env }}
{{- end }}
{{- end -}}

{{/*
=============================================================================
Provider-Aware Helpers
=============================================================================
These helpers automatically apply provider-specific defaults when the
'provider' value is set, while still allowing explicit overrides.
*/}}

{{/*
Get the storage class based on provider or explicit setting, for the OSC.
Priority: explicit value > provider preset > "standard"
Usage: {{ include "imageengine.storageClass" . }}
*/}}
{{- define "imageengine.storageClass" -}}
{{- include "imageengine.storageClassFor" (dict "ctx" . "explicit" .Values.objectStorageCache.persistence.storageClass) -}}
{{- end -}}

{{/*
The same rule for any component's volume: its own storageClass when set, else
the provider preset, else "standard".
Usage: {{ include "imageengine.storageClassFor" (dict "ctx" . "explicit" .Values.nats.persistence.storageClass) }}
*/}}
{{- define "imageengine.storageClassFor" -}}
{{- $v := .ctx.Values -}}
{{- if .explicit -}}
{{- .explicit -}}
{{- else if and $v.provider (hasKey $v.providerPresets $v.provider) -}}
{{- $preset := index $v.providerPresets $v.provider -}}
{{- $preset.storageClass | default "standard" -}}
{{- else -}}
standard
{{- end -}}
{{- end -}}

{{/*
Get the ingress class based on provider or explicit setting.
Priority: explicit value > provider preset > "" (no ingressClassName, so the
cluster's default IngressClass picks the Ingress up).
Usage: {{ include "imageengine.ingressClass" . }}
*/}}
{{- define "imageengine.ingressClass" -}}
{{- if .Values.ingress.className -}}
{{- .Values.ingress.className -}}
{{- else if and .Values.provider (hasKey .Values.providerPresets .Values.provider) -}}
{{- (index .Values.providerPresets .Values.provider).ingressClass | default "" -}}
{{- end -}}
{{- end -}}

{{/*
Get merged ingress annotations (provider defaults + explicit overrides).
Explicit annotations take precedence over provider defaults.
Usage: {{ include "imageengine.ingressAnnotations" . | nindent 4 }}
*/}}
{{- define "imageengine.ingressAnnotations" -}}
{{- $annotations := dict -}}
{{- /* Apply provider preset annotations first, but only when the effective ingress
       class still matches the preset's class. Preset ingress annotations are
       class-specific (e.g. alb.ingress.kubernetes.io/* for AWS), so if the user
       overrides ingress.className to something else we must not inject them. */ -}}
{{- if and .Values.provider (hasKey .Values.providerPresets .Values.provider) -}}
{{- $preset := index .Values.providerPresets .Values.provider -}}
{{- $effectiveClass := include "imageengine.ingressClass" . -}}
{{- if and $preset.ingressAnnotations $preset.ingressClass (eq $effectiveClass $preset.ingressClass) -}}
{{- $annotations = merge $annotations $preset.ingressAnnotations -}}
{{- end -}}
{{- end -}}
{{- /* Merge explicit annotations last so they win on conflicts */ -}}
{{- if .Values.ingress.annotations -}}
{{- $annotations = mergeOverwrite $annotations .Values.ingress.annotations -}}
{{- end -}}
{{- /* Output the annotations */ -}}
{{- range $key, $value := $annotations }}
{{ $key }}: {{ $value | quote }}
{{- end -}}
{{- end -}}

{{/*
Get merged edge Service annotations (provider defaults + explicit overrides).
Explicit service.annotations take precedence over provider defaults, so a
deployment can, for example, set the AWS LB scheme back to "internal".
In clientIP proxyProtocol mode the provider's PROXY protocol annotation is added
too, unless clientIP.proxyProtocol.annotateService is false.
Usage: {{ include "imageengine.serviceAnnotations" . | nindent 4 }}
*/}}
{{- define "imageengine.serviceAnnotations" -}}
{{- $annotations := dict -}}
{{- /* Apply provider preset annotations first */ -}}
{{- if and .Values.provider (hasKey .Values.providerPresets .Values.provider) -}}
{{- $preset := index .Values.providerPresets .Values.provider -}}
{{- if $preset.serviceAnnotations -}}
{{- $annotations = merge $annotations $preset.serviceAnnotations -}}
{{- end -}}
{{- $pp := (.Values.clientIP | default dict).proxyProtocol | default dict -}}
{{- if and $preset.proxyProtocolAnnotations (eq (include "imageengine.clientIPMode" .) "proxyProtocol") (eq .Values.service.type "LoadBalancer") (ne $pp.annotateService false) -}}
{{- $annotations = merge $annotations $preset.proxyProtocolAnnotations -}}
{{- end -}}
{{- end -}}
{{- /* Merge explicit annotations last so they win on conflicts */ -}}
{{- if .Values.service.annotations -}}
{{- $annotations = mergeOverwrite $annotations .Values.service.annotations -}}
{{- end -}}
{{- /* Output the annotations */ -}}
{{- range $key, $value := $annotations }}
{{ $key }}: {{ $value | quote }}
{{- end -}}
{{- end -}}

{{/*
=============================================================================
Client IP (docs/CUSTOMIZATIONS.md, "How do I preserve the client IP?")
=============================================================================
*/}}

{{/*
"true" when images.edge understands the EDGE_CLIENT_IP_SOURCE / EDGE_PROXY_PROTOCOL
settings (edge 4.10.0+), else "". Tags that are not a version (e.g. "latest", a
digest) are assumed to.
*/}}
{{- define "imageengine.edgeSupportsClientIP" -}}
{{- $v := regexFind "^v?[0-9]+\\.[0-9]+\\.[0-9]+" (toString .Values.images.edge) -}}
{{- if or (not $v) (semverCompare ">=4.10.0" $v) -}}true{{- end -}}
{{- end -}}

{{/*
Effective clientIP mode: legacy | direct | proxyProtocol | forwardedFor.
auto picks by how traffic reaches the edge:
  ingress.enabled                                  -> forwardedFor
  LoadBalancer on a provider with a PROXY preset   -> proxyProtocol
  anything else                                    -> direct
and stays legacy while images.edge predates 4.10.0.
Usage: {{ include "imageengine.clientIPMode" . }}
*/}}
{{- define "imageengine.clientIPMode" -}}
{{- $mode := (.Values.clientIP | default dict).mode | default "auto" -}}
{{- if ne $mode "auto" -}}
{{- $mode -}}
{{- else if not (include "imageengine.edgeSupportsClientIP" .) -}}
legacy
{{- else if or .Values.ingress.enabled (.Values.httpRoute | default dict).enabled -}}
forwardedFor
{{- else if and (eq .Values.service.type "LoadBalancer") (include "imageengine.hasProxyProtocolPreset" .) -}}
proxyProtocol
{{- else -}}
direct
{{- end -}}
{{- end -}}

{{/* "true" when the provider preset can make its load balancer send PROXY headers. */}}
{{- define "imageengine.hasProxyProtocolPreset" -}}
{{- if and .Values.provider (hasKey .Values.providerPresets .Values.provider) -}}
{{- if (index .Values.providerPresets .Values.provider).proxyProtocolAnnotations -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Proxies that append to X-Forwarded-For in forwardedFor mode. clientIP.forwardedHops
0 means auto: 2 for GCE ingress (it appends the client and its own address),
otherwise 1.
*/}}
{{- define "imageengine.forwardedHops" -}}
{{- $hops := int ((.Values.clientIP | default dict).forwardedHops | default 0) -}}
{{- if gt $hops 0 -}}
{{- $hops -}}
{{- else if eq (include "imageengine.ingressClass" .) "gce" -}}
2
{{- else -}}
1
{{- end -}}
{{- end -}}

{{/*
Edge Service externalTrafficPolicy. An explicit service.externalTrafficPolicy
wins. In direct mode on a provider preset without PROXY support (gke, azure) a
LoadBalancer gets Local, since that is the only way its peer is the client.
*/}}
{{- define "imageengine.externalTrafficPolicy" -}}
{{- if .Values.service.externalTrafficPolicy -}}
{{- .Values.service.externalTrafficPolicy -}}
{{- else if and (eq .Values.service.type "LoadBalancer") (eq (include "imageengine.clientIPMode" .) "direct") (has .Values.provider (list "gke" "azure")) -}}
Local
{{- end -}}
{{- end -}}

{{/*
Edge env for the effective clientIP mode. Each var is skipped when edge.env
sets it, so an explicit override wins.
Usage: {{ include "imageengine.clientIPEnv" . | nindent 12 }}
*/}}
{{- define "imageengine.clientIPEnv" -}}
{{- $c := .Values.clientIP | default dict -}}
{{- $env := default (dict) .Values.edge.env -}}
{{- $mode := include "imageengine.clientIPMode" . -}}
{{- if eq $mode "proxyProtocol" }}
{{- include "imageengine.derivedEnv" (dict "name" "EDGE_PROXY_PROTOCOL" "value" (($c.proxyProtocol | default dict).policy | default "optional") "env" $env) }}
{{- end }}
{{- if or (eq $mode "proxyProtocol") (eq $mode "direct") }}
{{- include "imageengine.derivedEnv" (dict "name" "EDGE_CLIENT_IP_SOURCE" "value" "remote-addr" "env" $env) }}
{{- else if eq $mode "forwardedFor" }}
{{- include "imageengine.derivedEnv" (dict "name" "EDGE_CLIENT_IP_SOURCE" "value" "x-forwarded-for" "env" $env) }}
{{- include "imageengine.derivedEnv" (dict "name" "EDGE_XFF_TRUSTED_HOPS" "value" (include "imageengine.forwardedHops" .) "env" $env) }}
{{- end }}
{{- if and (ne $mode "legacy") $c.trustedProxies }}
{{- include "imageengine.derivedEnv" (dict "name" "EDGE_TRUSTED_PROXIES" "value" (join "," $c.trustedProxies) "env" $env) }}
{{- end }}
{{- end -}}

{{/*
Deployment environment name (identity.environment) — the single source of truth,
resolved nil-safely at template time. Feeds the ENVIRONMENT label, every
component's *_SENTRY_ENV / APP_ENV, and the OTel deployment.environment attribute.
Usage: {{ include "imageengine.appEnv" $ }}
*/}}
{{- define "imageengine.appEnv" -}}
{{- (.Values.identity | default dict).environment | default "" -}}
{{- end -}}

{{/*
Effective provider name for the telemetry/logging PROVIDER label.
Uses identity.provider if set, otherwise the top-level provider.
Usage: {{ include "imageengine.providerName" . }}
*/}}
{{- define "imageengine.providerName" -}}
{{- $identity := .Values.identity | default dict -}}
{{- if $identity.provider -}}
{{- $identity.provider -}}
{{- else if .Values.provider -}}
{{- .Values.provider -}}
{{- else -}}
unknown
{{- end -}}
{{- end -}}

{{/*
Deployment-identity env, emitted on every component. Users set friendly camelCase
keys under `identity:` (environment, region, availabilityZone, deploy, product,
hostId, hostname, hostType, hostImage, provider); this helper maps each to the
env var the binaries actually read (ENVIRONMENT, REGION, AZ, DEPLOY, PRODUCT,
HOST_ID, HOSTNAME, HOST_TYPE, HOST_IMAGE) at template time, so the values
interface stays idiomatic and the env-var names are an implementation detail.
Empty labels are omitted. PROVIDER always resolves via providerName. ENVIRONMENT
is the single source of truth (imageengine.appEnv) that also drives *_SENTRY_ENV /
APP_ENV / OTel. Do NOT reintroduce raw UPPERCASE env-var keys under identity.
Usage: {{ include "imageengine.identityEnv" $ | nindent 12 }}
*/}}
{{- define "imageengine.identityEnv" -}}
{{- $id := .Values.identity | default dict -}}
{{- with include "imageengine.appEnv" . }}
- name: ENVIRONMENT
  value: {{ . | quote }}
{{- end }}
- name: PROVIDER
  value: {{ include "imageengine.providerName" . | quote }}
{{- with $id.region }}
- name: REGION
  value: {{ . | quote }}
{{- end }}
{{- with $id.availabilityZone }}
- name: AZ
  value: {{ . | quote }}
{{- end }}
{{- with $id.deploy }}
- name: DEPLOY
  value: {{ . | quote }}
{{- end }}
{{- with $id.product }}
- name: PRODUCT
  value: {{ . | quote }}
{{- end }}
{{- with $id.hostId }}
- name: HOST_ID
  value: {{ . | quote }}
{{- end }}
{{- with $id.hostname }}
- name: HOSTNAME
  value: {{ . | quote }}
{{- end }}
{{- with $id.hostType }}
- name: HOST_TYPE
  value: {{ . | quote }}
{{- end }}
{{- with $id.hostImage }}
- name: HOST_IMAGE
  value: {{ . | quote }}
{{- end }}
{{- end -}}

{{/*
Emit a single env var whose value must track ONE chart-level source of truth
(identity.environment, controller.reloadInterval, objectStorageCache.storagePath)
resolved at template time — the correct replacement for the values.yaml YAML
anchors that used to freeze these. Skipped when the component's own env map
already defines the key, so an explicit per-component override still wins with no
duplicate key.
Usage: {{ include "imageengine.derivedEnv" (dict "name" "IE_CONTROLLER_RELOAD_INTERVAL" "value" $.Values.controller.reloadInterval "env" $.Values.controller.env) | nindent 12 }}
*/}}
{{- define "imageengine.derivedEnv" -}}
{{- if not (hasKey (default (dict) .env) .name) }}
- name: {{ .name }}
  value: {{ .value | default "" | quote }}
{{- end }}
{{- end -}}

{{/*
derivedEnv for a setting with a default of its own in the binary: nothing is
emitted when the value is empty, because a set-but-empty variable replaces
that default.
Usage: {{ include "imageengine.derivedEnvIfSet" (dict "name" "IE_CONTROLLER_SENTRY_DSN" "value" $.Values.sentry.CONTROLLER_DSN "env" $env) | nindent 12 }}
*/}}
{{- define "imageengine.derivedEnvIfSet" -}}
{{- if and (not (kindIs "invalid" .value)) (ne (toString .value) "") }}
{{- include "imageengine.derivedEnv" . }}
{{- end }}
{{- end -}}

{{/*
Emit a built-in env var sourced from one of the chart's own Secrets. Skipped when
the component's env map already defines the key, so an operator who keeps the
value in a differently-named Secret (or supplies it some other way) gets their
definition instead of a duplicate name.
Usage: {{ include "imageengine.secretEnv" (dict "name" "IE_ORIGINFETCHER_AWS_ACCESS_KEY_ID" "secret" "ie-kube-fetcher" "key" "AWS_KEY" "optional" true "env" $.Values.fetcher.env) | nindent 12 }}
*/}}
{{- define "imageengine.secretEnv" -}}
{{- if not (hasKey (default (dict) .env) .name) }}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ .secret }}
      key: {{ .key }}
      {{- if .optional }}
      optional: true
      {{- end }}
{{- end }}
{{- end -}}

{{/*
The settings the edge, the backend and the object storage cache no longer read
since chart 1.13.0: the Controller reads their configuration and purges for
them (docs/CONTROLLER.md), and the object storage cache's cleaner (OSC 5) reads
an expiry journal on an I/O budget instead of walking the store on a timer
(OSC_WALKERDELAY, OSC_DISK_FREE_CHECK_COUNT; the server no longer starts it:
OSC_EXPIRER_LOOP_DELAY, OSC_CLEANUP_MAX_TTL). THE ONE LIST of them:
  keys:     values key of the component -> env key -> [the old chart default,
            still accepted ("" = none), the hint validate-controller.yaml gives]
  prefixes: values key of the component -> the env-key prefixes of the old
            names of those settings (any value but "" is refused)
validate-controller.yaml fails the render on a key set to anything else than
its old default; imageengine.keptEnv leaves every one of them out of the pod.
*/}}
{{- define "imageengine.removedEnv" -}}
keys:
  edge:
    EDGE_UAS_SOURCE: ["api", engines]
    EDGE_UAS_FILE_1: ["", engines]
    EDGE_UAS_FILE_2: ["", engines]
    EDGE_UAS_REFRESH_INTERVAL: ["300s", engines]
    EDGE_ORIGIN_CONF_SOURCE: ["api", engines]
    EDGE_ORIGIN_CONF_FILE_1: ["", engines]
    EDGE_ORIGIN_CONF_FILE_2: ["", engines]
    EDGE_ORIGIN_CONF_REFRESH_INTERVAL: ["", engines]
    EDGE_API_KEY: ["", engines]
    EDGE_API_URL: ["", engines]
    EDGE_API_TIMEOUT: ["", gone]
    EDGE_API_MAX_RETRIES: ["", gone]
    EDGE_COREAPI_CLIENT_ID: ["", engines]
    EDGE_COREAPI_CLIENT_SECRET: ["", engines]
    EDGE_COREAPI_HOST: ["", engines]
    EDGE_COREAPI_SCOPE: ["", gone]
    CORE_API_HOST: ["", engines]
    EDGE_EMITTER_SERVER: ["", engines]
    EDGE_EMITTER_SERVER_KEY: ["", engines]
    EDGE_EMITTER_BAN_KEY: ["", engines]
    EDGE_EMITTER_ORIGINCONF_KEY: ["", engines]
    EDGE_EMITTER_CHANNEL: ["production/imageengine/frontend/settings", engines]
    EDGE_EMITTER_BAN_CHANNEL: ["production/imageengine/frontend/purge", engines]
    EDGE_EMITTER_ORIGINCONF_CHANNEL: ["production/imageengine/origin-conf/changes", engines]
    AWS_ACCESS_KEY_ID: ["", engines]
    AWS_SECRET_ACCESS_KEY: ["", engines]
  backend:
    IE_BACKEND_IMAGEENGINE_API_KEY: ["", engines]
    IE_BACKEND_IMAGEENGINE_API_URL: ["", engines]
    IE_BACKEND_IMAGEENGINE_API_TIMEOUT: ["10s", gone]
    IE_BACKEND_ORIGINCONFFILE_USE_API: ["true", engines]
    IE_BACKEND_ORIGINCONFFILE_1: ["", engines]
    IE_BACKEND_ORIGINCONFFILE_2: ["", engines]
    IE_BACKEND_AWS_ACCESS_KEY_ID: ["", engines]
    IE_BACKEND_AWS_SECRET_ACCESS_KEY: ["", engines]
    COREDATA_REFRESH_INTERVAL: ["300s", engines]
    COREDATA_CACHESIZE: ["", gone]
    IE_BACKEND_COREAPI_CLIENT_ID: ["", engines]
    IE_BACKEND_COREAPI_CLIENT_SECRET: ["", engines]
    CORE_API_HOST: ["", engines]
    ORIGINCONF_EMITTER_SERVER: ["", engines]
    ORIGINCONF_EMITTER_SERVER_ENABLE: ["true", gone]
    ORIGINCONF_EMITTER_CHANNEL: ["production/imageengine/origin-conf/changes", engines]
    ORIGINCONF_EMITTER_CHANNEL_KEY: ["", engines]
  objectStorageCache:
    IE_KUBE_API_KEY_RAW: ["", engines]
    OSC_EMITTER_SERVER: ["", engines]
    OSC_EMITTER_CHANNEL: ["production/imageengine/origin-cache/purge", engines]
    OSC_EMITTER_CHANNEL_KEY: ["", engines]
    OSC_EMITTER_RESULT_CHANNEL: ["production/imageengine/origin-cache/purge-result", gone]
    OSC_EMITTER_RESULT_CHANNEL_KEY: ["", gone]
    HOST: ["", gone]
    OSC_WALKERDELAY: ["1ms", expirer]
    OSC_DISK_FREE_CHECK_COUNT: ["", expirer]
    OSC_EXPIRER_LOOP_DELAY: ["", expirer]
    OSC_CLEANUP_MAX_TTL: ["", expirer]
prefixes:
  edge: [IEE_UAS_, IEE_ORIGINCONF, IE_ORIGIN_CONF_, IE_API_, IEE_EMITTER_]
{{- end -}}

{{/*
Copy a component's env map into .out without the settings it no longer reads
(imageengine.removedEnv), so a value copied from an older values.yaml at its
old default never reaches the pod. Renders nothing.
Usage: {{- $edgeEnv := dict }}{{- include "imageengine.keptEnv" (dict "ctx" $ "component" "edge" "out" $edgeEnv) }}
*/}}
{{- define "imageengine.keptEnv" -}}
{{- $removed := include "imageengine.removedEnv" .ctx | fromYaml -}}
{{- $keys := default (dict) (get $removed.keys .component) -}}
{{- $prefixes := default (list) (get $removed.prefixes .component) -}}
{{- $out := .out -}}
{{- range $k, $v := default (dict) (get .ctx.Values .component).env -}}
{{- $drop := hasKey $keys $k -}}
{{- range $prefixes }}{{ if hasPrefix . $k }}{{ $drop = true }}{{ end }}{{ end -}}
{{- if not $drop }}{{ $_ := set $out $k $v }}{{ end -}}
{{- end -}}
{{- end -}}

{{/*
The object storage cache's env, split between its two containers by what each
binary reads (OSC 5: cmd/osc and cmd/osc-expirer), into .server and .expirer.
Both start from objectStorageCache.env without the removed settings
(imageengine.keptEnv):
  - the cleaner's own settings (OSC_EXPIRER_*, the disk and inode thresholds
    OSC_FS_DISK_FREE_* / OSC_FS_INODE_FREE_*) go to the cleaner only;
  - the settings both read (log level, TTL, Go memory limit ratio, storage
    path, Sentry) go to both, with the same value;
  - everything else (NATS, statsd, shard depth, admission, journal, ...) and
    any other variable goes to the server only;
then objectStorageCache.expirer.env is added to the cleaner's, and wins. It may
not set OSC_MAX_TTL, OSC_APP_METADATA_RETENTION or OSC_FS_STORAGE_PATH
(validate-storage.yaml): the two containers must agree on them. Renders nothing.
Usage: {{- $oscEnv := dict }}{{- $expirerEnv := dict }}{{- include "imageengine.oscEnvs" (dict "ctx" $ "server" $oscEnv "expirer" $expirerEnv) }}
*/}}
{{- define "imageengine.oscEnvs" -}}
{{- $kept := dict -}}
{{- include "imageengine.keptEnv" (dict "ctx" .ctx "component" "objectStorageCache" "out" $kept) -}}
{{- $shared := include "imageengine.oscSharedEnv" . | splitList " " -}}
{{- $server := .server -}}
{{- $expirer := .expirer -}}
{{- range $k, $v := $kept -}}
{{- $own := or (hasPrefix "OSC_EXPIRER_" $k) (hasPrefix "OSC_FS_DISK_FREE_" $k) (hasPrefix "OSC_FS_INODE_FREE_" $k) -}}
{{- if or $own (has $k $shared) }}{{ $_ := set $expirer $k $v }}{{ end -}}
{{- if not $own }}{{ $_ := set $server $k $v }}{{ end -}}
{{- end -}}
{{- range $k, $v := default (dict) (dig "expirer" "env" (dict) .ctx.Values.objectStorageCache) -}}
{{- $_ := set $expirer $k $v -}}
{{- end -}}
{{- end -}}

{{/*
The settings both the object storage cache's server and its cleaner read,
space-separated. OSC_MAX_TTL, OSC_APP_METADATA_RETENTION and
OSC_FS_STORAGE_PATH must be equal in both.
*/}}
{{- define "imageengine.oscSharedEnv" -}}
OSC_LOGLEVEL OSC_MAX_TTL OSC_APP_METADATA_RETENTION OSC_MEMLIMIT_RATIO OSC_FS_STORAGE_PATH OSC_SENTRY_DSN OSC_SENTRY_ENV
{{- end -}}

{{/*
A number from values as a plain decimal string: YAML numbers reach templates
as float64, which would otherwise print 536870912 as 5.36870912e+08. Anything
else is returned as a string.
Usage: {{ include "imageengine.plainNumber" .Values.objectStorageCache.maxObjectBytes }}
*/}}
{{- define "imageengine.plainNumber" -}}
{{- if or (kindIs "float64" .) (kindIs "int" .) (kindIs "int64" .) -}}
{{- printf "%.0f" (float64 .) -}}
{{- else if not (kindIs "invalid" .) -}}
{{- toString . -}}
{{- end -}}
{{- end -}}

{{/*
One part of the cleaner's I/O budget (.field: maxIOPS or maxMiBps):
objectStorageCache.expirer.<field> when set, else the provider preset's
oscExpirer.<field>, else .fallback (the binary's own default).
Usage: {{ include "imageengine.oscExpirerBudget" (dict "ctx" $ "field" "maxIOPS" "fallback" 100) }}
*/}}
{{- define "imageengine.oscExpirerBudget" -}}
{{- $v := .ctx.Values -}}
{{- $explicit := dig "expirer" .field "" $v.objectStorageCache -}}
{{- $preset := "" -}}
{{- if and $v.provider (hasKey $v.providerPresets $v.provider) -}}
{{- $preset = dig "oscExpirer" .field "" (index $v.providerPresets $v.provider) -}}
{{- end -}}
{{- if and (not (kindIs "invalid" $explicit)) (ne (toString $explicit) "") -}}
{{- $explicit -}}
{{- else if and (not (kindIs "invalid" $preset)) (ne (toString $preset) "") -}}
{{- $preset -}}
{{- else -}}
{{- .fallback -}}
{{- end -}}
{{- end -}}

{{/*
Render a component's `env` map as a container env list. A scalar value sets the
variable's `value:`; a mapping value is emitted as its `valueFrom:` (e.g.
secretKeyRef / configMapKeyRef / fieldRef), so a variable can be sourced from a
Secret or ConfigMap instead of being inlined. Keys already emitted above a call
site should not be repeated here (a duplicate name breaks `helm upgrade`).
Usage: {{ include "imageengine.renderEnv" .Values.edge.env | nindent 12 }}
*/}}
{{- define "imageengine.renderEnv" -}}
{{- range $k, $v := . }}
{{- if eq $k "IE_CONTROLLER_LICENSE_FILE" }}
{{- fail "\n\nImageEngine: IE_CONTROLLER_LICENSE_FILE is set only on the Controller, from controller.licenseSecret. Set the Secret name there instead of using env." }}
{{- end }}
- name: {{ $k }}
{{- if kindIs "map" $v }}
  valueFrom:
    {{- toYaml $v | nindent 4 }}
{{- else }}
  value: {{ $v | quote }}
{{- end }}
{{- end }}
{{- end -}}


{{/*
A Kubernetes memory quantity ("1Gi", "1536Mi", "1.5G", "1073741824") in bytes,
or "" when it is empty or not a form this parses (an exponent like "1e9", or
milli units). Used only to check values, so an unparsed quantity skips the check
instead of failing the install.
Usage: {{ include "imageengine.memoryBytes" .Values.edge.resources.limits.memory }}
*/}}
{{- define "imageengine.memoryBytes" -}}
{{- $q := . -}}
{{- if kindIs "float64" $q -}}
{{- $q = printf "%.0f" $q -}}
{{- end -}}
{{- $q = toString $q | trim -}}
{{- if regexMatch "^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E)?$" $q -}}
{{- $units := dict "" 1.0 "Ki" 1024.0 "Mi" 1048576.0 "Gi" 1073741824.0 "Ti" 1099511627776.0 "Pi" 1125899906842624.0 "Ei" 1152921504606846976.0 "k" 1e3 "M" 1e6 "G" 1e9 "T" 1e12 "P" 1e15 "E" 1e18 -}}
{{- $num := regexFind "^[0-9]+(\\.[0-9]+)?" $q -}}
{{- $unit := trimPrefix $num $q -}}
{{- printf "%.0f" (mulf (float64 $num) (get $units $unit)) -}}
{{- end -}}
{{- end -}}

{{/*
=============================================================================
The ImageEngine Controller and the deployment's NATS (docs/CONTROLLER.md)
=============================================================================
Every topology runs one Controller and one NATS. The edge, the backend and
the object storage cache take their configuration and purges from this
release's NATS only, never from another release's.
*/}}

{{/* Labels that select this release's pods of one tier. Usage: (dict "ctx" . "tier" "nats") */}}
{{- define "imageengine.tierSelector" -}}
app: {{ include "imageengine.name" .ctx }}
tier: {{ .tier }}
app.kubernetes.io/instance: {{ .ctx.Release.Name | quote }}
{{- end -}}

{{/* The Secret holding one NATS password per role: generated, or controller.existingSecrets.natsAuth. */}}
{{- define "imageengine.natsAuthSecret" -}}
{{- (dig "existingSecrets" "natsAuth" "" .Values.controller) | default (printf "%s-nats-auth" (include "imageengine.fullname" .)) -}}
{{- end -}}

{{/* The Secret holding the keys that encrypt origin credentials and the keys of apps: generated, or controller.existingSecrets.credentialKeys. */}}
{{- define "imageengine.credentialKeysSecret" -}}
{{- (dig "existingSecrets" "credentialKeys" "" .Values.controller) | default (printf "%s-credential-keys" (include "imageengine.fullname" .)) -}}
{{- end -}}

{{/*
Where an app trades the ticket of a call for its key: the backend's direct API
(docs/APPS.md, "Apps with an account"). With the namespace, because apps may
run in another one.
*/}}
{{- define "imageengine.appCredentialsUrl" -}}
http://{{ include "imageengine.fullname" . }}-backend-direct.{{ .Release.Namespace }}.svc:9190/api/v1/app-credentials
{{- end -}}

{{/*
The keys of apps that you mount yourself (controller.appCredentialsSecret), for
the three pods that read them: the Controller, the backend and the app worker.
The setting, the mount and the volume; nothing without the Secret. The volume
is optional: a Secret that is missing means no mounted keys, not pods that
can't start.
Usage: {{ include "imageengine.appCredentialsEnv" (dict "ctx" $ "prefix" "IE_BACKEND" "env" $env) | nindent 12 }}
*/}}
{{- define "imageengine.appCredentialsEnv" -}}
{{- include "imageengine.derivedEnv" (dict "name" (printf "%s_APP_CREDENTIALS_URL" .prefix) "value" (include "imageengine.appCredentialsUrl" .ctx) "env" .env) }}
{{- if .ctx.Values.controller.appCredentialsSecret }}
{{- include "imageengine.derivedEnv" (dict "name" (printf "%s_APP_CREDENTIALS_DIR" .prefix) "value" "/etc/imageengine/app-credentials" "env" .env) }}
{{- end }}
{{- end -}}

{{- define "imageengine.appCredentialsMount" -}}
{{- if .Values.controller.appCredentialsSecret -}}
- name: app-credentials
  mountPath: /etc/imageengine/app-credentials
  readOnly: true
{{- end }}
{{- end -}}

{{- define "imageengine.appCredentialsVolume" -}}
{{- with .Values.controller.appCredentialsSecret -}}
- name: app-credentials
  secret:
    secretName: {{ . }}
    optional: true
{{- end }}
{{- end -}}

{{/* This release's NATS client address. */}}
{{- define "imageengine.natsUrl" -}}
nats://{{ include "imageengine.fullname" . }}-nats:4222
{{- end -}}

{{/* This release's Controller internal listener (health and snapshots, never the operator interfaces). */}}
{{- define "imageengine.controllerUrl" -}}
http://{{ include "imageengine.fullname" . }}-controller:8081
{{- end -}}

{{/* The topology the Controller serves: full, frontend or backend. */}}
{{- define "imageengine.topology" -}}
{{- if and .Values.frontend.enabled .Values.backendStack.enabled -}}
full
{{- else if .Values.frontend.enabled -}}
frontend
{{- else -}}
backend
{{- end -}}
{{- end -}}

{{/*
"true" or "false": edge.naturalWidthCache.enabled, true when it is not set.
An explicit false is kept.
*/}}
{{- define "imageengine.edgeWidthCacheEnabled" -}}
{{- $v := dig "naturalWidthCache" "enabled" true .Values.edge -}}
{{- if kindIs "invalid" $v }}{{ $v = true }}{{ end -}}
{{- ternary "true" "false" (eq (toString $v) "true") -}}
{{- end -}}

{{/*
A component's NATS settings: <PREFIX>_NATS_URL, _USER and _PASSWORD. The
password is the role's own key of the NATS auth Secret and nothing else from
it. Each var steps aside when the component's env defines it.
Usage: {{ include "imageengine.natsEnv" (dict "ctx" $ "prefix" "EDGE" "role" "edge" "env" $edgeEnv) | nindent 12 }}
The Processor, the origin fetcher and Varnish only send their status, so with
"optional" a missing password never keeps them from starting: without one there
is no status and nothing else changes.
*/}}
{{- define "imageengine.natsEnv" -}}
{{- include "imageengine.derivedEnv" (dict "name" (printf "%s_NATS_URL" .prefix) "value" (include "imageengine.natsUrl" .ctx) "env" .env) }}
{{- include "imageengine.derivedEnv" (dict "name" (printf "%s_NATS_USER" .prefix) "value" .role "env" .env) }}
{{- include "imageengine.secretEnv" (dict "name" (printf "%s_NATS_PASSWORD" .prefix) "secret" (include "imageengine.natsAuthSecret" .ctx) "key" .role "optional" .optional "env" .env) }}
{{- end -}}

{{/*
NATS access per role. THE ONE PLACE the roles' permissions are defined: the
NATS ConfigMap renders this, and nothing else does.

  kv:        key-value buckets the role reads (get a key, watch the bucket)
  streams:   stream -> the one subject of it the role reads with an ordered consumer
  consumers: stream -> durable pull consumers (made by the Controller) the role
             binds to, fetches from and acknowledges on
  kvWrite:   key-value buckets the role gets keys from and writes (create,
             update, delete a key), with no watch
  publish:   plain subjects the role may publish
  sendOnly:  the role may subscribe to nothing
Every other role subscribes only to its own inbox prefix, _INBOX_<role>.>, so
it cannot read another role's replies. The controller role is not listed: it
has full access, because it creates and writes every bucket and stream.
Keep this in step with imageengine-lib's ielib/configfeed/PERMISSIONS.md.
*/}}
{{- define "imageengine.natsRoles" -}}
# Only the Controller writes ie_license. In a split release, the absent
# tier's NATS user still exists but cannot read the license.
# ie_width_policy: the natural-width policy of each engine, which the
# Controller derives from the engine's apps. Granted whatever
# edge.naturalWidthCache says: an edge with the cache off just never reads it.
edge:
  kv: [ie_params, ie_waf, ie_origin, ie_width_policy{{ if .Values.frontend.enabled }}, ie_license{{ end }}]
  streams: {IE_PURGE: ie.purge.delivery}
  publish: [ie.purge.ack.delivery, "ie.status.edge.*"]
backend:
  # ie_app_credentials: the accounts of apps, with their keys encrypted.
  kv: [ie_origin, ie_origin_secrets, ie_apps, ie_sideapps, ie_app_credentials{{ if .Values.backendStack.enabled }}, ie_license{{ end }}]
  streams: {}
  # The storage events of apps (IE_APP_JOBS), the origin_stored jobs it
  # queues again for an origin missing an app's metadata (ADR 0026, decision
  # 11) and the out-of-band pre_transform jobs (ADR 0036); nothing else of
  # that stream.
  publish: ["ie.status.backend.*", "ie.app.event.>", "ie.app.job.origin_stored", "ie.app.job.pre_transform"]
  # The analysis budget, shared with the app worker: the backend reserves
  # inline analysis there. The one bucket the backend writes; it holds no
  # configuration.
  kvWrite: [ie_app_budget]
osc:
  kv: []
  streams: {IE_PURGE: ie.purge.object}
  publish: [ie.purge.ack.object, "ie.status.osc.*"]
# The app worker (docs/APPS.md): it fetches from the three durable consumers
# the Controller creates on IE_APP_JOBS and can create or change none. It
# holds its leases on out-of-band transform and derived analysis jobs (ADR
# 0036) in ie_app_leases and shares the analysis budget, ie_app_budget, with
# the backend; the Controller creates both, and neither holds configuration.
appworker:
  kv: [ie_apps, ie_sideapps, ie_app_credentials, ie_license]
  streams: {}
  consumers: {IE_APP_JOBS: [events, jobs, transforms]}
  kvWrite: [ie_app_leases, ie_app_budget]
  publish: ["ie.app.job.>", "ie.status.appworker.*"]
# These three send their status and need nothing else from NATS: no
# configuration, no keys, no purges, no JetStream, no inbox (docs/SECURITY.md).
processor: {sendOnly: true, publish: ["ie.status.processor.*"]}
fetcher: {sendOnly: true, publish: ["ie.status.fetcher.*"]}
varnish: {sendOnly: true, publish: ["ie.status.varnish.*"]}
{{- end -}}

{{/*
The NATS roles this release's NATS knows, each a key of the NATS auth Secret
that the NATS pod reads. NATS does not start without one of these passwords,
so a role is here only where its component runs: the app worker's, the
Processor's and the origin fetcher's with the backend stack, Varnish's with the
frontend. The bootstrap Job adds missing keys to the generated Secret before
NATS starts; validate-controller.yaml checks a Secret of the operator's own.
Usage: {{ range include "imageengine.natsRoleNames" . | splitList " " }}
*/}}
{{- define "imageengine.natsRoleNames" -}}
controller edge backend osc{{ if .Values.backendStack.enabled }} appworker processor fetcher{{ end }}{{ if .Values.frontend.enabled }} varnish{{ end }}
{{- end -}}

{{/*
The first Controller that works with this chart. Raise it when the edge or the
backend needs something from the Controller that an earlier one doesn't give, or
when natsRoleNames has a new role. Before 1.7.0 there is no license, so the edge
and the backend deliver no images. Before 1.5.0 the generated Secret has no
password for every role, and NATS does not start.
*/}}
{{- define "imageengine.minimumController" -}}
1.7.0
{{- end -}}

{{/*
The Services of this release, which the origin fetcher never takes for an origin
(IE_ORIGINFETCHER_INTERNAL_SERVICES), on every port. A list in fetcher.env is
added. A Service that is new in the chart belongs here, too;
scripts/check-render.py compares them.
Usage: {{ include "imageengine.internalServices" . }}
*/}}
{{- define "imageengine.internalServices" -}}
{{- $full := include "imageengine.fullname" . -}}
{{- $tiers := list "backend" "backend-direct" "processor" "fetcher" "osc" "osc-headless" "nats" "nats-headless" "controller" -}}
{{- if .Values.frontend.enabled -}}
{{- $tiers = concat $tiers (list "edge" "varnish" "varnish-headless") -}}
{{- end -}}
{{- $services := list -}}
{{- range $tiers }}{{ $services = append $services (printf "%s-%s" $full .) }}{{ end -}}
{{- with get (default (dict) .Values.fetcher.env) "IE_ORIGINFETCHER_INTERNAL_SERVICES" -}}
{{- $services = append $services (toString .) -}}
{{- end -}}
{{- join "," $services -}}
{{- end -}}

{{/*
The JetStream API subjects that reading needs, expanded from natsRoles. They
are the lists of imageengine-lib's ielib/configfeed/PERMISSIONS.md, which the
library's integration tests prove against a real server. A key-value bucket
<b> is the stream KV_<b>: getting a key is a direct get; watching it is an
ordered push consumer (create and delete it, answer its flow control). A
stream subject is read with an ordered consumer whose filter is that subject,
which the consumer-create subject carries, so the role cannot open a consumer
on the stream's other subjects.
*/}}
{{- define "imageengine.natsAuthorization" -}}
{{- $roles := include "imageengine.natsRoles" . | fromYaml -}}
authorization {
  users: [
    # Full access: the Controller creates and writes every bucket and stream.
    {user: controller, password: $NATS_PASSWORD_CONTROLLER, permissions: {
      publish: ">"
      subscribe: ">"
    }}
{{- range $role := without (include "imageengine.natsRoleNames" . | splitList " ") "controller" }}
{{- $r := get $roles $role }}
{{- $pub := list }}
{{- range $b := $r.kv }}
{{- $s := printf "KV_%s" $b }}
{{- $pub = concat $pub (list (printf "$JS.API.STREAM.INFO.%s" $s) (printf "$JS.API.CONSUMER.CREATE.%s.>" $s) (printf "$JS.API.CONSUMER.DELETE.%s.*" $s) (printf "$JS.API.DIRECT.GET.%s.>" $s) (printf "$JS.FC.%s.>" $s)) }}
{{- end }}
{{- range $s, $subject := $r.streams }}
{{- $pub = concat $pub (list (printf "$JS.API.STREAM.INFO.%s" $s) (printf "$JS.API.CONSUMER.CREATE.%s.*.%s" $s $subject) (printf "$JS.API.CONSUMER.MSG.NEXT.%s.*" $s) (printf "$JS.API.CONSUMER.DELETE.%s.*" $s)) }}
{{- end }}
{{- /* A durable consumer: bind to it (info), fetch, and acknowledge (ack,
       nak with a delay, in progress, term), each on that consumer only. */ -}}
{{- range $s, $names := (default (dict) $r.consumers) }}
{{- range $c := $names }}{{ $pub = append $pub (printf "$JS.API.CONSUMER.INFO.%s.%s" $s $c) }}{{ end }}
{{- range $c := $names }}{{ $pub = append $pub (printf "$JS.API.CONSUMER.MSG.NEXT.%s.%s" $s $c) }}{{ end }}
{{- range $c := $names }}{{ $pub = append $pub (printf "$JS.ACK.%s.%s.>" $s $c) }}{{ end }}
{{- end }}
{{- /* A bucket the role writes: look it up, get a key, and put or delete a
       key by publishing on $KV.<b>.<key>. No watch, and no subscription to
       $KV.<b>.>. */ -}}
{{- range $b := (default (list) $r.kvWrite) }}
{{- $pub = concat $pub (list (printf "$JS.API.STREAM.INFO.KV_%s" $b) (printf "$JS.API.DIRECT.GET.KV_%s.>" $b) (printf "$KV.%s.>" $b)) }}
{{- end }}
{{- $pub = concat $pub $r.publish }}
    {user: {{ $role }}, password: $NATS_PASSWORD_{{ upper $role }}, permissions: {
      publish: {allow: [
{{- range $i, $p := $pub }}{{ if $i }},{{ end }}
        {{ $p | quote }}
{{- end }}
      ]}
      {{- if $r.sendOnly }}
      subscribe: {deny: [">"]}
      {{- else }}
      subscribe: {allow: [{{ printf "_INBOX_%s.>" $role | quote }}]}
      {{- end }}
    }}
{{- end }}
  ]
}
{{- end -}}

{{/*
JetStream file-store limit: 80% of the NATS volume, leaving the rest for
NATS's own files and compaction.
*/}}
{{- define "imageengine.natsMaxFileStore" -}}
{{- $bytes := include "imageengine.memoryBytes" (include "imageengine.natsVolumeSize" $) -}}
{{- if not $bytes -}}
{{- fail (printf "\n\nImageEngine: nats.persistence.size (%v) is not a size this chart can read; use a Kubernetes quantity such as 2Gi." (include "imageengine.natsVolumeSize" $)) -}}
{{- end -}}
{{- printf "%.0f" (mulf (float64 $bytes) 0.8) -}}
{{- end -}}

{{/*
Size limit of the purge stream (IE_CONTROLLER_PURGE_MAX_BYTES): half of the
NATS volume. NATS reserves it in the JetStream file store, so it is always
less than imageengine.natsMaxFileStore, and what is left holds the
configuration. Beyond the limit the Controller's stream discards the oldest
purges, so a flood of purges cannot fill the store.
*/}}
{{- define "imageengine.purgeMaxBytes" -}}
{{- $bytes := include "imageengine.memoryBytes" (include "imageengine.natsVolumeSize" $) -}}
{{- if not $bytes -}}
{{- fail (printf "\n\nImageEngine: nats.persistence.size (%v) is not a size this chart can read; use a Kubernetes quantity such as 2Gi." (include "imageengine.natsVolumeSize" $)) -}}
{{- end -}}
{{- printf "%.0f" (mulf (float64 $bytes) 0.5) -}}
{{- end -}}

{{/*
Size limit of the app job stream IE_APP_JOBS (IE_CONTROLLER_APP_JOBS_MAX_BYTES,
docs/APPS.md): 64 MiB, the Controller's default, unless controller.env sets a
number of bytes. The Controller creates the stream only where a backend runs.
Unlike the purge stream it refuses new messages when full and discards
nothing, so it does not grow with the volume.
*/}}
{{- define "imageengine.appJobsMaxBytes" -}}
{{- include "imageengine.envBytes" (dict "env" .Values.controller.env "name" "IE_CONTROLLER_APP_JOBS_MAX_BYTES" "default" "67108864") -}}
{{- end -}}

{{/*
A byte count from a component's env map: the value of .name when it is a
plain number, .default when the key is absent, and "" when it is set some
other way (from a Secret, or not a number), so a check that uses it is skipped.
Usage: {{ include "imageengine.envBytes" (dict "env" .Values.controller.env "name" "IE_CONTROLLER_PURGE_MAX_BYTES" "default" "1073741824") }}
*/}}
{{- define "imageengine.envBytes" -}}
{{- $env := default (dict) .env -}}
{{- if not (hasKey $env .name) -}}
{{- .default -}}
{{- else -}}
{{- $v := get $env .name -}}
{{- if or (kindIs "float64" $v) (kindIs "int" $v) (kindIs "int64" $v) -}}
{{- printf "%.0f" (float64 $v) -}}
{{- else if regexMatch "^[0-9]+$" (toString $v) -}}
{{- toString $v -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
A Go duration ("15m", "900s", "1h30m", "1.5h", "250ms", "0") in seconds, or
"" when it is not one this parses (a plain number has no unit and is not a
duration). Used only to check values.
Usage: {{ include "imageengine.durationSeconds" "15m" }}
*/}}
{{- define "imageengine.durationSeconds" -}}
{{- $d := toString . | trim -}}
{{- $unit := "(ns|us|µs|ms|s|m|h)" -}}
{{- if eq $d "0" -}}
0
{{- else if regexMatch (printf "^([0-9]+(\\.[0-9]+)?%s)+$" $unit) $d -}}
{{- $scale := dict "ns" 1e-9 "us" 1e-6 "µs" 1e-6 "ms" 1e-3 "s" 1.0 "m" 60.0 "h" 3600.0 -}}
{{- $total := 0.0 -}}
{{- range regexFindAll (printf "[0-9]+(\\.[0-9]+)?%s" $unit) $d -1 -}}
{{- $num := regexFind "^[0-9]+(\\.[0-9]+)?" . -}}
{{- $total = addf $total (mulf (float64 $num) (get $scale (trimPrefix $num .))) -}}
{{- end -}}
{{- printf "%g" $total -}}
{{- end -}}
{{- end -}}

{{/* This release's Processor, as the backend and the app worker call it. */}}
{{- define "imageengine.processorUrl" -}}
http://{{ include "imageengine.fullname" . }}-processor:80
{{- end -}}

{{/*
A pod's tolerations: those of the provider preset, then the component's own.
Usage: {{- with include "imageengine.tolerations" (dict "ctx" . "own" .Values.nats.tolerations) }}
*/}}
{{- define "imageengine.tolerations" -}}
{{- $v := .ctx.Values -}}
{{- $all := .own | default list -}}
{{- if and $v.provider (hasKey $v.providerPresets $v.provider) -}}
{{- $all = concat ((index $v.providerPresets $v.provider).tolerations | default list) $all | uniq -}}
{{- end -}}
{{- if $all }}{{ toYaml $all }}{{ end -}}
{{- end -}}

{{/*
The size of a NATS volume: nats.persistence.size when set, else the provider
preset's natsVolumeSize, else 2Gi.
Usage: {{ include "imageengine.natsVolumeSize" . }}
*/}}
{{- define "imageengine.natsVolumeSize" -}}
{{- $v := .Values -}}
{{- $preset := dict -}}
{{- if and $v.provider (hasKey $v.providerPresets $v.provider) -}}
{{- $preset = index $v.providerPresets $v.provider | default dict -}}
{{- end -}}
{{- $v.nats.persistence.size | default $preset.natsVolumeSize | default "2Gi" -}}
{{- end -}}
