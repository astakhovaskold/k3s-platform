# Server Bootstrap Guide (`cloud-init` + `k3s` + `ArgoCD`)

This guide covers provisioning a fresh **Ubuntu 24.04 LTS** VDS cleanly into a working `k3s` + `ArgoCD` node using [cloud-init/cloud-init.yml.tmpl](../cloud-init/cloud-init.yml.tmpl) and [scripts/render-cloud-init.sh](../scripts/render-cloud-init.sh).

---

## 1. Prerequisites

Local tools: `bash`, `ruby` (or `yq`), `helm`, `kubeconform`.
Server requirements:
- **OS:** Ubuntu 24.04 LTS
- **RAM:** 4–8+ GB (core platform stack without observability uses ~2 GB; with Alloy/CNPG/apps plan 8 GB+)
- **SSH keys:**
  - Personal/admin SSH public key(s) for host access
  - Dedicated read-only GitHub deploy private key (`GIT_SSH_PRIVATE_KEY_FILE`) registered in GitHub (`Settings -> Deploy keys`) on your private server repo

---

## 2. Profiles & Secret Backends

[scripts/render-cloud-init.sh](../scripts/render-cloud-init.sh) takes an environment file (`--env`) and supports two host presets and three secret backends.

### `PROFILE`

| Preset | `ENABLE_TAILSCALE` default | `EXPOSE_POSTGRES_PORT` default | Best For |
| :--- | :--- | :--- | :--- |
| `personal` *(default)* | `true` (`tailscale0` + `41641/udp` in UFW) | `true` (`5432/tcp` in UFW) | Personal multi-project server |
| `production` | `false` | `false` | Client / isolated production VDS |

You can explicitly override `ENABLE_TAILSCALE` or `EXPOSE_POSTGRES_PORT` in your env file.

### `SECRETS_PROVIDER`

| Backend | Bootstrap Variable(s) | Cluster Mechanism | Best For |
| :--- | :--- | :--- | :--- |
| `infisical` *(default)* | `INFISICAL_CLIENT_ID`, `INFISICAL_CLIENT_SECRET` | ESO + `ClusterSecretStore` (`external-secrets/infisical-credentials`) | Cloud or self-hosted Infisical UI |
| `yandex-lockbox` | `YANDEX_LOCKBOX_SA_KEY_FILE` | ESO + `yandexlockbox` (`external-secrets/yandex-lockbox-credentials`) | Managed Russian cloud secret store with UI |
| `sops` | `SOPS_AGE_KEY_FILE` (`AGE-SECRET-KEY-...`) | **KSOPS** injected into `argocd-repo-server` (`argocd/sops-age-key`) | Air-gapped / zero-external-SaaS servers |

> [!TIP]
> **Comfortable SOPS workflow:** Commit a `.sops.yaml` with your public Age key in the server repo and install a SOPS extension in your IDE (VS Code / Cursor). Opening `secrets.enc.yaml` decrypts inline in the editor and re-encrypts transparently on save.

---

## 3. Rendering `user-data.yml`

```bash
cp templates/.env.bootstrap.example .env.bootstrap
# Fill secrets + server metadata (or merge server.env + gitignored .env.bootstrap)
bash scripts/render-cloud-init.sh --env .env.bootstrap --output .build/user-data.yml
```

Output `.build/user-data.yml` is written with mode `0600` and validated automatically for unexpanded placeholders and valid nested YAML manifests.

---

## 4. Network, Hardening & OS Fixes Built In

- **SSH Hardening:** Disables password and root-password SSH login (`PermitRootLogin prohibit-password`, `PasswordAuthentication no`), enables `fail2ban`.
- **Firewall (`ufw`):** Keeps `6443/tcp` (Kubernetes API) **closed externally**; use `ssh -N -L 6443:127.0.0.1:6443 <host>` for `kubectl`. Allows `cni0`, `flannel.1`, `10.42.0.0/16`, `10.43.0.0/16`, and sets `DEFAULT_FORWARD_POLICY="ACCEPT"` so pods reach DNS and internet cleanly.
- **Ubuntu 24.04 AppArmor Fix:** Sets `kernel.apparmor_restrict_unprivileged_unconfined=0` in `/etc/sysctl.d/99-k3s.conf` to avoid `cri-containerd.apparmor.d//&unconfined` signal denials inside PostgreSQL and Go containers.
- **Swap:** Creates a `2G` swapfile (`vm.swappiness=10`) with `--kubelet-arg=fail-swap-on=false`.

### VDS Panels Without `user-data` Input (NoCloud Seed)

If your VPS provider lacks native `cloud-init` user-data injection on instance creation:

```bash
scp .build/user-data.yml <user>@<ip>:/tmp/user-data.yml
ssh <user>@<ip> "sudo mkdir -p /var/lib/cloud/seed/nocloud && \
  sudo mv /tmp/user-data.yml /var/lib/cloud/seed/nocloud/user-data && \
  echo 'instance-id: vds-01' | sudo tee /var/lib/cloud/seed/nocloud/meta-data && \
  sudo cloud-init clean --logs --reboot"
```

After reboot (~3–5 minutes for package install + k3s + ArgoCD initial sync), SSH keys will be replaced/hardened; clear old `known_hosts` if host keys regenerated (`ssh-keygen -R <ip>`).
