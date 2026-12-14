{{/*
Labels put on every object of the release.
*/}}
{{- define "devops-task.labels" -}}
{{ include "devops-task.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/part-of: devops-task
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{/*
Labels that select the pods. A Deployment's selector cannot be changed after
the first install, so nothing that varies between releases belongs here.
*/}}
{{- define "devops-task.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
