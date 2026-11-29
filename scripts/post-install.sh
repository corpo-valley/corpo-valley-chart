#!/usr/bin/env bash
# Post-`helm install` one-shot bootstrap for the bits the chart can't model
# cleanly (they mutate state inside Gitea rather than declare k8s resources):
#
#  1. Create the cvportal Gitea site-admin user + access token; store the token
#     in the gitea-admin Secret and restart the portal so it picks it up.
#  2. Register the "CorpoValley" OIDC auth source in Gitea (login via Hydra).
#  3. Mint a Gitea Actions runner registration token; store it in the
#     runner-registration-token Secret and restart the runner.
#  4. Give the projects ArgoCD a Gitea repo credential so it can CLONE the
#     (always-private) project repos — without it, every project Application
#     fails to sync (there is no anonymous fallback now that repos are private).
#  5. If a platform ArgoCD is present in `argocd`, set
#     ARGOCD_GIT_MODULES_ENABLED=false on argocd-repo-server (skip submodules).
#
# Idempotent: every step checks current state first and skips if already done.
# Re-run it whenever in doubt. Step 1 checks the stored token against Gitea
# itself, so a token that was lost or replaced by the placeholder is minted
# again (the old token of the same name is revoked first).
#
# Sealed secrets. generate-secrets.sh --seal creates gitea-admin and
# runner-registration-token as SealedSecrets holding a placeholder, because the
# real tokens do not exist until Gitea runs. A Secret that a SealedSecret owns
# must not be patched: the sealed-secrets controller writes its sealed copy
# back whenever it restarts or re-syncs, which silently puts the placeholder
# back. So for those, this script seals the real value with kubeseal and
# applies the new SealedSecret; the controller then updates the Secret. A
# Secret that no SealedSecret owns (plain manifests) is patched directly.
# Either way the generate-secrets.sh output directory is brought up to date
# (--secrets-dir): sealed/<name>.sealed.yaml (commit THAT copy if you keep
# sealed secrets in git), plain/<name>.yaml and secrets.local.env.
#
# Usage:
#   ./post-install.sh --domain example.com [--namespace-prefix cv-]
#                     [--secrets-dir ./out/secrets] [--skip-oidc]
#
#   --secrets-dir DIR  the --output directory of generate-secrets.sh
#                      (default ./out/secrets). If it does not exist, the new
#                      sealed manifests are only applied to the cluster.
#   --skip-oidc        do not register the OIDC auth source (step 2). Gitea
#                      fetches https://oauth.<domain>/.well-known/openid-configuration
#                      while registering it, so the step fails until that host
#                      resolves from inside the cluster with a certificate
#                      Gitea trusts. Skip it to finish the other steps first,
#                      then re-run without the flag. Until then, members cannot
#                      sign in to Gitea through the platform login.
#
# Requires: kubectl pointed at the cluster the chart was installed into, jq,
# openssl, and kubeseal when the two Secrets above are SealedSecrets.

set -euo pipefail

# This script writes token-bearing files; keep them private to the invoking user.
umask 077

DOMAIN=""
NSP="cv-"
SECRETS_DIR="./out/secrets"
SKIP_OIDC=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)           DOMAIN="$2"; shift 2 ;;
    --namespace-prefix) NSP="$2"; shift 2 ;;
    --secrets-dir)      SECRETS_DIR="$2"; shift 2 ;;
    --skip-oidc)        SKIP_OIDC=true; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | head -n -1 | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$DOMAIN" ]] || { echo "ERROR: --domain is required (see --help)" >&2; exit 1; }
for tool in kubectl jq openssl; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool is required" >&2; exit 1; }
done

PORTAL_NS="${NSP}portal"
GITEA_NS="${NSP}gitea"
ORY_NS="${NSP}ory"
RUNNERS_NS="${NSP}gitea-runners"
OAUTH_HOST="oauth.${DOMAIN}"
PLACEHOLDER="unset-mint-post-install"

GITEA_POD=$(kubectl -n "$GITEA_NS" get pod -l app=gitea -o jsonpath='{.items[0].metadata.name}')
# The chart ships the rootless Gitea image: exec already runs as the Gitea
# user (and `su` cannot work there).
gitea_cli() { kubectl -n "$GITEA_NS" exec "$GITEA_POD" -- sh -c "$*"; }

