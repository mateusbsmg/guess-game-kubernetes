{{- define "guess-game.name" -}}
guess-game
{{- end -}}

{{- define "guess-game.labels" -}}
app.kubernetes.io/name: {{ include "guess-game.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
