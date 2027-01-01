{{/*
Helpers of the global Controller chart. Most are copies of the
imageengine-kube chart's helpers of the same name (charts/imageengine-kube/
templates/_helpers.tpl), kept identical so that a difference between the two
charts stands out in review. See README.md, "Why the templates are copied".
*/}}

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
(identity.environment, imageengine.emitterServer, objectStorageCache.storagePath)
resolved at template time — the correct replacement for the values.yaml YAML
anchors that used to freeze these. Skipped when the component's own env map
already defines the key, so an explicit per-component override still wins with no
duplicate key.
Usage: {{ include "imageengine.derivedEnv" (dict "name" "IE_CONTROLLER_EMITTER_SERVER" "value" $.Values.imageengine.emitterServer "env" $.Values.controller.env) | nindent 12 }}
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
Usage: {{ include "imageengine.secretEnv" (dict "name" "IE_CONTROLLER_API_KEY" "secret" "ie-kube-api-key" "key" "KEY" "env" $.Values.controller.env) | nindent 12 }}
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

{{/* The Secret holding the origin-credential encryption keys: generated, or controller.existingSecrets.credentialKeys. */}}
{{- define "imageengine.credentialKeysSecret" -}}
{{- (dig "existingSecrets" "credentialKeys" "" .Values.controller) | default (printf "%s-credential-keys" (include "imageengine.fullname" .)) -}}
{{- end -}}

{{/* This release's NATS client address. */}}
{{- define "imageengine.natsUrl" -}}
nats://{{ include "imageengine.fullname" . }}-nats:4222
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
The global Controller's NATS has one user: the Controller, with full access.
No component connects to it. Routes (nats.replicas: 3) authenticate with the
same password, as in the imageengine-kube chart.
*/}}
{{- define "imageengine.natsAuthorization" -}}
authorization {
  users: [
    {user: controller, password: $NATS_PASSWORD_CONTROLLER, permissions: {
      publish: ">"
      subscribe: ">"
    }}
  ]
}
{{- end -}}

{{/* The TLS Secret of the link listener: link.tls.secretName, or "<fullname>-link-tls". */}}
{{- define "imageengine.linkTlsSecret" -}}
{{- (dig "tls" "secretName" "" .Values.link) | default (printf "%s-link-tls" (include "imageengine.fullname" .)) -}}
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
