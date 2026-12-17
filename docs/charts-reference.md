# Charts Reference

## 1. `charts/platform-root`

Top-level ArgoCD App-of-Apps chart configured by your private server repository's `values.yaml`.

### Key Configuration Blocks

```yaml
platform:
  repoURL: "https://github.com/astakhovaskold/k3s-platform.git"
  targetRevision: "v1.0.0"

server:
  repoURL: "git@github.com:owner/server-infra.git"
  targetRevision: "main"

ingress:
  domain: "cd.example.com"          # ArgoCD web UI domain
  acmeEmail: "ops@example.com"
  clusterIssuer: "letsencrypt-http" # or letsencrypt-cloudflare (only needed for wildcard/DNS-01)
  cloudflareEnabled: false

secrets:
  provider: "infisical"             # infisical | yandex-lockbox | sops
  infisical:
    hostAPI: "https://app.infisical.com"
    projectSlug: "platform"
    environmentSlug: "prod"

observability:
  enabled: true                     # Set false on personal servers to save ~300-400 MB RAM
  clusterName: "prod-vds"
  nodeMetricsMode: "full"           # full | basic (basic exports only VDS CPU/load/RAM/disk/net)
  kubeStateMetrics:
    enabled: true
  appMetrics:
    enabled: true
  logs:
    enabled: true
  otlp:
    enabled: false                  # Enables Alloy OTLP gRPC (4317) + HTTP (4318) trace receiver

sharedPostgres:
  enabled: false
  valuesPath: "shared-postgres/values.yaml"

localS3:
  enabled: false                    # Deploys lightweight single-node Garage S3
  domain: ""                        # Optional external TLS S3 API endpoint (:3900)
  webDomains: []                    # Optional public static/media domains routed to Garage [s3_web] (:3902)

projects:
  enabled: true
  pathPrefix: "projects"

addons:
  enabled: true
  pathPrefix: "addons"              # Scans server-local addons/* into argocd namespace
```

---

## 2. `charts/project`

Deploys a multi-service application stack under `projects/<app>/values.yaml`.

### Services, Strategies, & Secret Mapping

```yaml
projectName: my-worker

# Optional override; automatically set to secretRef when platform secrets.provider == sops
secrets:
  mode: external-secrets            # external-secrets | secretRef | none

infisical:
  projectSlug: my-worker

imagePullSecret:
  enabled: true

services:
  bot:
    replicas: 1
    strategy: Recreate              # Required for single-session polling bots or RWO PVCs
    image:
      repository: ghcr.io/owner/my-worker
      tag: sha-1234567
    podSecurityContext:
      runAsNonRoot: true
      fsGroup: 1000
    env:
      LOG_LEVEL: info
    envSecret:
      enabled: true
      findAll: true
    envFromSecrets:
      - manual-or-sops-secret
    envFromKeys:
      DATABASE_URL:
        secretName: my-worker-db-app
        key: uri
```

### Canary & A/B Traffic Routing

Enabling `canary.enabled: true` deploys `<service>-canary`, a `cert-manager` `Certificate`, a Traefik weighted `TraefikService`, and an `IngressRoute`:

```yaml
services:
  web:
    image:
      repository: ghcr.io/owner/web
      tag: v1.0.0
    ports:
      - name: http
        containerPort: 3000
    canary:
      enabled: true
      replicas: 1
      weight: 10                    # 90% stable / 10% canary (set 0 for header/cookie-only routing)
      image:
        tag: v1.1.0-rc1
      env:
        NEXT_PUBLIC_EXPERIMENT: "b"
      headerMatch:
        name: X-Canary
        value: always
      cookieMatch:
        name: ab_group
        value: canary
    ingress:
      enabled: true
      hosts:
        - host: app.example.com
```

### Per-Project CloudNativePG & S3 Backups

See `postgres.*` in [charts/project/values.yaml](../charts/project/values.yaml). Supports automated S3 WAL archiving + `ScheduledBackup` (`postgres.backup.enabled: true`) and declarative disaster-recovery bootstrapping (`postgres.recovery.enabled: true`) across servers.

---

## 3. `charts/local-s3` (Garage)

Lightweight single-node S3 object storage (`dxflrs/garage:v2.6.0`, SQLite metadata, `replication_factor = 1`, ports `3900` S3 API / `3902` S3 Web / `3903` Admin API).

### Secrets Expected (`storage/garage-secrets`)
- In `infisical` / ESO mode: create `GARAGE_RPC_SECRET` (`openssl rand -hex 32`) and `GARAGE_ADMIN_TOKEN` (`openssl rand -base64 32`) in your platform secrets store.
- In `sops` mode: deploy an encrypted `Secret/garage-secrets` in namespace `storage` with keys `rpc-secret` and `admin-token` under `sops-platform/storage/`.

### One-Time Bucket & Key Setup

After `local-s3-0` enters `Running`:

```bash
kubectl -n storage exec local-s3-0 -- /garage status
# Note the Node ID (first column), then assign layout & create bucket/key:
kubectl -n storage exec local-s3-0 -- /garage layout assign -z dc1 -c 10G <NODE_ID>
kubectl -n storage exec local-s3-0 -- /garage layout apply --version 1
kubectl -n storage exec local-s3-0 -- /garage bucket create app-media
kubectl -n storage exec local-s3-0 -- /garage key create app-key
kubectl -n storage exec local-s3-0 -- /garage bucket allow --read --write app-media --key app-key

# Optional: expose public GET access via Garage [s3_web] (port 3902) on a custom domain in webDomains:
kubectl -n storage exec local-s3-0 -- /garage bucket alias app-media media.example.com
kubectl -n storage exec local-s3-0 -- /garage bucket website --allow app-media
```

---

## 4. Server-Local Add-ons (`addons/*`)

Cluster-specific UIs (Headlamp, self-hosted Infisical, GitLab, n8n) do **not** belong in `k3s-platform`. When `addons.enabled: true`, ArgoCD scans `addons/*` (excluding `addons/_*`) inside your private server repository and applies every folder into namespace `argocd` (or custom `addons.destinationNamespace`). Placing a standalone ArgoCD `Application` YAML in `addons/<tool>/application.yaml` lets each server pull any external Helm chart independently.
