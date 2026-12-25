{{/*
Mail domains: mail.domain + extraDomains (if set).
*/}}
{{- define "yarilo-postfix.mailDomains" -}}
{{- if .Values.mail.extraDomains -}}
{{ .Values.mail.domain }} {{ .Values.mail.extraDomains }}
{{- else -}}
{{ .Values.mail.domain }}
{{- end -}}
{{- end -}}

{{/*
The user database: the driver, and the MySQL env vars from the secret.
The MYSQL_* names serve both drivers.
*/}}
{{- define "yarilo-postfix.mysqlEnv" -}}
{{- $driver := .db.driver | default "mysql" }}
{{- if not (has $driver (list "mysql" "pgsql")) }}
{{- fail (printf "db.driver %q: want mysql or pgsql" $driver) }}
{{- end }}
- name: DB_DRIVER
  value: {{ $driver | quote }}
- name: MYSQL_HOST
  value: {{ .mysql.host | quote }}
{{- if .mysql.secretName }}
- name: MYSQL_USER
  valueFrom:
    secretKeyRef:
      name: {{ .mysql.secretName }}
      key: MYSQL_USER
- name: MYSQL_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ .mysql.secretName }}
      key: MYSQL_PASSWORD
- name: MYSQL_DBNAME
  valueFrom:
    secretKeyRef:
      name: {{ .mysql.secretName }}
      key: MYSQL_DATABASE
{{- end }}
{{- end -}}

{{/*
TLS volume mount — no-op when secretName is empty.
*/}}
{{- define "yarilo-postfix.tlsMount" -}}
{{- if . -}}
- name: tls
  mountPath: /etc/postfix/tls
  readOnly: true
{{- end -}}
{{- end -}}

{{/*
TLS volume — no-op when secretName is empty.
*/}}
{{- define "yarilo-postfix.tlsVolume" -}}
{{- if . -}}
- name: tls
  secret:
    secretName: {{ . }}
    defaultMode: 0440
{{- end -}}
{{- end -}}

{{/*
The DKIM signing milter both relays add: dkim-milter at dkimMilter.addr.
*/}}
{{- define "yarilo-postfix.dkimSigner" -}}
{{- .Values.dkimMilter.addr -}}
{{- end }}

{{/*
relay-fwd's signer: fwd.dkimMilter.addr (the release that signs forwarded
mail with the forwarder's domain), else the one both relays share.
*/}}
{{- define "yarilo-postfix.fwdDkimSigner" -}}
{{- if .Values.fwd.dkimMilter.addr -}}
{{- .Values.fwd.dkimMilter.addr -}}
{{- else -}}
{{- include "yarilo-postfix.dkimSigner" . -}}
{{- end -}}
{{- end }}

{{/*
relay-fwd-out's signer: fwdOut.dkimMilter.addr.
*/}}
{{- define "yarilo-postfix.fwdOutDkimSigner" -}}
{{- .Values.fwdOut.dkimMilter.addr -}}
{{- end }}

{{/*
NetworkPolicy peers for one port: each needs a non-empty podSelector, so a
slip in values never opens the port to every pod of a namespace.
Call with (list "<values key>" <peers>).
*/}}
{{- define "yarilo-postfix.peers" -}}
{{- $key := index . 0 -}}
{{- $peers := index . 1 -}}
{{- if not $peers -}}
{{- fail (printf "%s is empty: name the pods that dial this port" $key) -}}
{{- end -}}
{{- range $peers -}}
{{- if not .podSelector -}}
{{- fail (printf "%s: every peer needs a non-empty podSelector" $key) -}}
{{- end }}
- podSelector:
    {{- toYaml .podSelector | nindent 4 }}
  {{- with .namespaceSelector }}
  namespaceSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
{{- end }}
