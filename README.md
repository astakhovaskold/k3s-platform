# k3s-platform

Public, version-tagged Helm platform charts and parameterized `cloud-init` templates for declarative single-node `k3s` + `ArgoCD` servers.

Designed so individual server repositories remain **thin, private, and free of boilerplate**: charts live here (`@v1.0.0`), while each server repo holds only `values.yaml`, project definitions (`projects/*`), and cluster-specific add-ons (`addons/*`).

---

## Architecture

```text
  Server Repo (private)                        k3s-platform (public @v1.0.0)
  ├── values.yaml                              ├── charts/platform-root/
  ├── shared-postgres/values.yaml              ├── charts/project/
  ├── addons/<tool>/           ──(ArgoCD)──▶   ├── charts/shared-postgres/
  └── projects/<app>/values.yaml               ├── charts/local-s3/ (Garage)
                                               └── cloud-init/ + scripts/
```

Every `server` repository cleanly declares its profile through feature flags — zero Ansible roles, zero ad-hoc SSH setup, zero copy-pasted chart templates.

---

## Server Profiles

| Feature | Personal Mono-Server (`personal`) | Client Production Server (`production`) |
| :--- | :--- | :--- |
| **Workloads** | Multiple personal apps, bots, workers | Single semantic product stack (API, web, CMS, DB) |
| **Observability** | Off by default (`observability.enabled: false`) | Full Grafana Alloy (logs, node/KSM metrics, optional `otlp` traces) |
| **Secrets Backend** | `infisical` (Cloud or self-hosted) | `infisical`, `yandex-lockbox`, or offline `sops` (Age + KSOPS) |
| **Databases** | `sharedPostgres` (multi-DB CNPG cluster) | `sharedPostgres` or per-project CNPG cluster with S3 backup/recovery |
| **Object Storage** | Optional | Optional lightweight **Garage** (`localS3.enabled: true`) |
| **Traffic Splitting** | `RollingUpdate` / `Recreate` | Built-in **Canary / A-B** (`TraefikService` weights, headers, cookies) |
| **Cluster Add-ons** | Local `addons/*` (e.g. Headlamp UI) | Local `addons/*` or omitted |

---

## Sync Waves (`charts/platform-root`)

1. **Wave -1:** `AppProject` (`platform`, `projects`) and `platform-sops` secrets (when `secrets.provider == "sops"`).
2. **Wave 0:** Core operators — `cert-manager`, `cloudnative-pg`, `traefik-config`, and conditionally `external-secrets` & `kube-state-metrics`.
3. **Wave 1:** `eso-config` (`ClusterSecretStore` for Infisical or Yandex Lockbox).
4. **Wave 2:** `cert-manager-config` (`letsencrypt-http` + optional Cloudflare `DNS-01`), optional `alloy-config`, and `projects-sops`.
5. **Wave 3:** Optional `grafana-alloy`, `argocd-ingress`, `shared-postgres`, `local-s3` (Garage), `projects` `ApplicationSet`, and `addons` `ApplicationSet`.

---

## Thin Server Repository Layout

```text
my-server-infra/
├── values.yaml                  # Server profile config passed via ArgoCD $values
├── bootstrap/root-app.yaml      # ArgoCD multi-source root Application
├── cloud-init/server.env        # Host settings merged with gitignored .env.bootstrap
├── shared-postgres/values.yaml  # (Optional) Databases on shared CNPG
├── addons/<name>/               # (Optional) Server-local UI/tooling (e.g. Headlamp)
└── projects/<app>/values.yaml   # Application services (projects/_* ignored)
```

Starter examples live in [examples/](examples/).

---

## Documentation & Validation

- [docs/server-bootstrap.md](docs/server-bootstrap.md) — Provisioning a fresh Ubuntu 24.04 VDS with `render-cloud-init.sh`, presets, UFW rules, SOPS/KSOPS, and troubleshooting.
- [docs/charts-reference.md](docs/charts-reference.md) — Complete schema and examples for `platform-root`, `project` (Canary, `envFromKeys`, `Recreate`, CNPG), `local-s3` (Garage), and `addons/*`.

Validate all 9 Helm charts, `kubeconform` manifests, and `cloud-init` presets locally:

```bash
make validate
```

Licensed under the [MIT License](LICENSE).
