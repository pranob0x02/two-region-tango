#!/usr/bin/env bash
# Vault bootstrap for two-region-tango (local lab).
# Idempotent: initializes + unseals Vault if needed, then writes the lab
# secrets/policy/AppRole and pushes the ESO AppRole bootstrap secret to both clusters.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
VAULT_CONTAINER="tango-vault"
CLUSTERS=(region-a region-b)

get_env() { grep -E "^${1}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true; }
set_env() {
  if grep -qE "^${1}=" "$ENV_FILE"; then
    sed -i "s|^${1}=.*|${1}=${2}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"
  fi
}

docker_vault() {
  docker exec -e VAULT_ADDR=http://127.0.0.1:8200 "$VAULT_CONTAINER" vault "$@"
}

vault_exec() {
  docker exec -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="${VAULT_ROOT_TOKEN:-}" "$VAULT_CONTAINER" vault "$@"
}

echo "== waiting for Vault API =="
ready=0
for _ in $(seq 1 30); do
  rc=0
  docker_vault status >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then
    ready=1
    break
  fi
  sleep 1
done
[ "$ready" -eq 1 ] || { echo "ERROR: Vault API not reachable in container '$VAULT_CONTAINER'"; exit 1; }

status_json="$(docker_vault status -format=json 2>/dev/null || true)"
initialized="$(printf '%s' "$status_json" | jq -r '.initialized')"

if [ "$initialized" != "true" ]; then
  echo "== initializing Vault (1 key share) =="
  init_json="$(docker_vault operator init -key-shares=1 -key-threshold=1 -format=json)"
  unseal_key="$(printf '%s' "$init_json" | jq -r '.unseal_keys_b64[0]')"
  root_token="$(printf '%s' "$init_json" | jq -r '.root_token')"
  set_env VAULT_UNSEAL_KEY "$unseal_key"
  set_env VAULT_ROOT_TOKEN "$root_token"
  echo "   initialized; unseal key + root token saved to .env (secret zero, gitignored)"
fi

VAULT_UNSEAL_KEY="$(get_env VAULT_UNSEAL_KEY)"
VAULT_ROOT_TOKEN="$(get_env VAULT_ROOT_TOKEN)"
if [ -z "$VAULT_UNSEAL_KEY" ] || [ -z "$VAULT_ROOT_TOKEN" ]; then
  echo "ERROR: VAULT_UNSEAL_KEY / VAULT_ROOT_TOKEN missing from .env (Vault was initialized elsewhere?)"
  exit 1
fi

sealed="$( (docker_vault status -format=json 2>/dev/null || true) | jq -r '.sealed')"
if [ "$sealed" = "true" ]; then
  echo "== unsealing Vault =="
  docker_vault operator unseal "$VAULT_UNSEAL_KEY" >/dev/null
fi
sealed="$( (docker_vault status -format=json 2>/dev/null || true) | jq -r '.sealed')"
[ "$sealed" = "false" ] || { echo "ERROR: Vault is still sealed"; exit 1; }

echo "== configuring KV v2, policy, AppRole =="
if ! vault_exec secrets list -format=json | jq -e 'has("secret/")' >/dev/null; then
  vault_exec secrets enable -path=secret -version=2 kv >/dev/null
fi
vault_exec policy write tango-eso /vault/policies/eso-policy.hcl >/dev/null
if ! vault_exec auth list -format=json | jq -e 'has("approle/")' >/dev/null; then
  vault_exec auth enable approle >/dev/null
fi

# Local UI login via userpass (admin policy, full access - lab only)
vault_exec policy write tango-admin /vault/policies/admin-policy.hcl >/dev/null
if ! vault_exec auth list -format=json | jq -e 'has("userpass/")' >/dev/null; then
  vault_exec auth enable userpass >/dev/null
fi
ui_user="$(get_env VAULT_UI_USER)"
if [ -z "$ui_user" ]; then ui_user="admin"; set_env VAULT_UI_USER "$ui_user"; fi
ui_password="$(get_env VAULT_UI_PASSWORD)"
if [ -z "$ui_password" ]; then ui_password="admin"; set_env VAULT_UI_PASSWORD "$ui_password"; fi
vault_exec write "auth/userpass/users/$ui_user" \
  password="$ui_password" \
  policies=tango-admin >/dev/null
echo "   UI login ready: username '$ui_user' (userpass, policy tango-admin); see .env VAULT_UI_PASSWORD"
vault_exec write auth/approle/role/tango-eso \
  token_policies=tango-eso \
  token_ttl=1h \
  token_max_ttl=4h \
  secret_id_ttl=0 \
  secret_id_num_uses=0 >/dev/null

echo "== writing secrets to secret/tango/* =="
access_key="$(get_env GARAGE_S3_ACCESS_KEY_ID)"
secret_key="$(get_env GARAGE_S3_SECRET_ACCESS_KEY)"
s3_region="$(get_env GARAGE_S3_REGION)"
[ -n "$s3_region" ] || s3_region="garage"
vault_exec kv put secret/tango/garage \
  ACCESS_KEY_ID="$access_key" \
  ACCESS_SECRET_KEY="$secret_key" \
  REGION="$s3_region" >/dev/null

# Umami app secrets: generated and owned by Vault (kept if they already exist)
if vault_exec kv get -field=APP_SECRET secret/tango/umami >/dev/null 2>&1; then
  echo "   secret/tango/umami already exists - keeping existing values"
else
  vault_exec kv put secret/tango/umami \
    APP_SECRET="$(openssl rand -hex 32)" \
    TWO_FACTOR_ENCRYPTION_KEY="$(openssl rand -hex 32)" >/dev/null
  echo "   generated APP_SECRET + TWO_FACTOR_ENCRYPTION_KEY in Vault"
fi

echo "== ensuring Argo CD admin credentials in secret/tango/argocd =="
if vault_exec kv get -field=admin_password secret/tango/argocd >/dev/null 2>&1; then
  echo "   secret/tango/argocd already exists - keeping existing values"
else
  argo_pw="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)"
  argo_hash="$(docker run --rm httpd:2.4-alpine htpasswd -nbBC 10 "" "$argo_pw" | tr -d ':\n' | sed 's/$2y/$2a/')"
  argo_mtime="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  vault_exec kv put secret/tango/argocd \
    admin_username=admin \
    admin_password="$argo_pw" \
    admin_password_bcrypt="$argo_hash" \
    admin_password_mtime="$argo_mtime" >/dev/null
  echo "   generated Argo CD admin password (bcrypt hash stored in Vault)"
fi

echo "== syncing namespaces + AppRole bootstrap secret into both clusters =="
role_id="$(vault_exec read -field=role_id auth/approle/role/tango-eso/role-id)"
secret_id="$(vault_exec write -f -field=secret_id auth/approle/role/tango-eso/secret-id)"

for c in "${CLUSTERS[@]}"; do
  ctx="k3d-$c"
  for ns in external-secrets database umami; do
    kubectl --context "$ctx" create namespace "$ns" --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null
  done
  kubectl --context "$ctx" -n external-secrets create secret generic vault-approle \
    --from-literal=role-id="$role_id" \
    --from-literal=secret-id="$secret_id" \
    --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null
  echo "   $ctx: namespaces external-secrets, database, umami + secret external-secrets/vault-approle applied"
done

echo "Vault bootstrap complete."
echo "  Vault UI: http://127.0.0.1:8200 (root token in .env)"
