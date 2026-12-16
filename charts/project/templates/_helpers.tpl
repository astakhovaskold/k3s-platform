{{- define "project.name" -}}
{{- default .Release.Name .Values.projectName | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "project.secretsMode" -}}
{{- if .Values.secrets.mode -}}
{{- .Values.secrets.mode -}}
{{- else if .Values.infisical.enabled -}}
external-secrets
{{- else -}}
none
{{- end -}}
{{- end -}}

{{- define "project.secretStoreName" -}}
{{- if .Values.infisical.storeName -}}
{{- .Values.infisical.storeName -}}
{{- else if .Values.infisical.projectSlug -}}
{{- printf "infisical-%s" (include "project.name" .) | trunc 63 | trimSuffix "-" -}}
{{- else -}}
infisical-platform
{{- end -}}
{{- end -}}

{{- define "project.postgresName" -}}
{{- default (printf "%s-db" (include "project.name" .)) .Values.postgres.name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "project.labels" -}}
app.kubernetes.io/part-of: {{ include "project.name" . | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | quote }}
{{- end -}}
