#!/usr/bin/env bash
set -euo pipefail

TEMPLATE="cloud-init/cloud-init.yml.tmpl"
ENV_FILE=".env.bootstrap"
OUTPUT=".build/user-data.yml"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --template) TEMPLATE="$2"; shift 2 ;;
    --env) ENV_FILE="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ -f "$TEMPLATE" ]] || { echo "ERROR: Template not found: $TEMPLATE" >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "ERROR: Env file not found: $ENV_FILE" >&2; exit 1; }

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

PROFILE="${PROFILE:-personal}"
SECRETS_PROVIDER="${SECRETS_PROVIDER:-infisical}"
ADMIN_USER="${ADMIN_USER:-developer}"
SERVER_REPO_REVISION="${SERVER_REPO_REVISION:-main}"
PLATFORM_REPO_URL="${PLATFORM_REPO_URL:-https://github.com/astakhovaskold/k3s-platform.git}"
PLATFORM_REVISION="${PLATFORM_REVISION:-v1.0.0}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.12}"
K3S_VERSION="${K3S_VERSION:-v1.32.5+k3s1}"
SWAP_SIZE="${SWAP_SIZE:-2G}"

case "$PROFILE" in
  personal)
    ENABLE_TAILSCALE="${ENABLE_TAILSCALE:-true}"
    EXPOSE_POSTGRES_PORT="${EXPOSE_POSTGRES_PORT:-true}"
    ;;
  production)
    ENABLE_TAILSCALE="${ENABLE_TAILSCALE:-false}"
    EXPOSE_POSTGRES_PORT="${EXPOSE_POSTGRES_PORT:-false}"
    ;;
  *)
    echo "ERROR: Unsupported PROFILE '$PROFILE' (expected personal or production)" >&2
    exit 1
    ;;
esac

case "$SECRETS_PROVIDER" in
  infisical|sops|yandex-lockbox) ;;
  *)
    echo "ERROR: Unsupported SECRETS_PROVIDER '$SECRETS_PROVIDER' (expected infisical, sops, or yandex-lockbox)" >&2
    exit 1
    ;;
esac

for var in ADMIN_USER GIT_SSH_PRIVATE_KEY_FILE ARGOCD_DOMAIN SERVER_REPO_URL; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: Missing required bootstrap variable: $var" >&2
    exit 1
  fi
done

for var in ADMIN_USER ARGOCD_DOMAIN SERVER_REPO_URL SERVER_REPO_REVISION PLATFORM_REPO_URL PLATFORM_REVISION ARGOCD_CHART_VERSION K3S_VERSION SWAP_SIZE; do
  if [[ "${!var}" == *$'\n'* ]]; then
    echo "ERROR: Variable $var must be single-line" >&2
    exit 1
  fi
done

