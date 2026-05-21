{{/* 通用名字 */}}
{{- define "atlas-cicd.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "atlas-cicd.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "atlas-cicd.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "atlas-cicd.labels" -}}
app.kubernetes.io/name: {{ include "atlas-cicd.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- if .Values.featureName }}
atlas.cicd/feature: {{ .Values.featureName | quote }}
{{- end }}
{{- end -}}

{{- define "atlas-cicd.selectorLabels" -}}
app.kubernetes.io/name: {{ include "atlas-cicd.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