# gitea_api_status METHOD PATH AUTH -> HTTP status of a call to Gitea's own
# API, made from inside the Gitea pod. AUTH is a full curl credential argument
# pair, passed on stdin so the credential never shows up in a process list:
# "-H|Authorization: token <t>" or "-u|user:password".
gitea_api_status() {
  local method="$1" path="$2" auth="$3"
  printf '%s\n' "$auth" | kubectl -n "$GITEA_NS" exec -i "$GITEA_POD" -- sh -c '
    IFS="|" read -r flag value
    curl -s -o /dev/null -w "%{http_code}" --max-time 20 -X "$0" "$flag" "$value" "http://localhost:3000/api/v1$1"
  ' "$method" "$path" || true
}

# Revoke the cvportal access token called NAME, if there is one. Gitea refuses
# to mint a second token with a name already in use, and the value of an
# existing token cannot be read back. Gitea only lets a password login manage
# tokens, and nobody holds cvportal's password, so set a fresh random one first
# (the account is only ever used through its tokens; they stay valid).
revoke_gitea_token() {
  local name="$1" pw code
  pw=$(openssl rand -hex 24)
  gitea_cli "gitea admin user change-password --username cvportal --password '$pw' --must-change-password=false" >/dev/null
  code=$(gitea_api_status DELETE "/users/cvportal/tokens/${name}" "-u|cvportal:${pw}")
  case "$code" in
    204) echo "    revoked the previous '${name}' token" ;;
    404) ;;  # no such token
    *)   echo "ERROR: could not revoke the existing '${name}' token on cvportal (HTTP ${code:-none})" >&2; exit 1 ;;
  esac
}

mint_gitea_token() {  # NAME SCOPES -> token on stdout
  gitea_cli "gitea admin user generate-access-token --username cvportal --token-name '$1' --scopes '$2' --raw" | tr -d '[:space:]'
}

secret_value() {  # NS NAME KEY -> decoded value ("" if absent)
  kubectl -n "$1" get secret "$2" -o json 2>/dev/null | jq -r --arg k "$3" '.data[$k] // "" | @base64d' || true
}

sealed_owner() {  # NS NAME -> name of the SealedSecret that owns the Secret ("" if none)
  kubectl -n "$1" get secret "$2" -o json 2>/dev/null \
    | jq -r '[.metadata.ownerReferences[]? | select(.kind == "SealedSecret") | .name][0] // ""' || true
}

# Record KEY=VALUE in secrets.local.env so `generate-secrets.sh --restore-env`
# writes the real token next time instead of the placeholder.
remember_env() {
  local key="$1" value="$2" env_file="$SECRETS_DIR/secrets.local.env"
  [[ -f "$env_file" ]] || return 0
  { grep -v "^${key}=" "$env_file" || true; printf '%s=%s\n' "$key" "$value"; } >"$env_file.tmp"
  mv "$env_file.tmp" "$env_file"
}

