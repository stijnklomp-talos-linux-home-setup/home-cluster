{{/*
The pinned buildkitd image, used by both the Deployment and the admission
policy (the policy rejects any other image in the namespace).
*/}}
{{- define "buildkit.image" -}}
{{- printf "%s:%s@%s" .Values.image.repository .Values.image.tag .Values.image.digest -}}
{{- end -}}

{{/*
Builders to render: registry tenants with buildkit.enabled. `tenants` is
layered in by helmfile from tenant-platform/values/tenants.yaml.
*/}}
{{- define "buildkit.enabledTenants" -}}
{{- range $tenant := (.Values.tenants | default list) -}}
{{- $buildkit := $tenant.buildkit | default dict -}}
{{- if $buildkit.enabled -}}
{{- printf "%s\n" $tenant.namespace -}}
{{- end -}}
{{- end -}}
{{- end -}}
