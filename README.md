# Homelab


Personal homelab managed as a single Infrastructure-as-Code repository. Primary compute: Talos Kubernetes cluster managed by FluxCD. All services declarative — VM provisioning, OS configuration, cluster bootstrap, and service deployment driven from git.

## Network Diagram

[![Homelab network diagram](docs/homelab-diagram.png)](docs/homelab-diagram.png)

UniFi network (UDM SE + USW Pro HD 24 PoE, VLANs 2/10/20), the Proxmox host running the Talos VMs, the Synology NAS and the cluster's services. Line width is link speed; the domain is redacted.

---

## Core Stack

| Layer | Tool |
|---|---|
| OS | Talos Linux (immutable, API-only) |
| CNI | Cilium — eBPF, WireGuard pod-to-pod encryption, Hubble, Gateway API |
| Ingress | Cilium Gateway API (`HTTPRoute`/`GRPCRoute`; no `Ingress` objects) |
| CSI | democratic-csi → Synology NFS (RWX, default) + static NFS PVs |
| Local storage | OpenEBS hostpath (SQLite-hostile workloads) |
| Databases | CloudNativePG — one shared cluster, per-app databases (plus a dedicated `blocky-logs` cluster for the DNS query log) |
| Secrets | Sealed Secrets in-cluster; SOPS + age for Talos secrets |
| GitOps | FluxCD |
| TLS | cert-manager + Let's Encrypt DNS-01 (Cloudflare) |
| Identity | Keycloak — the OIDC provider for every service on SSO |
| Runtime security | Falco + Trivy Operator |
| Backups | Per-app CronJobs → restic → rclone → Filen (offsite) |
| DNS | Two Blocky resolvers — cluster (`172.16.20.53`) and the Raspberry Pi (`172.16.20.7`) — answer `*.<domain>` locally and block ads; external-dns publishes to Cloudflare |
| Remote access | Netbird (primary VPN on every node); ZeroTier (gaming, outside cluster) planned |
| VM provisioning | Packer (Debian, Talos and NixOS templates) + OpenTofu |
| CI / CD | Gitea Actions (manifest + image security scans on PRs, in-cluster runners) + GitHub Actions (bootstrap-critical image builds → GHCR) + in-cluster Renovate |

**No port forwarding on WAN.** All external hostnames resolve to internal IPs; access requires LAN or Netbird.

---

## User Services

### Photos / ML
- **Immich** — mobile sync + ML, `immich.<domain>`, Keycloak OIDC

### Documents
- **Paperless-ngx** — document management, `paperless.<domain>`, Keycloak OIDC

