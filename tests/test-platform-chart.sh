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

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== Task 2.2: platform-root & Subcharts Tests ==="

ROOT="charts/platform-root"
SUBCHARTS=(eso-config cert-manager-config traefik-config alloy-config argocd-ingress shared-postgres local-s3)

assert_ok "charts/platform-root/Chart.yaml exists" test -f "$ROOT/Chart.yaml"
for sc in "${SUBCHARTS[@]}"; do
  assert_ok "charts/$sc/Chart.yaml exists" test -f "charts/$sc/Chart.yaml"
done

if [[ -f "$ROOT/Chart.yaml" ]]; then
  assert_ok "helm lint passes on platform-root" helm lint "$ROOT"

  # Profile 1: Personal EU VDS (observability OFF, infisical, sharedPostgres ON, addons ON, NO headlamp in template)
  VALS_PERSONAL="$TMP_DIR/personal.yaml"
  cat > "$VALS_PERSONAL" <<'EOF'
platform:
  repoURL: https://github.com/astakhovaskold/k3s-platform.git
  targetRevision: v1.0.0
server:
  repoURL: git@github.com:example/my-personal-vds.git
  targetRevision: main
ingress:
  domain: cd.example.org
  acmeEmail: ops@example.org
  cloudflareEnabled: true
secrets:
  provider: infisical
  infisical:
    projectSlug: personal-platform
observability:
  enabled: false
sharedPostgres:
  enabled: true
localS3:
  enabled: false
projects:
  enabled: true
addons:
  enabled: true
EOF

  RENDER_PERSONAL="$TMP_DIR/render-personal.yaml"
  assert_ok "platform-root lints with Personal profile" helm lint "$ROOT" -f "$VALS_PERSONAL"
  helm template root "$ROOT" -n argocd -f "$VALS_PERSONAL" > "$RENDER_PERSONAL"

  assert_ok "Personal profile manifests pass kubeconform" \
    kubeconform -strict -ignore-missing-schemas "$RENDER_PERSONAL" >/dev/null
  assert_ok "Personal profile skips Alloy, kube-state-metrics, local-s3, and hardcoded headlamp" \
    bash -c "! grep -Eq 'name: (grafana-alloy|kube-state-metrics|alloy-config|local-s3|headlamp)$' '$RENDER_PERSONAL'"
  assert_ok "Personal profile includes ESO, cert-manager, shared-postgres multi-source, projects, and addons ApplicationSets" \
    bash -c "
      grep -Fq 'name: external-secrets' '$RENDER_PERSONAL' &&
      grep -Fq 'name: shared-postgres' '$RENDER_PERSONAL' &&
      grep -Fq 'charts/shared-postgres' '$RENDER_PERSONAL' &&
      grep -Fq 'name: projects' '$RENDER_PERSONAL' &&
      grep -Fq 'charts/project' '$RENDER_PERSONAL' &&
      grep -Fq 'name: addons' '$RENDER_PERSONAL' &&
      grep -Fq 'path: \"addons/*\"' '$RENDER_PERSONAL'
    "

  # Profile 2: Client Production (observability ON + OTLP, SOPS secrets, Garage localS3 ON, multi-segment pathPrefix)
  VALS_PROD="$TMP_DIR/prod.yaml"
  cat > "$VALS_PROD" <<'EOF'
platform:
  repoURL: https://github.com/astakhovaskold/k3s-platform.git
  targetRevision: v1.0.0
server:
  repoURL: git@github.com:example/client-prod.git
  targetRevision: main
ingress:
  domain: cd.client.example
  acmeEmail: devops@client.example
  cloudflareEnabled: false
secrets:
  provider: sops
observability:
  enabled: true
  clusterName: client-prod
  otlp:
    enabled: true
sharedPostgres:
  enabled: true
localS3:
  enabled: true
  domain: s3.client.example
  webDomains:
    - media.client.example
projects:
  enabled: true
  pathPrefix: clusters/prod/projects
addons:
  enabled: true