# set_secret_key NS NAME KEY VALUE: make Secret NAME hold KEY=VALUE for good.
set_secret_key() {
  local ns="$1" name="$2" key="$3" value="$4" owner plain tmp
  kubectl -n "$ns" get secret "$name" >/dev/null 2>&1 \
    || { echo "ERROR: Secret $ns/$name not found. Apply the secrets from generate-secrets.sh first." >&2; exit 1; }
  owner=$(sealed_owner "$ns" "$name")

  # The Secret as it should be: its current keys, with KEY replaced. Same
  # layout generate-secrets.sh writes (values as JSON strings = YAML scalars).
  plain=$(kubectl -n "$ns" get secret "$name" -o json | jq -r --arg k "$key" --arg v "$value" '
    "apiVersion: v1", "kind: Secret", "metadata:",
    "  name: \(.metadata.name)", "  namespace: \(.metadata.namespace)",
    "type: \(.type)", "stringData:",
    ((.data // {} | map_values(@base64d)) + {($k): $v} | to_entries[] | "  \(.key | @json): \(.value | @json)")')

  if [[ -n "$owner" ]]; then
    command -v kubeseal >/dev/null \
      || { echo "ERROR: Secret $ns/$name is owned by SealedSecret '$owner'; kubeseal is needed to re-seal it." >&2; exit 1; }
    tmp=$(mktemp)
    printf '%s\n' "$plain" | kubeseal \
      --controller-name=sealed-secrets-controller \
      --controller-namespace=kube-system \
      --format=yaml >"$tmp"
    kubectl apply -f "$tmp" >/dev/null
    # The controller unseals asynchronously; wait until the Secret shows it.
    local i
    for i in $(seq 1 60); do
      [[ "$(secret_value "$ns" "$name" "$key")" == "$value" ]] && break
      sleep 1
    done
    [[ "$(secret_value "$ns" "$name" "$key")" == "$value" ]] \
      || { rm -f "$tmp"; echo "ERROR: the sealed-secrets controller did not update Secret $ns/$name within 60s (kubectl -n $ns describe sealedsecret $name)" >&2; exit 1; }
    if [[ -d "$SECRETS_DIR" ]]; then
      mkdir -p "$SECRETS_DIR/sealed"
      cp "$tmp" "$SECRETS_DIR/sealed/${name}.sealed.yaml"
      echo "    re-sealed $ns/$name -> $SECRETS_DIR/sealed/${name}.sealed.yaml (commit this copy if you keep sealed secrets in git)"
    else
      echo "    re-sealed $ns/$name in the cluster. $SECRETS_DIR does not exist, so no file was written:"
      echo "    if you keep ${name}.sealed.yaml in git, replace it with: kubectl -n $ns get sealedsecret $name -o yaml"
    fi
    rm -f "$tmp"
  else
    kubectl -n "$ns" patch secret "$name" --type merge \
      -p "$(jq -n --arg k "$key" --arg v "$value" '{stringData: {($k): $v}}')" >/dev/null
    echo "    updated Secret $ns/$name"
  fi

  if [[ -d "$SECRETS_DIR/plain" ]]; then
    printf '%s\n' "$plain" >"$SECRETS_DIR/plain/${name}.yaml"
  fi
}

# 1. cvportal site-admin + token
echo "==> cvportal site-admin"
if ! gitea_cli 'gitea admin user list' | awk '{print $2}' | grep -qx cvportal; then
  # Not `tr </dev/urandom | head`: under pipefail the SIGPIPE that ends `tr`
  # fails the assignment and, with set -e, the script.
  CVPORTAL_PASSWORD=$(openssl rand -hex 24)
  gitea_cli "gitea admin user create --username cvportal --password '$CVPORTAL_PASSWORD' --email cvportal@${DOMAIN} --admin --must-change-password=false"
  echo "    created cvportal (password not stored — only the token matters)"
fi

EXISTING_TOKEN=$(secret_value "$PORTAL_NS" gitea-admin GITEA_ADMIN_TOKEN)
TOKEN_STATE=missing
if [[ -n "$EXISTING_TOKEN" && "$EXISTING_TOKEN" != "$PLACEHOLDER" ]]; then
  case "$(gitea_api_status GET /user "-H|Authorization: token ${EXISTING_TOKEN}")" in
    200)     TOKEN_STATE=valid ;;
    401|403) TOKEN_STATE=rejected ;;
    *) echo "ERROR: could not check the stored cvportal token against Gitea (is Gitea ready?). Nothing was changed; re-run." >&2; exit 1 ;;
  esac
fi
if [[ "$TOKEN_STATE" == valid ]]; then
  echo "    stored token works — skipped"
else
  [[ "$TOKEN_STATE" == rejected ]] && echo "    Gitea rejects the stored token — minting a new one"
  revoke_gitea_token corpo-valley-portal
  TOKEN=$(mint_gitea_token corpo-valley-portal all)
  [[ -n "$TOKEN" ]] || { echo "ERROR: token mint failed — re-run" >&2; exit 1; }
  set_secret_key "$PORTAL_NS" gitea-admin GITEA_ADMIN_TOKEN "$TOKEN"
  remember_env GITEA_ADMIN_TOKEN "$TOKEN"
  kubectl -n "$PORTAL_NS" rollout restart deploy/portal
  echo "    minted + applied cvportal token"
fi

# 2. CorpoValley OIDC auth source
echo "==> CorpoValley OIDC auth source"
if $SKIP_OIDC; then
  echo "    skipped (--skip-oidc). Re-run without the flag once https://${OAUTH_HOST} is reachable from the cluster."
elif gitea_cli 'gitea admin auth list' | grep -q CorpoValley; then
  echo "    already present — skipped"
else
  HYDRA_GITEA_SECRET=$(kubectl -n "$ORY_NS" get secret ory-hydra-clients -o jsonpath='{.data.GITEA_CLIENT_SECRET}' | base64 -d)
  gitea_cli "gitea admin auth add-oauth \
    --name CorpoValley \
    --provider openidConnect \
    --key gitea \
    --secret '$HYDRA_GITEA_SECRET' \
    --auto-discover-url 'https://${OAUTH_HOST}/.well-known/openid-configuration' \
    --skip-local-2fa" || {
      echo "ERROR: Gitea could not register the OIDC auth source. It must be able to fetch" >&2
      echo "       https://${OAUTH_HOST}/.well-known/openid-configuration from inside the cluster" >&2
      echo "       (DNS, tunnel or edge route, and a certificate it trusts). Fix that and re-run," >&2
      echo "       or pass --skip-oidc to finish the remaining steps now and re-run later." >&2
      exit 1
    }
  echo "    added CorpoValley auth source"