if ! [[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  echo "ERROR: Invalid ADMIN_USER: $ADMIN_USER" >&2
  exit 1
fi

escape_yaml_dq() {
  local val="$1"
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  printf '%s' "$val"
}

ADMIN_SSH_PUBLIC_KEYS_BLOCK=""
if [[ -n "${ADMIN_SSH_PUBLIC_KEYS:-}" ]]; then
  while IFS= read -r key_line; do
    key_line="${key_line%$'\r'}"
    [[ -z "${key_line//[[:space:]]/}" || "$key_line" =~ ^[[:space:]]*# ]] && continue
    ADMIN_SSH_PUBLIC_KEYS_BLOCK+="      - \"$(escape_yaml_dq "$key_line")\""$'\n'
  done <<< "$ADMIN_SSH_PUBLIC_KEYS"
  ADMIN_SSH_PUBLIC_KEYS_BLOCK="${ADMIN_SSH_PUBLIC_KEYS_BLOCK%$'\n'}"
elif [[ -n "${ADMIN_SSH_PUBLIC_KEY:-}" ]]; then
  if [[ "$ADMIN_SSH_PUBLIC_KEY" == *$'\n'* ]]; then
    echo "ERROR: Singular ADMIN_SSH_PUBLIC_KEY must be single-line; use ADMIN_SSH_PUBLIC_KEYS for multiple keys" >&2
    exit 1
  fi
  ADMIN_SSH_PUBLIC_KEYS_BLOCK="$(printf '      - "%s"' "$(escape_yaml_dq "${ADMIN_SSH_PUBLIC_KEY%$'\r'}")")"
else
  echo "ERROR: Missing ADMIN_SSH_PUBLIC_KEYS or ADMIN_SSH_PUBLIC_KEY" >&2
  exit 1
fi

[[ -n "$ADMIN_SSH_PUBLIC_KEYS_BLOCK" ]] || { echo "ERROR: No valid SSH public keys resolved" >&2; exit 1; }

KEY_PATH="${GIT_SSH_PRIVATE_KEY_FILE/#\~/$HOME}"
[[ -f "$KEY_PATH" ]] || { echo "ERROR: GIT_SSH_PRIVATE_KEY_FILE not found: $KEY_PATH" >&2; exit 1; }
KEY_CONTENT="$(tr -d '\r' < "$KEY_PATH")"
[[ -n "${KEY_CONTENT//[$'\t\r\n ']}" ]] || { echo "ERROR: GIT_SSH_PRIVATE_KEY_FILE is empty: $KEY_PATH" >&2; exit 1; }

if grep -q "PUBLIC KEY" <<< "$KEY_CONTENT" || [[ "$KEY_CONTENT" == ssh-ed25519\ * ]] || [[ "$KEY_CONTENT" == ssh-rsa\ * ]] || [[ "$KEY_CONTENT" == ecdsa-sha2-* ]]; then
  echo "ERROR: GIT_SSH_PRIVATE_KEY_FILE appears to be a public key, expected private key: $KEY_PATH" >&2
  exit 1
fi

GIT_SSH_PRIVATE_KEY_INDENTED="$(tr -d '\r' < "$KEY_PATH" | sed 's/^/          /')"

EXTRA_NAMESPACES="# sops mode skips external-secrets namespace"
ARGOCD_KSOPS_CM="# standard kustomize"
ARGOCD_KSOPS_REPOSERVER="# standard repoServer"
EXTRA_BOOTSTRAP_SECRETS="# no external-secrets credentials needed"

if [[ "$SECRETS_PROVIDER" != "sops" ]]; then
  EXTRA_NAMESPACES=$(cat <<'EOF'
---
      apiVersion: v1
      kind: Namespace
      metadata:
        name: external-secrets
EOF
)
fi

case "$SECRETS_PROVIDER" in
  infisical)
    for var in INFISICAL_CLIENT_ID INFISICAL_CLIENT_SECRET; do
      [[ -n "${!var:-}" ]] || { echo "ERROR: Missing required variable for infisical: $var" >&2; exit 1; }
      [[ "${!var}" != *$'\n'* ]] || { echo "ERROR: Variable $var must be single-line" >&2; exit 1; }
    done
    CID_ESC="$(escape_yaml_dq "$INFISICAL_CLIENT_ID")"
    CSEC_ESC="$(escape_yaml_dq "$INFISICAL_CLIENT_SECRET")"
    EXTRA_BOOTSTRAP_SECRETS=$(cat <<EOF
---
      apiVersion: v1
      kind: Secret
      metadata:
        name: infisical-credentials
        namespace: external-secrets
      stringData:
        clientId: "${CID_ESC}"
        clientSecret: "${CSEC_ESC}"
EOF
)
    ;;
  sops)
    [[ -n "${SOPS_AGE_KEY_FILE:-}" ]] || { echo "ERROR: Missing SOPS_AGE_KEY_FILE for SECRETS_PROVIDER=sops" >&2; exit 1; }
    AGE_PATH="${SOPS_AGE_KEY_FILE/#\~/$HOME}"
    [[ -f "$AGE_PATH" ]] || { echo "ERROR: SOPS_AGE_KEY_FILE not found: $AGE_PATH" >&2; exit 1; }
    grep -q "AGE-SECRET-KEY-" "$AGE_PATH" || { echo "ERROR: SOPS_AGE_KEY_FILE missing AGE-SECRET-KEY-: $AGE_PATH" >&2; exit 1; }
    AGE_INDENTED="$(tr -d '\r' < "$AGE_PATH" | sed 's/^/          /')"
    EXTRA_BOOTSTRAP_SECRETS=$(cat <<EOF
---
      apiVersion: v1
      kind: Secret
      metadata:
        name: sops-age-key
        namespace: argocd
      stringData:
        keys.txt: |
${AGE_INDENTED}
EOF
)
    ARGOCD_KSOPS_CM=$(cat <<'EOF'
cm:
              kustomize.buildOptions: "--enable-alpha-plugins --enable-exec"
EOF
)
    ARGOCD_KSOPS_REPOSERVER=$(cat <<'EOF'
env:
              - name: SOPS_AGE_KEY_FILE
                value: /sops/age/keys.txt
              - name: XDG_CONFIG_HOME
                value: /tmp/.config
            initContainers:
              - name: install-ksops
                image: viaductoss/ksops:v4.3.2
                command: ["/bin/sh", "-c"]
                args:
                  - mkdir -p /custom-tools/plugin/viaduct.ai/v1/ksops && cp /ksops /custom-tools/ksops && cp /ksops /custom-tools/plugin/viaduct.ai/v1/ksops/ksops && cp /kustomize /custom-tools/kustomize
                volumeMounts:
                  - mountPath: /custom-tools
                    name: custom-tools
            volumeMounts:
              - mountPath: /usr/local/bin/kustomize
                name: custom-tools
                subPath: kustomize
              - mountPath: /usr/local/bin/ksops
                name: custom-tools
                subPath: ksops
              - mountPath: /tmp/.config/kustomize/plugin
                name: custom-tools
                subPath: plugin
              - mountPath: /sops/age
                name: sops-age-key
                readOnly: true
            volumes:
              - name: custom-tools
                emptyDir: {}
              - name: sops-age-key
                secret:
                  secretName: sops-age-key
EOF
)
    ;;
  yandex-lockbox)
    [[ -n "${YANDEX_LOCKBOX_SA_KEY_FILE:-}" ]] || { echo "ERROR: Missing YANDEX_LOCKBOX_SA_KEY_FILE for SECRETS_PROVIDER=yandex-lockbox" >&2; exit 1; }
    YC_PATH="${YANDEX_LOCKBOX_SA_KEY_FILE/#\~/$HOME}"
    [[ -f "$YC_PATH" ]] || { echo "ERROR: YANDEX_LOCKBOX_SA_KEY_FILE not found: $YC_PATH" >&2; exit 1; }
    YC_INDENTED="$(tr -d '\r' < "$YC_PATH" | sed 's/^/          /')"
    EXTRA_BOOTSTRAP_SECRETS=$(cat <<EOF
---
      apiVersion: v1
      kind: Secret
      metadata:
        name: yandex-lockbox-credentials
        namespace: external-secrets
      stringData:
        authorized-key: |
${YC_INDENTED}
EOF
)
    ;;
esac

UFW_OPTIONAL_RULES=""
if [[ "$EXPOSE_POSTGRES_PORT" == "true" ]]; then
  UFW_OPTIONAL_RULES+="  - ufw allow 5432/tcp"$'\n'
fi
if [[ "$ENABLE_TAILSCALE" == "true" ]]; then
  UFW_OPTIONAL_RULES+="  - ufw allow in on tailscale0"$'\n'
  UFW_OPTIONAL_RULES+="  - ufw allow 41641/udp"$'\n'
fi
UFW_OPTIONAL_RULES="${UFW_OPTIONAL_RULES%$'\n'}"

ARGOCD_DOMAIN_ESC="$(escape_yaml_dq "$ARGOCD_DOMAIN")"
SERVER_REPO_URL_ESC="$(escape_yaml_dq "$SERVER_REPO_URL")"
SERVER_REPO_REVISION_ESC="$(escape_yaml_dq "$SERVER_REPO_REVISION")"
PLATFORM_REPO_URL_ESC="$(escape_yaml_dq "$PLATFORM_REPO_URL")"
PLATFORM_REVISION_ESC="$(escape_yaml_dq "$PLATFORM_REVISION")"
ARGOCD_CHART_VERSION_ESC="$(escape_yaml_dq "$ARGOCD_CHART_VERSION")"
K3S_VERSION_ESC="$(escape_yaml_dq "$K3S_VERSION")"

export ADMIN_USER ADMIN_SSH_PUBLIC_KEYS_BLOCK GIT_SSH_PRIVATE_KEY_INDENTED \
  EXTRA_NAMESPACES EXTRA_BOOTSTRAP_SECRETS ARGOCD_KSOPS_CM ARGOCD_KSOPS_REPOSERVER \
  UFW_OPTIONAL_RULES ARGOCD_DOMAIN_ESC SERVER_REPO_URL_ESC SERVER_REPO_REVISION_ESC \
  PLATFORM_REPO_URL_ESC PLATFORM_REVISION_ESC ARGOCD_CHART_VERSION_ESC \
  K3S_VERSION_ESC SWAP_SIZE

mkdir -p "$(dirname "$OUTPUT")"
TMP_OUT="$(mktemp "${OUTPUT}.XXXXXX")"
trap 'rm -f "$TMP_OUT"' EXIT

awk '
function replace_literal(str, pat, rep,    idx, len) {
  len = length(pat)
  while ((idx = index(str, pat)) > 0) {
    str = substr(str, 1, idx - 1) rep substr(str, idx + len)
  }
  return str
}
{
  line = $0
  if (line == "  ${UFW_OPTIONAL_RULES}") {
    if (ENVIRON["UFW_OPTIONAL_RULES"] != "") {
      print ENVIRON["UFW_OPTIONAL_RULES"]
    }
    next
  }
  line = replace_literal(line, "${ADMIN_USER}", ENVIRON["ADMIN_USER"])
  line = replace_literal(line, "${ADMIN_SSH_PUBLIC_KEYS_BLOCK}", ENVIRON["ADMIN_SSH_PUBLIC_KEYS_BLOCK"])
  line = replace_literal(line, "${GIT_SSH_PRIVATE_KEY_INDENTED}", ENVIRON["GIT_SSH_PRIVATE_KEY_INDENTED"])
  line = replace_literal(line, "${EXTRA_NAMESPACES}", ENVIRON["EXTRA_NAMESPACES"])
  line = replace_literal(line, "${EXTRA_BOOTSTRAP_SECRETS}", ENVIRON["EXTRA_BOOTSTRAP_SECRETS"])
  line = replace_literal(line, "${ARGOCD_KSOPS_CM}", ENVIRON["ARGOCD_KSOPS_CM"])
  line = replace_literal(line, "${ARGOCD_KSOPS_REPOSERVER}", ENVIRON["ARGOCD_KSOPS_REPOSERVER"])
  line = replace_literal(line, "${ARGOCD_DOMAIN}", ENVIRON["ARGOCD_DOMAIN_ESC"])
  line = replace_literal(line, "${SERVER_REPO_URL}", ENVIRON["SERVER_REPO_URL_ESC"])
  line = replace_literal(line, "${SERVER_REPO_REVISION}", ENVIRON["SERVER_REPO_REVISION_ESC"])
  line = replace_literal(line, "${PLATFORM_REPO_URL}", ENVIRON["PLATFORM_REPO_URL_ESC"])
  line = replace_literal(line, "${PLATFORM_REVISION}", ENVIRON["PLATFORM_REVISION_ESC"])
  line = replace_literal(line, "${ARGOCD_CHART_VERSION}", ENVIRON["ARGOCD_CHART_VERSION_ESC"])
  line = replace_literal(line, "${K3S_VERSION}", ENVIRON["K3S_VERSION_ESC"])
  line = replace_literal(line, "${SWAP_SIZE}", ENVIRON["SWAP_SIZE"])
  print line
}
' "$TEMPLATE" > "$TMP_OUT"

if grep -qE '\$\{(ADMIN_USER|ADMIN_SSH_PUBLIC_KEYS_BLOCK|GIT_SSH_PRIVATE_KEY_INDENTED|EXTRA_NAMESPACES|EXTRA_BOOTSTRAP_SECRETS|ARGOCD_KSOPS_CM|ARGOCD_KSOPS_REPOSERVER|UFW_OPTIONAL_RULES|ARGOCD_DOMAIN|SERVER_REPO_URL|SERVER_REPO_REVISION|PLATFORM_REPO_URL|PLATFORM_REVISION|ARGOCD_CHART_VERSION|K3S_VERSION|SWAP_SIZE)\}' "$TMP_OUT"; then
  echo "ERROR: Unexpanded bootstrap placeholders remain in rendered output" >&2
  exit 1
fi

if command -v yq >/dev/null 2>&1; then
  yq eval '.' "$TMP_OUT" >/dev/null
elif command -v ruby >/dev/null 2>&1; then
  ruby -ryaml -e '
    root = YAML.load_file(ARGV[0])
    (root["write_files"] || []).each do |wf|
      next unless wf["path"].to_s.end_with?(".yaml")
      YAML.load_stream(wf["content"]).each do |doc|
        next unless doc.is_a?(Hash) && doc.dig("spec", "valuesContent")
        YAML.load(doc.dig("spec", "valuesContent"))
      end
    end
  ' "$TMP_OUT"
fi

chmod 600 "$TMP_OUT"
mv "$TMP_OUT" "$OUTPUT"
chmod 600 "$OUTPUT"
echo "Rendered cloud-init user-data to $OUTPUT (mode 0600)"
