#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PASS=0
FAIL=0

assert_ok() {
  local desc="$1"
  shift
  if "$@"; then
    echo "PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $desc" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_fail() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "FAIL (expected failure): $desc" >&2
    FAIL=$((FAIL + 1))
  else
    echo "PASS: $desc"
    PASS=$((PASS + 1))
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== Task 2.3: cloud-init Presets & Renderer Tests ==="

assert_ok "cloud-init template exists" test -f cloud-init/cloud-init.yml.tmpl
assert_ok "render-cloud-init.sh exists" test -f scripts/render-cloud-init.sh
assert_ok ".env.bootstrap.example exists" test -f templates/.env.bootstrap.example

if [[ -f cloud-init/cloud-init.yml.tmpl && -f scripts/render-cloud-init.sh ]]; then
  assert_ok "template parameterizes host keys, domain, and repo URL cleanly" \
    bash -c "grep -Fq '\${ADMIN_SSH_PUBLIC_KEYS_BLOCK}' cloud-init/cloud-init.yml.tmpl && grep -Fq '\${ARGOCD_DOMAIN}' cloud-init/cloud-init.yml.tmpl && grep -Fq '\${SERVER_REPO_URL}' cloud-init/cloud-init.yml.tmpl && ! grep -Eq 'ssh-(rsa|ed25519) AAAA' cloud-init/cloud-init.yml.tmpl"

  KEY_FILE="$TMP_DIR/deploy_key"
  cat > "$KEY_FILE" <<'EOF'
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACBTestFakeKeyDataLineTwoForMultilineIndentationCheck123456
-----END OPENSSH PRIVATE KEY-----
EOF

  PUB_KEY_FILE="$TMP_DIR/deploy_key.pub"
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest admin@example" > "$PUB_KEY_FILE"

  AGE_FILE="$TMP_DIR/age.key"
  cat > "$AGE_FILE" <<'EOF'
# created: 2026-12-16
# public key: age1testpublickeyxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
AGE-SECRET-KEY-1TESTSECRETKEYXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
EOF

  YC_FILE="$TMP_DIR/yc-sa.json"
  cat > "$YC_FILE" <<'EOF'
{"id":"aje123","service_account_id":"aje456","private_key":"-----BEGIN PRIVATE KEY-----\nTEST\n-----END PRIVATE KEY-----\n"}
EOF

  # 1. Personal + Infisical (multiline ADMIN_SSH_PUBLIC_KEYS + ${K3S_LITERAL} in secret must NOT false-positive!)
  ENV_PERSONAL="$TMP_DIR/personal.env"
  cat > "$ENV_PERSONAL" <<EOF
PROFILE="personal"
SECRETS_PROVIDER="infisical"
ADMIN_USER="ops"
ADMIN_SSH_PUBLIC_KEYS="
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest1 ops@laptop
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest2 ops@backup
"
GIT_SSH_PRIVATE_KEY_FILE="$KEY_FILE"
INFISICAL_CLIENT_ID="client-123"
INFISICAL_CLIENT_SECRET='sec-&-\-\${K3S_LITERAL}-456'
ARGOCD_DOMAIN="cd.example.org"
SERVER_REPO_URL="git@github.com:example/my-vds.git"
EOF

  OUT_PERSONAL="$TMP_DIR/user-data-personal.yml"
  assert_ok "render-cloud-init succeeds for personal + infisical with multi-key ADMIN_SSH_PUBLIC_KEYS and literal \${K3S_*} secret" \
    bash scripts/render-cloud-init.sh --env "$ENV_PERSONAL" --output "$OUT_PERSONAL"
  assert_ok "personal user-data has 0600 permissions and valid YAML" \
    bash -c "
      [[ \$(stat -f '%Lp' '$OUT_PERSONAL' 2>/dev/null || stat -c '%a' '$OUT_PERSONAL') == '600' ]] &&
      ruby -ryaml -e 'YAML.load_file(ARGV[0])' '$OUT_PERSONAL'
    "
  assert_ok "personal preset includes both SSH keys, tailscale0, 41641/udp, 5432/tcp, apparmor sysctl, multi-source root-app, and preserves special secret chars" \
    bash -c "
      grep -Fq 'ops@laptop' '$OUT_PERSONAL' &&
      grep -Fq 'ops@backup' '$OUT_PERSONAL' &&
      grep -Fq 'ufw allow in on tailscale0' '$OUT_PERSONAL' &&
      grep -Fq 'ufw allow 41641/udp' '$OUT_PERSONAL' &&
      grep -Fq 'ufw allow 5432/tcp' '$OUT_PERSONAL' &&
      ! grep -E 'ufw allow.*6443' '$OUT_PERSONAL' &&
      grep -Fq 'kernel.apparmor_restrict_unprivileged_unconfined=0' '$OUT_PERSONAL' &&
      grep -Fq 'name: infisical-credentials' '$OUT_PERSONAL' &&
      ! grep -Fq 'sops-age-key' '$OUT_PERSONAL' &&
      grep -Fq 'sec-&-\\\\-\${K3S_LITERAL}-456' '$OUT_PERSONAL' &&
      grep -Fq 'charts/platform-root' '$OUT_PERSONAL' &&
      grep -Fq 'ref: values' '$OUT_PERSONAL'
    "

  # 2. Production + Yandex Lockbox (no tailscale, no public 5432)
  ENV_PROD_YC="$TMP_DIR/prod-yc.env"
  cat > "$ENV_PROD_YC" <<EOF
PROFILE="production"
SECRETS_PROVIDER="yandex-lockbox"
ADMIN_SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest ci@host"
GIT_SSH_PRIVATE_KEY_FILE="$KEY_FILE"
YANDEX_LOCKBOX_SA_KEY_FILE="$YC_FILE"
ARGOCD_DOMAIN="cd.client.example"
SERVER_REPO_URL="git@github.com:example/client-infra.git"
EOF

  OUT_PROD_YC="$TMP_DIR/user-data-prod-yc.yml"
  assert_ok "render-cloud-init succeeds for production + yandex-lockbox" \
    bash scripts/render-cloud-init.sh --env "$ENV_PROD_YC" --output "$OUT_PROD_YC"
  assert_ok "production yandex-lockbox preset injects authorized-key and disables tailscale and port 5432" \
    bash -c "
      ruby -ryaml -e 'YAML.load_file(ARGV[0])' '$OUT_PROD_YC' &&
      grep -Fq 'name: yandex-lockbox-credentials' '$OUT_PROD_YC' &&
      grep -Fq 'service_account_id' '$OUT_PROD_YC' &&
      ! grep -Fq 'tailscale0' '$OUT_PROD_YC' &&
      ! grep -Fq '41641/udp' '$OUT_PROD_YC' &&
      ! grep -Fq '5432/tcp' '$OUT_PROD_YC'
    "

  # 3. Production + SOPS (Age key + KSOPS + XDG_CONFIG_HOME + plugin mount, skips external-secrets namespace & infisical)
  ENV_PROD_SOPS="$TMP_DIR/prod-sops.env"
  cat > "$ENV_PROD_SOPS" <<EOF
PROFILE="production"
SECRETS_PROVIDER="sops"
ADMIN_SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest ops@host"
GIT_SSH_PRIVATE_KEY_FILE="$KEY_FILE"
SOPS_AGE_KEY_FILE="$AGE_FILE"
ARGOCD_DOMAIN="cd.sops.example"
SERVER_REPO_URL="git@github.com:example/sops-client-infra.git"
EOF

  OUT_PROD_SOPS="$TMP_DIR/user-data-prod-sops.yml"
  assert_ok "render-cloud-init succeeds for production + sops" \
    bash scripts/render-cloud-init.sh --env "$ENV_PROD_SOPS" --output "$OUT_PROD_SOPS"
  assert_ok "production sops preset injects sops-age-key, KSOPS, XDG_CONFIG_HOME, plugin mount, skips external-secrets namespace, and parses nested manifests" \
    bash -c "
      ruby -ryaml -e '
        root = YAML.load_file(ARGV[0])
        root[\"write_files\"].each do |wf|
          next unless wf[\"path\"].end_with?(\".yaml\")
          docs = YAML.load_stream(wf[\"content\"])
          docs.each do |d|
            next unless d.is_a?(Hash) && d.dig(\"spec\", \"valuesContent\")
            YAML.load(d.dig(\"spec\", \"valuesContent\"))
          end
        end
      ' '$OUT_PROD_SOPS' &&
      ! grep -Fq 'infisical-credentials' '$OUT_PROD_SOPS' &&
      ! grep -Fq 'name: external-secrets' '$OUT_PROD_SOPS' &&
      grep -Fq 'name: sops-age-key' '$OUT_PROD_SOPS' &&
      grep -Fq 'AGE-SECRET-KEY-' '$OUT_PROD_SOPS' &&
      grep -Fq 'XDG_CONFIG_HOME' '$OUT_PROD_SOPS' &&
      grep -Fq 'viaduct.ai/v1/ksops' '$OUT_PROD_SOPS' &&
      grep -Fq -- '--enable-alpha-plugins --enable-exec' '$OUT_PROD_SOPS' &&
      grep -Fq 'viaductoss/ksops' '$OUT_PROD_SOPS'
    "

  # 4. Negative tests
  ENV_PUB="$TMP_DIR/bad-pub.env"
  sed "s|$KEY_FILE|$PUB_KEY_FILE|" "$ENV_PROD_YC" > "$ENV_PUB"
  assert_fail "rejects public key as GIT_SSH_PRIVATE_KEY_FILE" \
    bash scripts/render-cloud-init.sh --env "$ENV_PUB" --output "$TMP_DIR/fail1.yml"

  ENV_BAD_PROF="$TMP_DIR/bad-prof.env"
  sed 's/PROFILE="production"/PROFILE="invalid"/' "$ENV_PROD_YC" > "$ENV_BAD_PROF"
  assert_fail "rejects unsupported PROFILE value" \
    bash scripts/render-cloud-init.sh --env "$ENV_BAD_PROF" --output "$TMP_DIR/fail2.yml"

  ENV_MULTI_SINGULAR="$TMP_DIR/bad-multi-singular.env"
  cat > "$ENV_MULTI_SINGULAR" <<EOF
ADMIN_SSH_PUBLIC_KEY="ssh-ed25519 AAAA1 a@b
ssh-ed25519 AAAA2 c@d"
GIT_SSH_PRIVATE_KEY_FILE="$KEY_FILE"
INFISICAL_CLIENT_ID="cid"
INFISICAL_CLIENT_SECRET="csec"
ARGOCD_DOMAIN="cd.example.org"
SERVER_REPO_URL="git@github.com:example/x.git"
EOF
  assert_fail "rejects multiline value in singular ADMIN_SSH_PUBLIC_KEY" \
    bash scripts/render-cloud-init.sh --env "$ENV_MULTI_SINGULAR" --output "$TMP_DIR/fail3.yml"
fi

echo "=== Summary: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
