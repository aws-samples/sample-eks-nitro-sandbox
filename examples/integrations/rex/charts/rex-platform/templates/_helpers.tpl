{{/* The gateway's name: its Gateway, and the Deployment, Service and ServiceAccount the controller makes, all take it. */}}
{{- define "rex.gateway" -}}rex-gateway{{- end -}}

{{/* Every object carries Helm's managed-by and the blueprint's mark. The scripts check the mark (part-of) and the release. */}}
{{- define "rex.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: rex
{{- end -}}

{{/* The search proxy's name: its Gateway, and the Deployment, Service and ServiceAccount the controller makes, all take it. */}}
{{- define "rex.search" -}}rex-search{{- end -}}
