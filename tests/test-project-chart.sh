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

CHART="charts/project"
echo "=== Task 2.1: charts/project Tests ==="

assert_ok "charts/project/Chart.yaml exists" test -f "$CHART/Chart.yaml"

if [[ -f "$CHART/Chart.yaml" ]]; then
  assert_ok "helm lint passes on charts/project defaults" helm lint "$CHART"

  # 1. Recreate + envFromKeys + secretRef mode (SOPS / manual: zero ExternalSecret/ClusterSecretStore!)
  VALS_SOPS="$TMP_DIR/sops-worker.yaml"
  cat > "$VALS_SOPS" <<'EOF'
projectName: worker-demo
secrets:
  mode: secretRef
infisical:
  projectSlug: should-not-render-when-secretRef
imagePullSecret:
  enabled: false
services:
  bot:
    strategy: Recreate
    image:
      repository: ghcr.io/example/bot
      tag: sha-1234567
    envFromSecrets:
      - bot-secrets
    envFromKeys:
      DATABASE_URL:
        secretName: db-creds
        key: uri
    podSecurityContext:
      runAsNonRoot: true
      fsGroup: 1000
    securityContext:
      allowPrivilegeEscalation: false
EOF

  RENDER_SOPS="$TMP_DIR/render-sops.yaml"
  assert_ok "charts/project lints with SOPS secretRef + Recreate + envFromKeys" \
    helm lint "$CHART" -f "$VALS_SOPS"
  helm template worker-demo "$CHART" -n worker-demo -f "$VALS_SOPS" > "$RENDER_SOPS"

  assert_ok "secretRef mode passes kubeconform" \
    kubeconform -strict -ignore-missing-schemas "$RENDER_SOPS" >/dev/null
  assert_ok "secretRef mode skips ClusterSecretStore and ExternalSecret" \
    bash -c "! grep -qE 'kind: (ClusterSecretStore|ExternalSecret)' '$RENDER_SOPS'"
  assert_ok "Recreate strategy rendered cleanly" \
    bash -c "grep -Fq 'type: Recreate' '$RENDER_SOPS'"
  assert_ok "envFromKeys injects secretKeyRef DATABASE_URL -> db-creds.uri" \
    bash -c "grep -Fq 'name: DATABASE_URL' '$RENDER_SOPS' && grep -Fq 'name: \"db-creds\"' '$RENDER_SOPS' && grep -Fq 'key: \"uri\"' '$RENDER_SOPS'"
  assert_ok "podSecurityContext and container securityContext rendered cleanly" \
    bash -c "grep -Fq 'fsGroup: 1000' '$RENDER_SOPS' && grep -Fq 'allowPrivilegeEscalation: false' '$RENDER_SOPS'"

  # 2. Canary / A-B routing via TraefikService + IngressRoute + Certificate (including replicas=0, weight=0, env override, cookieMatch, paths, custom middlewares)
  VALS_CANARY="$TMP_DIR/canary.yaml"
  cat > "$VALS_CANARY" <<'EOF'
projectName: web-prod
secrets:
  mode: external-secrets
infisical:
  projectSlug: web-prod
services:
  web:
    image:
      repository: ghcr.io/example/web
      tag: v1.0.0
    env:
      LOG_LEVEL: info
      APP_MODE: stable
    ports:
      - name: http
        containerPort: 3000
      - name: admin
        containerPort: 3001
    canary:
      enabled: true
      replicas: 0
      weight: 0
      image:
        tag: v1.1.0-rc1
      env:
        LOG_LEVEL: debug
      headerMatch:
        name: X-Canary
        value: always
      cookieMatch:
        name: canary
        value: "1"
    ingress:
      enabled: true
      clusterIssuer: letsencrypt-http
      middlewares: "kube-system-rate-limit@kubernetescrd"
      annotations:
        example.com/custom: "yes"
      hosts:
        - host: app.example.com
          paths:
            - path: /admin
              pathType: Prefix
              port: 3001
            - path: /
              pathType: Prefix
              port: 3000