EOF

  RENDER_PROD="$TMP_DIR/render-prod.yaml"
  assert_ok "platform-root lints with Client Production profile" helm lint "$ROOT" -f "$VALS_PROD"
  helm template root "$ROOT" -n argocd -f "$VALS_PROD" > "$RENDER_PROD"

  assert_ok "Client Production profile passes kubeconform" \
    kubeconform -strict -ignore-missing-schemas "$RENDER_PROD" >/dev/null
  assert_ok "Client Production SOPS mode skips external-secrets operator and eso-config" \
    bash -c "! grep -Eq 'name: (external-secrets|eso-config)$' '$RENDER_PROD'"
  assert_ok "Client Production propagates secretsMode=secretRef to shared-postgres and projects and avoids index.path.segments 1 hardcode" \
    bash -c "
      grep -Fq 'secrets.mode' '$RENDER_PROD' &&
      grep -Fq 'value: secretRef' '$RENDER_PROD' &&
      grep -Fq 'name: grafana-alloy' '$RENDER_PROD' &&
      grep -Fq 'otelcol.receiver.otlp' '$RENDER_PROD' &&
      grep -Fq 'name: kube-state-metrics' '$RENDER_PROD' &&
      grep -Fq 'name: local-s3' '$RENDER_PROD' &&
      grep -Fq 'media.client.example' '$RENDER_PROD' &&
      grep -Fq 'name: projects-sops' '$RENDER_PROD' &&
      grep -Fq 'name: platform-sops' '$RENDER_PROD' &&
      ! grep -Fq 'index .path.segments 1' '$RENDER_PROD' &&
      grep -Fq '.path.path | dir | base' '$RENDER_PROD'
    "

  # Subchart parity and security assertions
  if [[ -f charts/traefik-config/Chart.yaml ]]; then
    RENDER_TR="$TMP_DIR/traefik.yaml"
    helm template traefik charts/traefik-config > "$RENDER_TR"
    assert_ok "traefik-config includes 127.0.0.1/32 and Cloudflare IPv6 CIDRs" \
      bash -c "grep -Fq '127.0.0.1/32' '$RENDER_TR' && grep -Fq '2400:cb00::/32' '$RENDER_TR' && grep -Fq '2c0f:f248::/32' '$RENDER_TR'"
  fi

  if [[ -f charts/argocd-ingress/Chart.yaml ]]; then
    RENDER_ARGO="$TMP_DIR/argocd-ing.yaml"
    helm template argocd charts/argocd-ingress > "$RENDER_ARGO"
    assert_ok "argocd-ingress preserves middleware order (security-headers,rate-limit)" \
      bash -c "grep -Fq 'kube-system-security-headers@kubernetescrd,kube-system-rate-limit@kubernetescrd' '$RENDER_ARGO'"
  fi

  if [[ -f charts/eso-config/Chart.yaml ]]; then
    RENDER_LB="$TMP_DIR/eso-lockbox.yaml"
    helm template eso charts/eso-config --set provider=yandex-lockbox --set yandexLockbox.authorizedKeySecretName=yc-sa > "$RENDER_LB"
    assert_ok "eso-config supports yandexlockbox ClusterSecretStore" \
      bash -c "grep -Fq 'yandexlockbox:' '$RENDER_LB' && grep -Fq 'yc-sa' '$RENDER_LB'"
  fi

  if [[ -f charts/alloy-config/Chart.yaml ]]; then
    RENDER_ALLOY_SECRETREF="$TMP_DIR/alloy-secretref.yaml"
    helm template alloy charts/alloy-config --set secretsMode=secretRef > "$RENDER_ALLOY_SECRETREF"
    assert_ok "alloy-config skips ExternalSecret when secretsMode=secretRef" \
      bash -c "! grep -Fq 'kind: ExternalSecret' '$RENDER_ALLOY_SECRETREF'"
  fi

  if [[ -f charts/local-s3/Chart.yaml ]]; then
    RENDER_S3="$TMP_DIR/local-s3.yaml"
    helm template local-s3 charts/local-s3 -n storage --set domain=s3.client.example --set 'webDomains={media.client.example}' --set secretsMode=secretRef > "$RENDER_S3"
    assert_ok "local-s3 (Garage) sets secret volume defaultMode 256 (0400), allow_world_readable_secrets, [s3_web], and passes kubeconform" \
      bash -c "
        kubeconform -strict -ignore-missing-schemas '$RENDER_S3' >/dev/null &&
        grep -Fq 'dxflrs/garage' '$RENDER_S3' &&
        grep -Fq 'replication_factor = 1' '$RENDER_S3' &&
        grep -Fq 'allow_world_readable_secrets = true' '$RENDER_S3' &&
        grep -Fq '[s3_web]' '$RENDER_S3' &&
        grep -Fq 'containerPort: 3902' '$RENDER_S3' &&
        grep -Fq 'name: local-s3-web-ingress' '$RENDER_S3' &&
        grep -Fq 'media.client.example' '$RENDER_S3' &&
        grep -Fq 'defaultMode: 256' '$RENDER_S3' &&
        grep -Fq 's3.client.example' '$RENDER_S3'
      "
  fi

  echo "=== Docs & Examples Verification ==="
  assert_ok "LICENSE and docs files exist" \
    bash -c "test -f LICENSE && test -f docs/server-bootstrap.md && test -f docs/charts-reference.md"
    assert_ok "examples/personal-server and examples/client-prod-sops lint and validate with kubeconform" \
    bash -c "
      helm lint '$ROOT' -f examples/personal-server/values.yaml >/dev/null &&
      helm template personal '$ROOT' -f examples/personal-server/values.yaml | kubeconform -strict -ignore-missing-schemas >/dev/null &&
      helm lint '$ROOT' -f examples/client-prod-sops/values.yaml >/dev/null &&
      helm template client '$ROOT' -f examples/client-prod-sops/values.yaml | kubeconform -strict -ignore-missing-schemas >/dev/null &&
      helm lint charts/project -f examples/client-prod-sops/projects/storefront/values.yaml --set secrets.mode=secretRef >/dev/null &&
      helm template storefront charts/project -n storefront -f examples/client-prod-sops/projects/storefront/values.yaml --set secrets.mode=secretRef | kubeconform -strict -ignore-missing-schemas >/dev/null
    "

  VALS_BASIC_OBS="$TMP_DIR/basic-obs.yaml"
  cat > "$VALS_BASIC_OBS" <<'EOF'
