# corpo-valley Helm chart

Helm chart for the Corpo Valley platform — a single-tenant monorepo platform
that abstracts code + infra so non-technical users can drive Claude Code
safely. The application source and per-component Dockerfiles live in
[corpo-valley/corpo-valley-main](https://github.com/corpo-valley/corpo-valley-main);
images publish to `ghcr.io/corpo-valley/corpo-valley-*` (public). This chart
packages the platform's Kubernetes manifests so a fresh cluster can be
brought up with a single `helm install` and a value file.

The chart renders 90+ resources: the Ory stack (Postgres, Kratos, Hydra, Keto,
Oathkeeper), the portal + MCP gateway, Gitea + Actions runner, cv-registry, the
Cloudflare tunnel, the per-project AppProject + ValidatingAdmissionPolicies,
and the platform NetworkPolicies.

## Status

Phase 1. The chart targets `role: all-in-one` — one cluster, one platform
instance. `role: platform` / `role: tenants` are scaffolded for a future
platform/tenants cluster split but are not fully wired yet.

## Install — from a deployed cluster to a running Corpo Valley

Start point: a working Kubernetes cluster (any distro; microk8s and k3s are
the tested ones) with a default-able RWO storage class, plus on your
workstation: `kubectl`, `helm`, `kubeseal`, `cloudflared`, `jq`, `openssl`.
You also need a domain on Cloudflare (traffic ingresses via a Cloudflare
tunnel) and SMTP credentials for account-recovery email.

The order of the steps matters: the chart creates every namespace it uses,
so anything that lives in one of those namespaces (the secrets, the projects
ArgoCD) is applied after `helm install`, not before.

### 1. Cluster prereqs (one-time)

The chart deploys only Corpo Valley itself; these three things must exist
first:

```bash
# sealed-secrets controller (kube-system)
kubectl apply -f https://github.com/bitnami-labs/sealed-secrets/releases/download/v0.27.1/controller.yaml
kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=120s

# !! Back up the sealing master key NOW — without it your sealed secrets are
# !! unrecoverable on a rebuilt cluster. Store it encrypted, never in plain git.
kubectl get secrets -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o yaml > sealed-secrets-master.local.yaml

# nginx ingress controller, in namespace `ingress`.
# fullnameOverride=ingress makes the Service `ingress-controller`, which is
# where the chart's cloudflared config sends all tunnel traffic.
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress --create-namespace --set fullnameOverride=ingress \
  --set controller.kind=Deployment --set controller.replicaCount=2

# ArgoCD CRDs. The chart creates an AppProject, so the CRDs must exist before
# `helm install`. Only the CRDs here: ArgoCD itself goes into a namespace the
# chart creates (step 5). Server-side apply, because the ApplicationSet CRD is
# too large for a client-side apply. Skip this if the cluster already runs an
# ArgoCD (the CRDs are cluster-wide and shared).
for crd in application appproject applicationset; do
  kubectl apply --server-side \
    -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.3/manifests/crds/${crd}-crd.yaml
done
```

Do **not** create the `cv-*` namespaces yourself, `cv-projects-argocd`
included: the chart declares them, and Helm refuses to install over a
namespace it does not own.

### 2. Cloudflare tunnel + DNS

```bash
cloudflared tunnel login
cloudflared tunnel create corpo-valley   # note the UUID; keeps credentials.json
cloudflared tunnel route dns corpo-valley '*.example.com'
cloudflared tunnel route dns corpo-valley '*.projects.example.com'
```

Those two wildcards cover everything the platform serves: `portal.`, `auth.`,
`oauth.`, `gitea.`, `mcp.` and the per-project `<name>.projects.` hosts. The
chart runs cloudflared in-cluster; you only supply the tunnel UUID (values)
and `credentials.json` (secret, next step).

**No tunnel in this cluster?** If traffic reaches the cluster through an edge
you run elsewhere (a shared tunnel, a load balancer), skip this step, set
`cloudflare.enabled: false` in your values, and leave `--cloudflare-credentials`
and `cloudflare.tunnelId` out of the next two steps. The chart then renders no
cloudflared namespace or Deployment. Your edge must send `*.example.com` and
`*.projects.example.com` to the ingress controller Service
(`ingress-controller.ingress.svc.cluster.local:80`).

### 3. Generate secrets

```bash
./scripts/generate-secrets.sh \
  --namespace-prefix cv- \
  --smtp-uri 'smtps://USER:PASS@smtp.example.com:465/' \
  --cloudflare-credentials ~/.cloudflared/<TUNNEL_UUID>.json \
  --seal --output ./out/secrets
```

This only writes files (sealing needs the controller from step 1, nothing
else). They are applied in step 5, once the chart has created their
namespaces. `SEALED_SECRETS.md` documents every secret if you'd rather
provision them another way. Keep `out/secrets/secrets.local.env` somewhere
safe.

### 4. Write your values + install

```bash
cp values.example.yaml my-values.yaml
# Edit: domain, cluster CIDRs (must match your CNI!), storage.className,
# email.fromAddress. (No sealed-secrets cert pin needed — the portal fetches the
# controller's public cert through the authenticated Kubernetes API server.)

helm install corpo-valley charts/corpo-valley \
  --set cloudflare.tunnelId=<TUNNEL_UUID> \
  -f my-values.yaml
```

`helm install` returns as soon as the objects exist. The pods cannot start
yet: they wait for the secrets, which come next.

> Prefer the published chart? Once a release is out you can skip the checkout
> for the install step itself:
> `helm repo add corpo-valley https://corpo-valley.github.io/corpo-valley-chart`
> then `helm install corpo-valley corpo-valley/corpo-valley -f my-values.yaml`.
> You still need this repo checked out for `scripts/` and the example values.

### 5. Apply the secrets + install the projects ArgoCD

```bash
kubectl apply -f ./out/secrets/sealed/

# projects ArgoCD — a dedicated, namespace-scoped ArgoCD that deploys tenant
# projects, installed into the namespace the chart created. The chart's
# AppProject, ClusterRole and VAPs fence in what it may do.
kubectl apply -n cv-projects-argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.3/manifests/namespace-install.yaml
# namespace-install grants the controller nothing outside its own namespace.
# The chart adds a ClusterRole for the kinds a project may use (and nothing
# else: no Secrets); this setting makes the controller watch only those kinds.
# Required: without it the controller fails on every kind it may not list.
kubectl -n cv-projects-argocd patch configmap argocd-cm --type merge \
  -p '{"data":{"resource.respectRBAC":"normal"}}'
kubectl -n cv-projects-argocd rollout restart statefulset/argocd-application-controller

# Wait for the platform to come up on its new secrets.
kubectl -n cv-gitea  rollout status deploy/gitea  --timeout=10m
kubectl -n cv-portal rollout status deploy/portal --timeout=10m

# (optional) platform ArgoCD in `argocd` — only if you want the platform
# itself GitOps-reconciled. A plain `helm install` works without it; if you
# add it, set git.platformRepoUrl in your values to your deployment repo.
```

### 6. Post-install bootstrap

```bash
# Creates the cvportal Gitea site-admin + token, registers the CorpoValley
# OIDC auth source, mints the Actions runner registration token, gives the
# projects ArgoCD a Gitea repo credential (so it can clone the always-private
# project repos — without it every project Application fails to sync), and
# patches the platform ArgoCD (if present). Idempotent — re-run freely.
# Run AFTER the projects ArgoCD (step 5) is installed.
./scripts/post-install.sh --domain example.com --secrets-dir ./out/secrets

# On EVERY node: lets kubelet pull project images from the in-cluster
# registry (plain-HTTP, ClusterIP-only). Detects microk8s/k3s.
sudo ./scripts/setup-node-registry.sh
```

The two tokens the script mints (Gitea admin, runner registration) replace
placeholders in the `gitea-admin` and `runner-registration-token` secrets. It
re-seals both and rewrites their files under `./out/secrets/`: if you keep
your sealed secrets in git, commit the new
`sealed/gitea-admin.sealed.yaml` and
`sealed/runner-registration-token.sealed.yaml`, not the ones from step 3.

Registering the OIDC auth source makes Gitea fetch
`https://oauth.example.com/.well-known/openid-configuration`, so that host
must already resolve from inside the cluster with a certificate Gitea trusts.
If your DNS or edge is not live yet, pass `--skip-oidc` to do everything
else, and re-run without it later.

### 7. First admin + verify

```bash
# Self-service registration is disabled by design — the first account is
# created against the Kratos admin API and granted the admin role. Prints a
# one-time recovery link to set your password.
./scripts/bootstrap-admin.sh --email you@example.com --username you
```

Open `https://portal.example.com`, finish the recovery flow, log in, and
create a project from the dashboard. When its pipeline goes green at
`https://<project>.projects.example.com`, you're running. Every further user
is created in the portal at `/admin/users`.

### The Community Center project template

Every new project is generated from the `corpo-valley/community-center` repo
in the in-cluster Gitea. The portal seeds it automatically on first startup —
after the post-install script has minted the cvportal token — from the
baseline baked into the portal image, rendered with this deployment's domain
and in-cluster DNS (no manual step). If the portal started before Gitea was
ready, just restart the portal Deployment; the seed is idempotent and only
runs when the repo is missing or empty.

From then on the Gitea repo is **admin-owned**: edit it in Gitea to change
what new projects start with. To discard admin edits and restore the factory
default, use Admin → Project Template → "Reset template to baseline" in the
portal (destructive: deletes files the baseline doesn't have). Upgrading the
portal image does NOT touch the live template — new baselines only land via
an explicit reset.

## Configuration

Every setting is overridable via `values.yaml`. Defaults reproduce the
current `corpo-valley.com` deployment.

| Key | Default | What it does |
|---|---|---|
| `role` | `all-in-one` | Phase-1 mode (the only one fully rendered). |
| `domain` | `corpo-valley.com` | Base domain. All `hosts.*` default to `<sub>.<domain>`. |
| `hosts.portal` | derived | Override only if the portal lives at a non-`portal.<domain>` host. |
| `hosts.projectsWildcard` | `*.projects.<domain>` | Wildcard the projects ArgoCD's Ingresses live under. |
| `hosts.oathkeeperWildcard` | `true` | Whether Oathkeeper publishes the `*.<domain>` Ingress. |
| `ingress.rejectBrotliRequestBodies` | `true` | Portal and generated project Ingresses refuse `Content-Encoding: br` request bodies (415) via an ingress-nginx configuration-snippet — CVE-2026-111497 defence in depth. Needs `allow-snippet-annotations: "true"` on the controller to take effect; set false if your ingress-nginx admission webhook rejects snippets. |
| `namespacePrefix` | `cv-` | Prefix for every platform namespace. Set to `acme-` etc. to coexist. |
| `image.registry` | `ghcr.io/corpo-valley` | Container image registry. |
| `image.prefix` | `corpo-valley-` | Concatenated with the component name. |
| `image.tags.<component>` | `v0.1.0` | Per-component tag override; defaults track the latest corpo-valley-main release. Use `latest` only to deliberately ride main. |
| `image.pullSecret` | `ghcr-pull-secret` | imagePullSecret name; the chart does not create it. Only needed if your registry is private. |
| `git.platformRepoUrl` | `""` | Optional. Your deployment repo, if you GitOps the platform — the `corpo-valley` AppProject scopes child Applications to it. Empty skips the AppProject. |
| `cloudflare.enabled` | `true` | Run the Cloudflare tunnel in this cluster. `false` renders no cloudflared namespace, ConfigMap or Deployment, for installs whose traffic arrives through an edge run elsewhere; that edge must send `*.<domain>` and the projects wildcard to the ingress controller. |
| `cloudflare.tunnelId` | *(required while `cloudflare.enabled`)* | UUID from `cloudflared tunnel create`. |
| `cloudflare.tunnelName` | `corpo-valley-cluster` | Cosmetic. |
| `email.fromAddress` | `noreply@dev.cobl.io` | Kratos courier visible "from" address. |
| `storage.className` | `""` (cluster default) | Set to `hcloud-volumes` on Hetzner, `microk8s-hostpath` for microk8s. |
| `storage.oryPostgres` / `gitea` / `registry` | `5Gi` / `10Gi` / `50Gi` | Per-PVC sizes. |
| `cluster.podCIDR` / `serviceCIDR` / `nodeCIDR` | matches the live deploy | Used by the per-project egress NetworkPolicies emitted by the portal. |
| `cluster.sealedSecretsControllerUrl` | in-cluster default | Controller Service the portal fetches the public cert from (through the authenticated API-server service-proxy) to seal project secrets. No SPKI pin required. |
| `resources.<component>.requests` / `limits` | matches the live deploy | Per-component resources. |
| `scale.giteaRunner` | `1` | Bump for build concurrency. |
| `scale.cloudflared` | `1` | Tunnel connector replicas (minimum 1). Unused when `cloudflare.enabled` is `false`. |
| `argocd.projectsArgocd.enabled` / `nsLogical` / `appProject` | `true` / `projects-argocd` / `projects` | The projects-ArgoCD wiring the chart expects. |
| `argocd.trustedClientIds` | `argocd,gitea,claude-code-mcp` | Hydra clients that bypass the consent screen. |
| `mcp.publicUrl` | `https://<hosts.mcp>` | What RFC 9728 protected-resource metadata announces. |
| `mcp.enforceAudience` | `false` | RFC 8707 audience enforcement at the platform MCP (portal), and the default for the project gateways. Enable once the portal's `[mcp] audience-shadow` log shows every live client bound. |
| `mcp.gateway.enforceAudience` | `null` (inherit) | Audience enforcement at the per-project MCP gateways, switchable independently of the platform surface. Enable once `[gateway] audience-shadow` shows `bound: true` for every live client. |
| `mcp.acceptPlatformAudience` | `true` | Transitional: project gateways accept a token bound to the platform MCP audience. Set to `false` once `[gateway] audience-shadow` shows `platform: false` everywhere (pre-0.13.0 refresh grants live up to 30 days). |
| `mcp.denyClientIds` | `argocd,gitea` | OAuth clients whose tokens the MCP endpoints refuse (confused-deputy guard). Deliberately excludes `claude-code-mcp`, which IS an MCP client. |
| `auth.google.enabled` | `false` | "Login with Google" — see below. |
| `auth.google.allowedDomains` | `[]` | Workspace domains allowed to sign in/up. Required when enabled. |

See `values.schema.json` for the full constrained schema. `helm install`
validates inputs against it.

### Login with Google (Workspace)

`auth.google.enabled: true` lets anyone from your Google Workspace domain(s)
sign **in and up** with Google, and makes the Google button the only visible
login method:

1. In Google Cloud, create an OAuth client (type *Web application*) with
   redirect URI `https://<hosts.auth>/self-service/methods/oidc/callback/google`.
2. Emit the secret: `./scripts/generate-secrets.sh … --google-client-id <id>
   --google-client-secret-file <path>` (or export `GOOGLE_CLIENT_SECRET`) and
   apply/seal `kratos-google-oidc`. Prefer the file/env form over
   `--google-client-secret <secret>`, which exposes the value in `ps`/shell
   history.
3. Set `auth.google.enabled: true` and `auth.google.allowedDomains:
   ["your-domain.com"]`, then `helm upgrade`.

What you get: the Workspace domain gate runs *inside Kratos* (the OIDC data
mapper rejects other domains and unverified emails, so it can't be bypassed by
calling Kratos directly); password/code self-signup stays blocked (a portal
webhook rejects those methods); new members are auto-provisioned (paired
`.bot` identity + Gitea account) at first login; and Google-attested emails
arrive verified, so new members can create projects immediately.

**Break-glass:** the password/code form stays fully functional at
`/login?method=password` (linked from the login page as "Sign in another
way"). Verify an admin can use it BEFORE relying on Google exclusively —
recovery from a broken Google client config depends on it.

## What the chart does NOT install

The chart renders only Corpo Valley itself. Everything around it is covered
by the install steps above:

- **Before `helm install`** (step 1): sealed-secrets controller, nginx
  ingress controller, the ArgoCD CRDs.
- **After `helm install`** (steps 5–7): the secrets, the projects ArgoCD
  (into the `cv-projects-argocd` namespace the chart creates), the optional
  platform ArgoCD, `scripts/post-install.sh` (Gitea admin + token, OIDC auth
  source, runner token, ArgoCD repo credential and submodule patch),
  `scripts/setup-node-registry.sh` on each node, and
  `scripts/bootstrap-admin.sh` for the first account.

`helm uninstall` leaves the `cv-projects-argocd` namespace in place
(`helm.sh/resource-policy: keep`): it holds an ArgoCD the chart did not
install and every project Application. Delete it yourself if you mean to.

## What the portal service account may write

The portal creates project namespaces at runtime, so its RBAC
(`templates/20-portal.yaml`) is cluster-wide. Two ValidatingAdmissionPolicies
in `templates/64-cv-platform-portal-bounds.yaml` bound what that service
account (`portal` in `cv-portal`) can do with it, whatever the portal's own
code asks for:

- `cv-platform-portal-write-bounds`: every write (create, update, patch,
  delete, and connect) must land in a **project namespace**, which is a
  namespace that carries `corpo-valley.com/tenant=true` (the label the portal
  stamps when it creates one) and whose name is not a platform or system name
  (`cv-*`, `kube-*`, `default`, `argocd`, `ingress`, `ingress-nginx`,
  `ingress-controller`, `cluster.ingressNamespace`, and anything in
  `cluster.reservedNamespaces`). The label is read from the
  namespace as it is in the cluster:
  - creating a namespace needs the label and a name that is not reserved;
  - patching or deleting a namespace needs the label already on it, and a
    patch must keep it;
  - anything namespaced needs the label on its namespace.

  Outside project namespaces the portal may only write: Applications in
  `cv-projects-argocd` (in the `projects` AppProject only); the `cooldeps-config` ConfigMap and the `cooldeps`
  Deployment in `cv-cooldeps` (update only, with `cooldeps.enabled`); and
  reach the sealed-secrets controller's certificate through the API server's
  service proxy in `kube-system`.
- `cv-platform-portal-pvc-bounds`: no PersistentVolumeClaim delete in a
  platform or system namespace.

Both fail closed (`failurePolicy: Fail`) and match only the portal service
account. A refused write is recorded on the API audit event (annotation
`validation.policy.admission.k8s.io/validation_failure`).

### The projects ArgoCD controller is held to the same namespaces

`cv-projects-controller-write-bounds` (`templates/61-cv-projects-policies.yaml`)
applies the same definition of a project namespace to the projects ArgoCD
application controller: every namespaced write it makes (create, update,
delete, connect, any API group) must land in a namespace that carries
`corpo-valley.com/tenant=true` and is not reserved, or in its own namespace.
The older `cv-projects-*` policies check names and tracking ids only, so an
Application named after an existing namespace that is not a project passed
them, and deletes were not checked at all. In its own namespace the controller
may only create or change Applications of the `projects` AppProject.

Both fences take the definition from one place, the `cv.cel.*` helpers in
`templates/_helpers.tpl`.

### Reserving names for software you install later

The label protects every namespace that already exists. A name nobody has
taken yet is protected only if it is reserved, so list the namespaces of
software you run or plan to install:

```yaml
cluster:
  reservedNamespaces: [cert-manager, monitoring]
```

Neither the portal nor the projects ArgoCD can then create, or write into, a
namespace with one of those names. The portal's own project-name check does not
read this list: a project given a listed name is refused when its namespace is
created, and the half-made project has to be deleted in the portal.

Not covered: reads. Admission is never called for get, list or watch, so what
the portal can read (pods, logs, ConfigMaps and the other kinds in
`cv-projects-reader`, in every namespace) is bounded by RBAC alone. Nor does
the policy limit what the portal writes *inside* a project namespace beyond
its RBAC.

## Upgrading to 0.17.8 or later

The projects ArgoCD can no longer write into a namespace that does not carry
`corpo-valley.com/tenant=true`. The check under "Upgrading to 0.17.7" covers
this too: a project whose namespace lacks the label stops syncing (its
Application reports the refused write) until the namespace is labelled.

## Upgrading to 0.17.7 or later

The portal can no longer patch or delete a namespace that does not carry
`corpo-valley.com/tenant=true`. Every namespace the portal created has it. If
a project namespace predates the label, or was created by hand, add the label
before upgrading, or the project cannot be deleted, re-sealed or have its
baseline reconciled until you do:

```bash
kubectl get ns -l corpo-valley.com/tenant=true      # compare with Admin > All projects
kubectl label ns <slug> corpo-valley.com/tenant=true
```

To watch before enforcing, apply the binding with
`validationActions: [Warn, Audit]` first and look for the audit annotation
above on requests by `system:serviceaccount:cv-portal:portal`.

## Upgrading to 0.17.6 or later from 0.17.5

0.17.6 narrows the projects ArgoCD application controller's ClusterRole (no
Secrets, no wildcards). A controller that is already running does not notice
on its own: it keeps what it had cached and retries the lists it lost about
once a second each, and the API server refuses every one (visible in the audit
log, not in the controller's log). Projects stay Synced and Healthy, but
restart the controller once after the upgrade so it starts from the new role:

```bash
kubectl -n cv-projects-argocd rollout restart statefulset/argocd-application-controller
```

## Adopting an existing (pre-chart) deployment

If you're moving a deployment that was originally created from raw manifests
onto this chart, the platform `StatefulSet`s already exist with bound PVCs. A
`StatefulSet`'s `volumeClaimTemplates` and `podManagementPolicy` are **immutable**
— the API server rejects an apply that changes them, even when the change is only
*literal* (e.g. the chart emits an explicit `storageClassName` while the live
object left it empty and bound to the cluster default). The database keeps
running on its PVC, but the apply fails, so a GitOps tool (ArgoCD) leaves the
Application perpetually `OutOfSync` with a `SyncError`.

The chart removes the common case of this for `ory-postgres`:

- `podManagementPolicy` is set explicitly to `OrderedReady` (the value Kubernetes
  persists by default), so it never differs from a pre-chart object.
- `storage.oryPostgresClassName` overrides the StorageClass on just the
  `ory-postgres` volume. **Unset** inherits `storage.className`; set to a class
  name uses it; set to **empty string** omits `storageClassName` entirely (the
  cluster default binds). Set it to `""` when your live volumes have an empty
  `storageClassName` but you still want an explicit `storage.className` elsewhere:

  ```yaml
  storage:
    className: microk8s-hostpath   # explicit, for new/other volumes
    oryPostgresClassName: ""       # match the adopted, pre-chart ory-postgres
  ```

With those two values matched to the live object, `helm diff` / `kubectl diff`
is clean and the apply succeeds.

If you cannot match a field (or are adopting another StatefulSet whose template
differs), the alternative is to leave the immutable field as-is and tell ArgoCD
to both ignore *and not send* it. Plain `ignoreDifferences` is **not enough** —
it hides the diff from status but the apply still carries the field, so you also
need `RespectIgnoreDifferences=true`:

```yaml
spec:
  syncPolicy:
    syncOptions:
      - RespectIgnoreDifferences=true
  ignoreDifferences:
    - group: apps
      kind: StatefulSet
      name: ory-postgres
      namespace: ory
      jsonPointers:
        - /spec/volumeClaimTemplates
        - /spec/podManagementPolicy
```

The same immutability applies to the per-project Postgres/Garage StatefulSets the
portal generates — if a project's StatefulSet pre-exists, match its immutable
fields the same way.

## Verifying

```bash
# Schema + template:
helm lint charts/corpo-valley
helm template test charts/corpo-valley --set cloudflare.tunnelId=test-uuid >/tmp/cv.yaml
helm template test charts/corpo-valley --set cloudflare.enabled=false >/dev/null   # no tunnel

# The secret generator writes every value so that it reads back unchanged:
./scripts/test-generate-secrets.sh

# Validate as YAML / k8s schema (requires kubeconform):
kubeconform -strict -summary -ignore-missing-schemas /tmp/cv.yaml

# Diff against a live cluster:
helm diff upgrade corpo-valley charts/corpo-valley -f your-values.yaml
```

CI runs `helm lint` + both renders on every PR that touches `charts/**`, and
the secret-generator test on every PR that touches `scripts/**`
(`.github/workflows/lint-chart.yaml`).

## Layout

The chart lives under `charts/corpo-valley/` (one chart per `charts/<name>/`);
`scripts/`, the example values, and the docs stay at the repo root.

```
charts/corpo-valley/      # THE CHART (packaged + published to the gh-pages repo)
  Chart.yaml             # chart metadata + version
  values.yaml            # defaults
  values.schema.json     # validated by helm install
  .helmignore
  templates/
    _helpers.tpl                          # cv.ns, cv.host, cv.image, cv.svc, cv.labels
    00-namespaces.yaml                    # every cv-* namespace
    10-ory-*.yaml                         # Ory stack (postgres/kratos/hydra/keto/oathkeeper)
    20-portal.yaml                        # portal Deployment + RBAC + Ingresses (incl. MCP)
    21-mcp-gateway.yaml                   # MCP-gateway Deployment + NetworkPolicies
    30-gitea.yaml / 31-gitea-oidc.yaml / 32-gitea-runners.yaml
    40-registry.yaml / 50-cloudflared.yaml / 60-appprojects.yaml
    61..66-cv-*.yaml                      # VAPs + platform NetworkPolicies that fence projects
    64-cv-platform-portal-bounds.yaml     # VAPs that fence the portal service account's writes
.github/workflows/
  publish-chart.yaml      # packages + publishes the chart to the gh-pages Helm repo
  lint-chart.yaml         # helm lint + render on PRs touching charts/**; script test on scripts/**
scripts/                  # operational tooling (run from the repo, not in the chart package)
  generate-secrets.sh     # mints + optionally seals every Secret the chart needs
  test-generate-secrets.sh  # checks every generated value reads back unchanged
  post-install.sh         # Gitea admin/token, OIDC source, runner token, ArgoCD repo cred
  setup-node-registry.sh  # per-node kubelet -> cv-registry pull routing
  bootstrap-admin.sh      # creates the first platform admin (registration is disabled)
values.example.yaml       # an anonymized template you can copy
values.corpo-valley.yaml  # the values for the current corpo-valley.com deploy
SEALED_SECRETS.md         # what secrets to provision, with what keys
```

## Releasing

The chart is published as a Helm repository on the `gh-pages` branch by
`.github/workflows/publish-chart.yaml`. To cut a release:

1. Bump `version:` in `charts/corpo-valley/Chart.yaml` (and `appVersion:` if the
   platform images moved — pin the new image tags in `values.yaml`).
2. Merge to `main`.

On merge, the workflow packages the chart and commits the `.tgz` + a refreshed
`index.yaml` to `gh-pages`, so the new version is immediately installable:

```
helm repo add corpo-valley https://corpo-valley.github.io/corpo-valley-chart
helm repo update && helm install corpo-valley corpo-valley/corpo-valley -f my-values.yaml
```

Published versions are **immutable** — a version whose `.tgz` already exists on
`gh-pages` is never overwritten, so merges that don't bump `version:` are no-ops.
It deliberately creates **no** GitHub Release or git tag (the org restricts ref
creation and enforces immutable releases; the Helm repo on `gh-pages` is the
distribution). Use `workflow_dispatch` to re-publish manually. (One-time: GitHub
Pages must have source = branch `gh-pages` / `(root)`.)
