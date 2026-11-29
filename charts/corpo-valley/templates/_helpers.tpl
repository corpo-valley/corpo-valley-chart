{{/*
  ----------------------------------------------------------------------------
  Corpo Valley helpers.

  Calling convention: every helper takes the root context as the FIRST argument
  so it works correctly inside `range` and nested scopes. Example:

    namespace: {{ include "cv.ns" (list $ "ory") }}
    host:      {{ include "cv.host" (list $ "portal") }}
    image:     {{ include "cv.image" (list $ "portal") }}
    svc:       {{ include "cv.svc" (list $ "ory-kratos-public" "ory") }}

  Keeping the convention strict makes the templates grep-able and avoids the
  classic "works at top level, breaks in range" Helm trap.
  ----------------------------------------------------------------------------
*/}}

{{/* Full namespace from prefix + logical name. */}}
{{- define "cv.ns" -}}
{{- $root := index . 0 -}}
{{- $name := index . 1 -}}
{{- printf "%s%s" $root.Values.namespacePrefix $name -}}
{{- end -}}

{{/* Public host. Resolves to the explicit hosts.<name> override if set,
     otherwise to <name>.<domain>. */}}
{{- define "cv.host" -}}
{{- $root := index . 0 -}}
{{- $name := index . 1 -}}
{{- $override := index $root.Values.hosts $name | default "" -}}
{{- if $override -}}
{{- $override -}}
{{- else -}}
{{- printf "%s.%s" $name $root.Values.domain -}}
{{- end -}}
{{- end -}}

{{/* Wildcard host for the projects subdomain (used by Cloudflare DNS + VAPs).
     Defaults to "*.projects.<domain>", overridable via hosts.projectsWildcard. */}}
{{- define "cv.projectsWildcard" -}}
{{- $root := . -}}
{{- $override := $root.Values.hosts.projectsWildcard | default "" -}}
{{- if $override -}}
{{- $override -}}
{{- else -}}
{{- printf "*.projects.%s" $root.Values.domain -}}
{{- end -}}
{{- end -}}

{{/* The host pattern that VAP CEL expressions match against project Ingresses.
     This is the projectsWildcard with "*" replaced by the namespace match,
     used inside string concatenation in CEL. */}}
{{- define "cv.projectsHostSuffix" -}}
{{- $root := . -}}
{{- $w := include "cv.projectsWildcard" $root -}}
{{- trimPrefix "*." $w -}}
{{- end -}}

{{/* Cookie / CORS allowed-origin wildcard. */}}
{{- define "cv.corsWildcard" -}}
{{- $root := . -}}
{{- printf "https://*.%s" $root.Values.domain -}}
{{- end -}}

{{/* Image ref for a platform component.
     <image.registry>/<image.prefix><name>:<tag>
     Default registry produces ghcr.io/corpo-valley/corpo-valley-<name>:<tag>.
     Tag resolves to image.tags.<name> if set, else image.defaultTag. */}}
{{- define "cv.image" -}}
{{- $root := index . 0 -}}
{{- $name := index . 1 -}}
{{- $tag := index $root.Values.image.tags $name | default $root.Values.image.defaultTag -}}
{{- printf "%s/%s%s:%s" $root.Values.image.registry $root.Values.image.prefix $name $tag -}}
{{- end -}}

{{/* In-cluster service FQDN: <svc>.<ns>.svc.cluster.local */}}
{{- define "cv.svc" -}}
{{- $root := index . 0 -}}
{{- $svc := index . 1 -}}
{{- $nsLogical := index . 2 -}}
{{- printf "%s.%s%s.svc.cluster.local" $svc $root.Values.namespacePrefix $nsLogical -}}
{{- end -}}