fi

# 3. Actions runner registration token
echo "==> runner registration token"
EXISTING_RUNNER_TOKEN=$(secret_value "$RUNNERS_NS" runner-registration-token GITEA_RUNNER_REGISTRATION_TOKEN)
if [[ -z "$EXISTING_RUNNER_TOKEN" || "$EXISTING_RUNNER_TOKEN" == "$PLACEHOLDER" ]]; then
  RUNNER_TOKEN=$(gitea_cli "gitea actions generate-runner-token" | tr -d '[:space:]')
  [[ -n "$RUNNER_TOKEN" ]] || { echo "ERROR: runner token mint failed" >&2; exit 1; }
  set_secret_key "$RUNNERS_NS" runner-registration-token GITEA_RUNNER_REGISTRATION_TOKEN "$RUNNER_TOKEN"
  remember_env GITEA_RUNNER_TOKEN "$RUNNER_TOKEN"
  kubectl -n "$RUNNERS_NS" rollout restart statefulset/gitea-runner
  echo "    minted + applied runner registration token"
else
  echo "    already set — skipped"
fi

# 4. projects-argocd → Gitea repo credential. The projects ArgoCD clones tenant
#    repos over the in-cluster Gitea Service; those repos are ALWAYS private, so
#    without a credential every project Application fails to sync (no anonymous
#    fallback). This is an ArgoCD repo-creds template keyed by URL prefix, so one
#    secret covers every project repo. Least privilege: a dedicated
#    read:repository token on cvportal, not the all-scopes admin token. Skipped
#    if the secret already exists (don't clobber a working credential).
echo "==> projects-argocd Gitea repo credential"
PROJECTS_ARGOCD_NS="${NSP}projects-argocd"
GITEA_INTERNAL_URL="http://gitea.${GITEA_NS}.svc.cluster.local/"
if ! kubectl get ns "$PROJECTS_ARGOCD_NS" >/dev/null 2>&1; then
  echo "    namespace ${PROJECTS_ARGOCD_NS} absent — install the projects ArgoCD first, then re-run"
elif kubectl -n "$PROJECTS_ARGOCD_NS" get secret projects-argocd-gitea-repocreds >/dev/null 2>&1; then
  echo "    already present — skipped"
else
  # The Secret is gone, so a token of this name left by an earlier run is lost.
  revoke_gitea_token corpo-valley-argocd-read
  ARGOCD_TOKEN=$(mint_gitea_token corpo-valley-argocd-read read:repository)
  [[ -n "$ARGOCD_TOKEN" ]] || { echo "ERROR: argocd repo token mint failed — re-run" >&2; exit 1; }
  kubectl apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: projects-argocd-gitea-repocreds
  namespace: ${PROJECTS_ARGOCD_NS}
  labels:
    argocd.argoproj.io/secret-type: repo-creds
type: Opaque
stringData:
  type: git
  url: ${GITEA_INTERNAL_URL}
  username: cvportal
  password: ${ARGOCD_TOKEN}
YAML
  echo "    created projects-argocd-gitea-repocreds (covers ${GITEA_INTERNAL_URL})"
fi

# 5. ARGOCD_GIT_MODULES_ENABLED=false (only when a platform ArgoCD exists)
echo "==> argocd-repo-server submodule init"
if kubectl -n argocd get deploy argocd-repo-server >/dev/null 2>&1; then
  CURRENT=$(kubectl -n argocd get deploy argocd-repo-server -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="ARGOCD_GIT_MODULES_ENABLED")].value}')
  if [[ "$CURRENT" != "false" ]]; then
    kubectl -n argocd set env deploy/argocd-repo-server ARGOCD_GIT_MODULES_ENABLED=false
    echo "    set ARGOCD_GIT_MODULES_ENABLED=false"
  fi
else
  echo "    no platform ArgoCD in 'argocd' — skipped"
fi

echo
echo "Post-install complete. Next steps:"
echo "  - scripts/setup-node-registry.sh on EVERY node (kubelet -> cv-registry pulls)"
echo "  - scripts/bootstrap-admin.sh --email you@... --username you"
