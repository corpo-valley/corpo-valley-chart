#!/usr/bin/env bash
# Checks that every value generate-secrets.sh writes reads back unchanged.
#
# Runs the generator into a temporary directory with awkward but legal inputs
# (an SMTP URI full of URL and YAML punctuation, a multi-line credentials
# file, a Google client secret with `#`, `: ` and quotes), parses each
# plain/<name>.yaml with a real YAML parser and compares every value with what
# went in. Needs no cluster.
#
# Usage:   ./scripts/test-generate-secrets.sh
# Requires: jq, openssl, and python3 with PyYAML (the YAML parser).

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
GEN="$HERE/generate-secrets.sh"
python3 -c 'import yaml' 2>/dev/null || { echo "ERROR: python3 with PyYAML is required" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILS=0
ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; FAILS=$((FAILS + 1)); }

# value_of FILE KEY -> the decoded stringData value, byte for byte.
value_of() {
  python3 - "$1" "$2" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
assert doc["apiVersion"] == "v1" and doc["kind"] == "Secret", "not a Secret"
sys.stdout.write(doc["stringData"][sys.argv[2]])
PY
}

# expect DESCRIPTION FILE KEY EXPECTED
expect() {
  local desc="$1" file="$2" key="$3" want="$4" got
  if ! got=$(value_of "$file" "$key"; printf x); then
    fail "$desc (cannot read $key from $file)"; return
  fi
  got="${got%x}"
  if [[ "$got" == "$want" ]]; then ok "$desc"; else
    fail "$desc"
    printf '       want: %q\n        got: %q\n' "$want" "$got" >&2
  fi
}

# ── Run 1: fixed passwords (restore env) + awkward operator inputs ──────────
SMTP_URI='smtps://user%40example.com:p%23s?w&rd'"'"'x"y\z@smtp.example.com:465/?disable_starttls=false&skip_ssl_verify=true#frag: {x}'
CFD="$TMP/credentials.json"
printf '{\n  "AccountTag": "0123abcd",\n  "TunnelSecret": "c2VjcmV0Kys/PT0=",\n  "TunnelID": "00000000-0000-0000-0000-000000000000",\n  "Note": "a\\tb: yes # no, \\"quoted\\", caf\xc3\xa9, %%q $HOME `id`"\n}\n' >"$CFD"
GOOGLE_ID='1234-abc.apps.googleusercontent.com'
GOOGLE_SECRET='GOCSPX-a: b #c "d" '"'"'e'"'"' \f {g} [h] & * ! | > %'

cat >"$TMP/restore.env" <<'EOF'
POSTGRES_PASSWORD=pgpgpgpgpgpgpgpgpgpgpgpgpgpgpgpg
KRATOS_PASSWORD=kratoskratoskratoskratoskratos12
HYDRA_PASSWORD=hydrahydrahydrahydrahydrahydra12
KETO_PASSWORD=ketoketoketoketoketoketoketoketo
PORTAL_PASSWORD=portalportalportalportalportal12
INTERNAL_WEBHOOK_SECRET=hookhookhookhookhookhookhookhookhookhookhookhook
GITEA_ADMIN_TOKEN=0123456789abcdef0123456789abcdef01234567
GITEA_RUNNER_TOKEN=AbCdEf0123456789AbCdEf0123456789AbCdEf01
EOF

OUT1="$TMP/out1"
"$GEN" --namespace-prefix t- --smtp-uri "$SMTP_URI" --cloudflare-credentials "$CFD" \
  --google-client-id "$GOOGLE_ID" --google-client-secret-file <(printf '%s' "$GOOGLE_SECRET") \
  --restore-env "$TMP/restore.env" --output "$OUT1" >/dev/null
P="$OUT1/plain"
PG="ory-postgres.t-ory.svc.cluster.local"

expect "DSN_KRATOS keeps ? unescaped"  "$P/ory-db-credentials.yaml" DSN_KRATOS \
  "postgres://kratos:kratoskratoskratoskratoskratos12@${PG}:5432/kratos?sslmode=disable"
expect "DSN_HYDRA keeps ? and &"       "$P/ory-db-credentials.yaml" DSN_HYDRA \
  "postgres://hydra:hydrahydrahydrahydrahydrahydra12@${PG}:5432/hydra?sslmode=disable&max_conns=20&max_idle_conns=4"
expect "DSN_KETO keeps ? and &"        "$P/ory-db-credentials.yaml" DSN_KETO \
  "postgres://keto:ketoketoketoketoketoketoketoketo@${PG}:5432/keto?sslmode=disable&max_conns=20&max_idle_conns=4"
expect "POSTGRES_PASSWORD"             "$P/ory-db-credentials.yaml" POSTGRES_PASSWORD pgpgpgpgpgpgpgpgpgpgpgpgpgpgpgpg
expect "portal DATABASE_URL"           "$P/portal-db.yaml" DATABASE_URL \
  "postgres://portal:portalportalportalportalportal12@${PG}:5432/portal?sslmode=disable"
