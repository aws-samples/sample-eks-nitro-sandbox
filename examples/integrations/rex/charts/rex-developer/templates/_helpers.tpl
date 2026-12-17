{{/*
The home directory of the image's user. It must equal HOME in image/Dockerfile;
scripts/check-chart-constants.sh fails when the two differ.
*/}}
{{- define "rex.home" -}}/home/rex{{- end -}}

{{/* Cross-field rules the schema cannot express. */}}
{{- define "rex.validate" -}}
{{- /* The release is named after the developer, so another developer's or the platform's release cannot be replaced. helm lint has no real release, so it is not checked there. */ -}}
{{- if and (or .Release.IsInstall .Release.IsUpgrade) (ne .Release.Name .Values.name) -}}
{{- fail (printf "the release must be named after the developer: release %q, values.name %q" .Release.Name .Values.name) -}}
{{- end -}}
{{- if not .Values.disk.storageClass -}}{{- fail "disk.storageClass is required: the EBS CSI StorageClass for /cache and /var/lib/docker (scripts/setup.sh chooses it)" -}}{{- end -}}
{{- if .Values.expose.enabled -}}
{{- if not .Values.expose.sourceRanges -}}{{- fail "expose.enabled=true needs expose.sourceRanges, such as [203.0.113.10/32]" -}}{{- end -}}
{{- if not .Values.expose.domain -}}{{- fail "expose.enabled=true needs expose.domain, a zone external-dns manages" -}}{{- end -}}
{{- range .Values.expose.sourceRanges -}}
{{- if eq . "0.0.0.0/32" -}}{{- fail "expose.sourceRanges: 0.0.0.0/32 is not an address" -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Every object carries Helm's managed-by and the blueprint's mark. The scripts check the mark (part-of) and the release. */}}
{{- define "rex.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: rex
rex/developer: {{ .Values.name }}
{{- end -}}

{{/* rex.annotations: the maps of a list merged in order, a later map replacing an earlier one key by key
(an empty string included), written as YAML. Call: include "rex.annotations" (list $defaults $values). */}}
{{- define "rex.annotations" -}}
{{- $m := dict -}}
{{- range . }}{{ range $k, $v := . }}{{ $_ := set $m $k $v }}{{ end }}{{ end -}}
{{ toYaml $m }}
{{- end -}}