### Media
- **Plex** — `plex.<domain>`, config on `openebs-hostpath`
- **Jellyfin** — `jellyfin.<domain>`, Keycloak OIDC, config on `openebs-hostpath` (cp-2, deliberately not Plex's node)
- **Sonarr, Radarr, Prowlarr, Bazarr, SABnzbd, Seerr** — `bjw-s/app-template`, `media-nfs` RWX PVC
- **Tdarr** — `tdarr.<domain>`, transcode queue; the node runs on `llm-1`
- **Tautulli** — `tautulli.<domain>`, Plex stats, its own login (no OIDC in Tautulli)
- **CrossWatch** — `crosswatch.<domain>`, Plex ↔ Jellyfin watch-history sync, Keycloak admin-gated
- **Minecraft** — `matcha` (plugins) & `vanilla` (plugin-free) via Velocity proxy, `172.16.20.52:25565`, `openebs-hostpath` worlds
- **Suwayomi** — manga downloader, `suwayomi.<domain>`, Keycloak login through oauth2-proxy
- **Kavita** — ebook reader, `kavita.<domain>`
- **RomM** — `romm.<domain>`, ROM library + emulator, Keycloak OIDC

### Reading
- **FreshRSS** — `rss.<domain>`, Keycloak OIDC

### Personal
- **Homebox** — `homebox.<domain>`, inventory, its own login
- **Reactive Resume** — `cv.<domain>`, Keycloak OIDC only (password login off)
- **Obsidian LiveSync** — `obsidian.<domain>`, CouchDB, HTTP Basic (not on SSO)

### Code / Git
- **Gitea** — `gitea.<domain>`, the primary repo (GitHub gets `main` from a push mirror), Keycloak OIDC + SSH; its Actions runners are in-cluster

### Identity
- **Keycloak** — `sso.<domain>`, the OIDC provider for every service on SSO

### Dashboard
- **Homepage** — `home.<domain>`, no auth

### Observability
- **Grafana** — `grafana.<domain>`, the only reader for VictoriaMetrics metrics and VictoriaLogs container logs
- **Gatus** — `gatus.<domain>`, health checks + cert expiry, no auth
- **Gotify** — `gotify.<domain>`, notification hub
- **Falco** — runtime security, `security` namespace (privileged PSA)
- **Trivy Operator** — CVE + config audit scanning

### Search / utility
- **Degoog** — `degoog.<domain>`, self-hosted search engine aggregator
- **Changedetection.io** — `changedetection.<domain>`, page-change watches, Keycloak login through oauth2-proxy
- **OpenSpeedTest** — `speed.<domain>`, browser speed test through the shared Gateway

### AI / LLM
- **LiteLLM** — `llm.<domain>`, router with per-client virtual keys; models are external, added in its admin UI

### Secrets
- **OpenBao** — `openbao.<domain>`, pilot secrets store, Keycloak-gated, break-glass only

### VPN
- **Netbird** — primary VPN, runs as Talos extension on every node (`wt0` interface)
- **ZeroTier** — planned: gaming only, on the jolteon VM outside the cluster

---

## Repository Layout

```
Homelab/
├── kubernetes/              # cluster — manifests, bootstrap, Talos config
│   ├── apps/                # one dir per namespace; one Flux Kustomization per app
│   ├── bootstrap/           # pre-Flux bootstrap (helmfile) + Flux entry
│   ├── flux/                # Flux root: vars, repositories, root Kustomization
│   ├── talos/               # talconfig.yaml + SOPS-encrypted cluster secrets
│   └── images/              # custom container images (built in CI, pushed to GHCR)
├── infra/
│   ├── packer/              # Debian, Talos and NixOS VM templates
│   ├── terraform/           # VM + DNS provisioning (OpenTofu)
│   ├── nut-pi/              # redacted copy of the Raspberry Pi's NUT (UPS) config — hand-managed on the Pi
│   └── blocky-pi/           # Blocky DNS resolver on the same Pi: install.sh, systemd units, blocky-sync
├── .gitea/workflows/        # PR checks on the in-cluster gitea-runner: manifest + image scans
├── .github/workflows/       # CI: bootstrap-critical image builds → GHCR
├── design/                  # design specs, runbook, decisions (operator-only)
├── justfile                 # task runner
└── README.md                # this file
```

---

## Where to Find Things

- **Bootstrap a fresh cluster** → [design/runbook/bootstrap.md](design/runbook/bootstrap.md)
- **Create or rebuild a NixOS VM** → [design/runbook/nixos-vms.md](design/runbook/nixos-vms.md)
- **Architecture, decisions, runbook** → [design/](design/)
- **Per-application detail** → [design/docs/services.md](design/docs/services.md)
- **Adding a new service end-to-end** → [design/docs/gitops.md](design/docs/gitops.md)
- **Secrets model** → [design/docs/secrets.md](design/docs/secrets.md)
- **Networking** → [design/docs/networking.md](design/docs/networking.md)
- **Storage** → [design/docs/storage.md](design/docs/storage.md)
- **Known gaps and planned work** → [design/TODO.md](design/TODO.md)

---

## Prerequisites

These tools must be on the `PATH`:

- Kubernetes: `kubectl`, `flux`, `kubeseal`, `talosctl`, `talhelper`, `helm` with the
  `helm-diff` plugin, `helmfile`, `kustomize`, `kubeconform`, `hubble`
- IaC: `packer`, `tofu`, `tflint`, `sops`, `age`, `just`
- Scripts and hooks: `jq`, `python3`, and the Go `yq` (mikefarah), not the Python one

`sops` finds the age key through `SOPS_AGE_KEY_FILE`. The `justfile` and `.envrc` (direnv)
set it to `recovery.key` in the repo root, unless it is already set.

---

## CI / CD

PR checks run on **Gitea Actions** (the in-cluster `gitea-runner`); bootstrap-critical
image builds run on **GitHub Actions**, because Gitea itself runs inside the cluster.
Renovate is a CronJob in the `renovate` namespace opening dependency-bump PRs on Gitea.

| Workflow | Where | Trigger | Job |
|---|---|---|---|
| `manifest-scan.yml` | Gitea | PR touching `kubernetes/**` | kubeconform (hard gate) + kube-linter (delta gate) |
| `image-scan.yml` | Gitea | PR touching `kubernetes/**` | grype + osv-scanner on every changed image; fails on a net increase in Critical/High CVEs (any Critical for a new image) |
| `backup-tools.yml` | GitHub | push to `kubernetes/images/backup-tools/**` | build + push image → GHCR |
| `postgres-cnpg-immich.yml` | GitHub | push to `kubernetes/images/postgres-cnpg-immich/**` | build + push image → GHCR |
| `gitea-runner.yml`, `gitea-runner-nix.yml` | GitHub | push to `kubernetes/images/gitea-runner*/**` | build + push image → GHCR |

**Nothing is auto-applied to the cluster.** Flux reconciles cluster state from `main`;
`tofu apply` is always run manually after reviewing the plan.