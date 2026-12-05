{{- define "checks.labels" -}}
app.kubernetes.io/part-of: local-k8s-platform
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "checks.exporterLabels" -}}
app.kubernetes.io/name: blackbox-exporter
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