{{/* Common labels applied to every chart-managed resource. */}}
{{- define "cv.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: corpo-valley-platform
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
{{- end -}}

{{/*
Ingress annotation refusing Brotli-encoded request bodies at the edge (415),
defence in depth for CVE-2026-111497. Empty unless ingress.rejectBrotliRequestBodies.
Usage: {{- include "cv.ingressBrotliReject" $ | nindent 4 }}
*/}}
{{- define "cv.ingressBrotliReject" -}}
{{- if .Values.ingress.rejectBrotliRequestBodies -}}
nginx.ingress.kubernetes.io/configuration-snippet: |
  if ($http_content_encoding ~* "br") { return 415; }
{{- end -}}
{{- end -}}

{{/*
  ----------------------------------------------------------------------------
  "Project namespace", as CEL. ONE definition, shared by every admission policy
  that fences a writer to project namespaces: the projects ArgoCD controller
  (61) and the portal ServiceAccount (64). Change it here, never in a policy.

  A project namespace
    - carries corpo-valley.com/tenant=true on the LIVE namespace object (the
      label the portal stamps when it seals a namespace; TENANT_NS_LABELS in the
      portal's services/k8s.ts), and
    - does not have a reserved name.
  ----------------------------------------------------------------------------
*/}}

{{/* CEL: is the namespace NAME reserved (never a project namespace)?
     The <namespacePrefix>* family, kube-*, the fixed platform names, the
     ingress controller namespace, and cluster.reservedNamespaces.
     Usage: {{ include "cv.cel.reservedNamespace" (list $ "request.namespace") }}
     The second argument is the CEL expression that yields the name. */}}
{{- define "cv.cel.reservedNamespace" -}}
{{- $root := index . 0 -}}
{{- $x := index . 1 -}}
{{- $fixed := list "default" "argocd" "ingress-nginx" "ingress-controller" "ingress" ($root.Values.cluster.ingressNamespace | default "ingress") -}}
{{- $names := concat $fixed ($root.Values.cluster.reservedNamespaces | default list) | uniq -}}
({{ $x }} == '' || {{ $x }}.startsWith('{{ $root.Values.namespacePrefix }}') || {{ $x }}.startsWith('kube-') || {{ $x }} in ['{{ join "','" $names }}'])
{{- end -}}

{{/* CEL: does this Namespace object carry the tenant label? Null-safe.
     Usage: {{ include "cv.cel.tenantLabelled" "namespaceObject" }}
     The argument is the CEL expression that yields the Namespace (or null). */}}
{{- define "cv.cel.tenantLabelled" -}}
({{ . }} != null && has({{ . }}.metadata.labels) && 'corpo-valley.com/tenant' in {{ . }}.metadata.labels && {{ . }}.metadata.labels['corpo-valley.com/tenant'] == 'true')
{{- end -}}

{{/* CEL: is the namespace of this (namespaced) request a project namespace?
     Usage: {{ include "cv.cel.projectNamespace" $ }} */}}
{{- define "cv.cel.projectNamespace" -}}
({{ include "cv.cel.tenantLabelled" "namespaceObject" }} && !{{ include "cv.cel.reservedNamespace" (list . "request.namespace") }})
{{- end -}}

{{/* Whether the current role renders the platform tier (Ory/portal/gitea/etc.) */}}
{{- define "cv.role.platform" -}}
{{- $r := .Values.role -}}
{{- if or (eq $r "all-in-one") (eq $r "platform") -}}true{{- end -}}
{{- end -}}

{{/*
  Whether the chart runs the in-cluster Cloudflare tunnel: platform tier and
  cloudflare.enabled not false. An absent key counts as enabled, so
  `helm upgrade --reuse-values` from a release older than the switch keeps
  its tunnel.
*/}}
{{- define "cv.cloudflare.enabled" -}}
{{- if and (include "cv.role.platform" .) (ne (toString .Values.cloudflare.enabled) "false") -}}true{{- end -}}
{{- end -}}

{{/* Whether the current role renders the tenants tier (per-project VAPs etc.) */}}
{{- define "cv.role.tenants" -}}
{{- $r := .Values.role -}}
{{- if or (eq $r "all-in-one") (eq $r "tenants") -}}true{{- end -}}
{{- end -}}

{{/*
  Admission bounds for ONE per-project stateful capability (Postgres, Garage, …).
  Both per-capability VAPs were ~90% identical; this is the single source so a
  new capability is one call, not a copied 60-line file. Caller passes a dict:
    ctx          – the root context ($)
    name         – capability name == the corpo-valley.com/managed label value
                   (also the VAP name suffix); title-cased in messages.
    image        – the single pinned image the StatefulSet's container must use.
    maxPerVolume – the per-PVC storage ceiling (tenant.storage.maxPerVolume).
  Emits the ValidatingAdmissionPolicy + binding. Fires only on StatefulSets the
  projects-argocd controller creates that carry the managed=<name> label.
*/}}
{{- define "cv.capabilityBounds" -}}
{{- $ctx := .ctx -}}
{{- $name := .name -}}
{{- $image := .image -}}
{{- $maxPerVolume := .maxPerVolume -}}
{{- $display := title $name -}}
{{- $projectsArgocdNs := include "cv.ns" (list $ctx $ctx.Values.argocd.projectsArgocd.nsLogical) -}}
{{- $controllerSa := printf "system:serviceaccount:%s:argocd-application-controller" $projectsArgocdNs -}}
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: cv-projects-{{ $name }}-bounds
  labels:
    {{- include "cv.labels" $ctx | nindent 4 }}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["statefulsets"]
  matchConditions:
    - name: only-projects-argocd-controller
      expression: "request.userInfo.username == '{{ $controllerSa }}'"
    - name: only-managed-{{ $name }}
      expression: "has(object.metadata.labels) && 'corpo-valley.com/managed' in object.metadata.labels && object.metadata.labels['corpo-valley.com/managed'] == '{{ $name }}'"
  validations:
    - expression: "has(object.spec.replicas) && object.spec.replicas == 1"
      message: "Project-managed {{ $display }} must have replicas: 1 (HA not supported on this tier)."
    - expression: "object.spec.template.spec.containers.size() == 1"
      message: "Project-managed {{ $display }} pod must have exactly one container (no sidecars on this tier)."
    - expression: "object.spec.template.spec.containers.all(c, c.image == '{{ $image }}')"
      message: "Project-managed {{ $display }} image must be {{ $image }} (image pinning gate)."
    - expression: "object.spec.template.spec.containers.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || c.securityContext.privileged == false)"
      message: "Project-managed {{ $display }} containers must not be privileged."
    - expression: "object.spec.template.spec.containers.all(c, !has(c.securityContext) || !has(c.securityContext.allowPrivilegeEscalation) || c.securityContext.allowPrivilegeEscalation == false)"
      message: "Project-managed {{ $display }} containers must not allowPrivilegeEscalation."
    - expression: "has(object.spec.template.spec.securityContext) && has(object.spec.template.spec.securityContext.runAsNonRoot) && object.spec.template.spec.securityContext.runAsNonRoot == true"
      message: "Project-managed {{ $display }} must set pod securityContext.runAsNonRoot=true."
    - expression: "object.spec.template.spec.containers.all(c, has(c.securityContext) && has(c.securityContext.capabilities) && has(c.securityContext.capabilities.drop) && c.securityContext.capabilities.drop.exists(d, d == 'ALL'))"
      message: "Project-managed {{ $display }} containers must drop ALL capabilities."
    - expression: "!has(object.spec.template.spec.hostNetwork) || object.spec.template.spec.hostNetwork == false"
      message: "Project-managed {{ $display }} must not use hostNetwork."
    - expression: "!has(object.spec.template.spec.hostPID) || object.spec.template.spec.hostPID == false"
      message: "Project-managed {{ $display }} must not use hostPID."
    - expression: "!has(object.spec.template.spec.hostIPC) || object.spec.template.spec.hostIPC == false"
      message: "Project-managed {{ $display }} must not use hostIPC."
    - expression: "!has(object.spec.template.spec.volumes) || object.spec.template.spec.volumes.all(v, !has(v.hostPath))"
      message: "Project-managed {{ $display }} must not mount hostPath volumes."
    - expression: "object.spec.volumeClaimTemplates.all(t, !quantity(t.spec.resources.requests.storage).isGreaterThan(quantity('{{ $maxPerVolume }}')))"
      message: "Project-managed {{ $display }} storage must be <= {{ $maxPerVolume }} (per-volume cap)."
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: cv-projects-{{ $name }}-bounds
  labels:
    {{- include "cv.labels" $ctx | nindent 4 }}
spec:
  policyName: cv-projects-{{ $name }}-bounds
  validationActions: [Deny]
{{- end -}}