platform:
  repoURL: https://github.com/astakhovaskold/k3s-platform.git
  targetRevision: v1.0.2
server:
  repoURL: git@github.com:example/my-vds.git
  targetRevision: main
ingress:
  domain: cd.example.org
  acmeEmail: ops@example.org
observability:
  enabled: true
  clusterName: basic-vds
  scrapeInterval: "60s"
  nodeMetricsMode: basic
  kubeStateMetrics:
    enabled: false
  appMetrics:
    enabled: false
  logs:
    enabled: false
EOF
  RENDER_BASIC_OBS="$TMP_DIR/render-basic-obs.yaml"
  assert_ok "platform-root lints with basic VDS-only observability mode" helm lint "$ROOT" -f "$VALS_BASIC_OBS"
  helm template basic "$ROOT" -n argocd -f "$VALS_BASIC_OBS" > "$RENDER_BASIC_OBS"
  assert_ok "basic VDS-only observability uses prometheus.relabel.node_basic and omits KSM, app_metrics, and loki" \
    bash -c "
      kubeconform -strict -ignore-missing-schemas '$RENDER_BASIC_OBS' >/dev/null &&
      grep -Fq 'name: grafana-alloy' '$RENDER_BASIC_OBS' &&
      grep -Fq 'prometheus.relabel \"node_basic\"' '$RENDER_BASIC_OBS' &&
      grep -Fq 'device_exclude' '$RENDER_BASIC_OBS' &&
      ! grep -Fq 'name: kube-state-metrics' '$RENDER_BASIC_OBS' &&
      ! grep -Fq 'prometheus.scrape \"app_metrics\"' '$RENDER_BASIC_OBS' &&
      ! grep -Fq 'loki.source.kubernetes' '$RENDER_BASIC_OBS'
    "
fi

echo "=== Summary: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