expect "SMTP URI with URL and YAML punctuation" "$P/kratos-smtp.yaml" COURIER_SMTP_CONNECTION_URI "$SMTP_URI"
expect "Cloudflare credentials JSON (multi-line)" "$P/cloudflare-tunnel-credentials.yaml" credentials.json "$(cat "$CFD")"
expect "GITEA_URL"                     "$P/gitea-admin.yaml" GITEA_URL "http://gitea.t-gitea.svc.cluster.local"
expect "GITEA_ADMIN_TOKEN restored"    "$P/gitea-admin.yaml" GITEA_ADMIN_TOKEN 0123456789abcdef0123456789abcdef01234567
expect "runner token restored"         "$P/runner-registration-token.yaml" GITEA_RUNNER_REGISTRATION_TOKEN AbCdEf0123456789AbCdEf0123456789AbCdEf01
expect "INTERNAL_WEBHOOK_SECRET"       "$P/portal-platform-secrets.yaml" INTERNAL_WEBHOOK_SECRET hookhookhookhookhookhookhookhookhookhookhookhook

# The Cloudflare credentials must still be the same JSON document.
if value_of "$P/cloudflare-tunnel-credentials.yaml" credentials.json | jq -e '.TunnelSecret == "c2VjcmV0Kys/PT0="' >/dev/null; then
  ok "Cloudflare credentials still parse as JSON"
else
  fail "Cloudflare credentials still parse as JSON"
fi

# The Google fragment is YAML inside YAML: parse the inner document too.
if value_of "$P/kratos-google-oidc.yaml" google-oidc.yaml | python3 -c '
import sys, yaml
frag = yaml.safe_load(sys.stdin)
prov = frag["selfservice"]["methods"]["oidc"]["config"]["providers"][0]
hook = frag["selfservice"]["flows"]["registration"]["after"]["oidc"]["hooks"][1]["config"]
assert prov["client_id"] == sys.argv[1], prov["client_id"]
assert prov["client_secret"] == sys.argv[2], prov["client_secret"]
assert prov["scope"] == ["email", "profile"]
assert hook["auth"]["config"]["value"] == sys.argv[3], hook["auth"]["config"]["value"]
assert hook["url"] == "http://portal.t-portal.svc.cluster.local/internal/hooks/registration"
' "$GOOGLE_ID" "$GOOGLE_SECRET" hookhookhookhookhookhookhookhookhookhookhookhook; then
  ok "Google OIDC fragment: client id, client secret and webhook secret"
else
  fail "Google OIDC fragment: client id, client secret and webhook secret"
fi

# ── Run 2: nothing restored: generated values have the documented shape ─────
OUT2="$TMP/out2"
"$GEN" --namespace-prefix t- --output "$OUT2" >/dev/null
P="$OUT2/plain"
shape() {  # DESCRIPTION FILE KEY REGEX
  local v; v=$(value_of "$2" "$3")
  if [[ "$v" =~ $4 ]]; then ok "$1"; else fail "$1 (got ${#v} characters)"; fi
}
shape "KRATOS_PASSWORD is 32 of [A-Za-z0-9]"        "$P/ory-db-credentials.yaml" KRATOS_PASSWORD '^[A-Za-z0-9]{32}$'
shape "SECRETS_CIPHER is exactly 32 characters"     "$P/ory-kratos-secrets.yaml" SECRETS_CIPHER  '^[A-Za-z0-9]{32}$'
shape "Gitea SECRET_KEY is 64 characters"           "$P/gitea-secrets.yaml" SECRET_KEY           '^[A-Za-z0-9]{64}$'
shape "Gitea INTERNAL_TOKEN is 105 characters"      "$P/gitea-secrets.yaml" INTERNAL_TOKEN       '^[A-Za-z0-9]{105}$'
shape "INTERNAL_WEBHOOK_SECRET is 48 characters"    "$P/portal-platform-secrets.yaml" INTERNAL_WEBHOOK_SECRET '^[A-Za-z0-9]{48}$'
shape "admin token starts as the placeholder"       "$P/gitea-admin.yaml" GITEA_ADMIN_TOKEN      '^unset-mint-post-install$'
shape "runner token starts as the placeholder"      "$P/runner-registration-token.yaml" GITEA_RUNNER_REGISTRATION_TOKEN '^unset-mint-post-install$'
if [[ $(value_of "$P/portal-platform-secrets.yaml" PORTAL_SECRET_KEY | base64 -d | wc -c | tr -d ' ') == 32 ]]; then
  ok "PORTAL_SECRET_KEY is base64 of exactly 32 bytes"
else
  fail "PORTAL_SECRET_KEY is base64 of exactly 32 bytes"
fi
if [[ ! -e "$P/kratos-smtp.yaml" && ! -e "$P/cloudflare-tunnel-credentials.yaml" && ! -e "$P/kratos-google-oidc.yaml" ]]; then
  ok "optional secrets are skipped when their input is not given"
else
  fail "optional secrets are skipped when their input is not given"
fi

# ── Run 3: --restore-env of run 2 reproduces run 2 exactly ──────────────────
OUT3="$TMP/out3"
"$GEN" --namespace-prefix t- --restore-env "$OUT2/secrets.local.env" --output "$OUT3" >/dev/null
if diff -r "$OUT2/plain" "$OUT3/plain" >/dev/null && diff "$OUT2/secrets.local.env" "$OUT3/secrets.local.env" >/dev/null; then
  ok "--restore-env reproduces the same secrets"
else
  fail "--restore-env reproduces the same secrets"
fi

# ── Files are private ───────────────────────────────────────────────────────
if [[ -z $(find "$OUT1" "$OUT2" -type f -perm /077) ]]; then
  ok "output files are readable by the owner only"
else
  fail "output files are readable by the owner only"
fi

echo
if (( FAILS > 0 )); then echo "$FAILS check(s) failed" >&2; exit 1; fi
echo "all checks passed"