EOF

  RENDER_CANARY="$TMP_DIR/render-canary.yaml"
  assert_ok "charts/project lints with Canary / A-B enabled (replicas=0, weight=0, custom paths/middlewares)" \
    helm lint "$CHART" -f "$VALS_CANARY"
  helm template web-prod "$CHART" -n web-prod -f "$VALS_CANARY" > "$RENDER_CANARY"
  assert_ok "canary manifests pass kubeconform" \
    kubeconform -strict -ignore-missing-schemas "$RENDER_CANARY" >/dev/null
  assert_ok "canary respects replicas: 0 and weight: 0 (100/0 split, NOT falsy defaults)" \
    bash -c "
      ruby -ryaml -e '
        docs = YAML.load_stream(File.read(ARGV[0]))
        can_dep = docs.find { |d| d && d[\"kind\"] == \"Deployment\" && d.dig(\"metadata\", \"name\") == \"web-canary\" }
        abort \"missing web-canary Deployment\" unless can_dep
        abort \"replicas != 0: #{can_dep.dig(\"spec\", \"replicas\")}\" unless can_dep.dig(\"spec\", \"replicas\") == 0
        envs = can_dep.dig(\"spec\", \"template\", \"spec\", \"containers\", 0, \"env\")
        log_levels = envs.select { |e| e[\"name\"] == \"LOG_LEVEL\" }
        abort \"duplicate/wrong LOG_LEVEL env: #{log_levels}\" unless log_levels.size == 1 && log_levels[0][\"value\"] == \"debug\"
        ts = docs.find { |d| d && d[\"kind\"] == \"TraefikService\" && d.dig(\"metadata\", \"name\") == \"web-weighted\" }
        weights = ts.dig(\"spec\", \"weighted\", \"services\").map { |s| [s[\"name\"], s[\"weight\"]] }.to_h
        abort \"wrong weights: #{weights}\" unless weights[\"web\"] == 100 && weights[\"web-canary\"] == 0
        ir = docs.find { |d| d && d[\"kind\"] == \"IngressRoute\" }
        abort \"missing ingress annotation on IngressRoute\" unless ir.dig(\"metadata\", \"annotations\", \"example.com/custom\") == \"yes\"
        mws = ir.dig(\"spec\", \"routes\", 0, \"middlewares\")
        abort \"expected rate-limit middleware, got #{mws}\" unless mws&.any? { |m| m[\"name\"] == \"rate-limit\" && m[\"namespace\"] == \"kube-system\" }
        matches = ir.dig(\"spec\", \"routes\").map { |r| r[\"match\"] }
        abort \"missing PathPrefix(/admin)\" unless matches.any? { |m| m.include?(\"PathPrefix(\`/admin\`)\") }
        abort \"missing cookie matcher\" unless matches.any? { |m| m.include?(\"HeadersRegexp(\`Cookie\`\") && m.include?(\"canary=1\") }
      ' '$RENDER_CANARY'
    "

  # 3. Backward-compatible ESO + CNPG postgres + S3 backup
  VALS_PG="$TMP_DIR/pg.yaml"
  cat > "$VALS_PG" <<'EOF'
projectName: app-db
infisical:
  projectSlug: app-db
imagePullSecret:
  enabled: true
services:
  api:
    image:
      repository: ghcr.io/example/api
      tag: latest
    ports:
      - containerPort: 3000
    envSecret:
      enabled: true
      findAll: true
postgres:
  enabled: true
  backup:
    enabled: true
    bucket: backups
EOF

  RENDER_PG="$TMP_DIR/render-pg.yaml"
  assert_ok "charts/project lints with backward-compatible ESO + CNPG backup" \
    helm lint "$CHART" -f "$VALS_PG"
  helm template app-db "$CHART" -n app-db -f "$VALS_PG" > "$RENDER_PG"
  assert_ok "ESO + CNPG backup manifests pass kubeconform" \
    kubeconform -strict -ignore-missing-schemas "$RENDER_PG" >/dev/null
  assert_ok "renders ClusterSecretStore, ExternalSecret, CNPG Cluster, and ScheduledBackup" \
    bash -c "
      grep -Fq 'kind: ClusterSecretStore' '$RENDER_PG' &&
      grep -Fq 'kind: ExternalSecret' '$RENDER_PG' &&
      grep -Fq 'kind: Cluster' '$RENDER_PG' &&
      grep -Fq 'kind: ScheduledBackup' '$RENDER_PG'
    "
fi

echo "=== Summary: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
