# Architecture

Canonical topology and design-decision reference for the `homelab-k8s` Kubernetes
cluster. Deep dives live in `design/docs/`; per-service gotchas live in
`design/decisions/`.

**Contents:** Cluster Topology (with NixOS VMs) · Key decisions · Networking · Storage · Databases · Auth · GitOps · Secrets

---

## Cluster Topology

| Node | IP | Role | Spec |
|---|---|---|---|
| cp-1 | 172.16.20.11 | Control plane + workloads | 8 vCPU, 30 GB RAM, 100 GB disk |
| cp-2 | 172.16.20.12 | Control plane + workloads | 8 vCPU, 30 GB RAM, 100 GB disk |
| cp-3 | 172.16.20.13 | Control plane + workloads | 8 vCPU, 30 GB RAM, 100 GB disk |
| llm-1 | 172.16.20.14 | Worker — Clef and the Tdarr node | 8 vCPU, 32 GB RAM, 250 GB disk |
| API VIP | 172.16.20.10 | Kubernetes API server endpoint | Floats via leader election |
| Gateway VIP | 172.16.20.50 | Ingress for all HTTP/HTTPS | Cilium L2 announcement |

**Cluster name:** `homelab-k8s`. All three control planes run user workloads
(`allowSchedulingOnControlPlanes: true`); the only worker is `llm-1`, below. Losing one
control plane keeps etcd quorum (2 of 3); the rebuilt node rejoins automatically, no
snapshot needed for a single-node loss.

kube-apiserver requests `5632Mi` memory (the `controlPlane` patch in `talconfig.yaml`),
not Talos' default `512Mi`, which it outgrew roughly tenfold and was first to be
evicted under memory pressure. It has no memory limit, so a growing watch cache is
never OOMKilled. Size it from its 30-day working-set peak.

`llm-1` is the one worker: a non-etcd node, tainted
`workload=llm:NoSchedule` and labelled `workload=llm`. It runs Clef and the Tdarr
node. It exists because a large
mmap'd model on an etcd member evicts etcd's page cache, and etcd is
fsync-latency-sensitive, so the memory pressure causes leader-election churn — see
`design/decisions/llm.md`.

**The specs above are the committed IaC**, from `local.k8s_nodes` in
`infra/terraform/kubernetes.tf`: 30720 MiB per control plane and 32768 MiB for `llm-1`,
122 GiB across the four VMs. The nodes themselves are defined in
`kubernetes/talos/talconfig.yaml`. OpenTofu is always applied by hand, so the live
figure can differ from the file — check it with the `kubectl get node` command under
Verify in `design/decisions/llm.md`.

### NixOS VMs

VMs outside the cluster that run their own configuration from the `nixos-dotfiles` repo,
cloned from one Packer template (ID 9002) and defined in `local.nixos_hosts` in
`infra/terraform/nixos.tf`. A host with an empty `host_key` is defined but not created.
Procedures: `design/runbook/nixos-vms.md`.

Jolteon and leafeon are planned and do not exist yet. Glaceon runs as a VM made by hand,
outside OpenTofu; the row is what replaces it after jolteon runs.

| VM | ID | IP | Spec | Start at boot |
|---|---|---|---|---|
| jolteon (planned) | 2009 | 172.16.20.9 | 2 vCPU, 4 GB RAM, 20 GB disk | yes |
| leafeon (planned) | 2006 | 172.16.20.6 | 8 vCPU, 8 GB RAM (16 GB once the old Docker VM is off), 200 GB disk | no |
| glaceon (planned) | 2008 | 172.16.20.8 | 2 vCPU, 4 GB RAM, 32 GB disk | yes |

### Talos Extensions

Declared in `talconfig.yaml` under each node's
`schematic.customization.systemExtensions`. Talhelper registers schematics with
`factory.talos.dev` automatically.

| Extension | Purpose |
|---|---|
| `siderolabs/qemu-guest-agent` | Proxmox VM management (clean shutdown, snapshots) |
| `siderolabs/lldpd` | LLDP neighbour discovery for switch port mapping |
| `siderolabs/netbird` | WireGuard mesh VPN — remote access without port forwarding |
| `siderolabs/nut-client` | UPS shutdown group 1 — watches `ups-cluster@172.16.20.7`, powers off on FSD (`design/decisions/ups.md`) |
| `siderolabs/i915` | Intel iGPU driver — **cp-2 only**, for Jellyfin Quick Sync (`design/decisions/jellyfin.md`) |

---

## Key decisions

### Platform & networking

| Topic | Decision |
|---|---|
| Compute platform | Talos Linux k8s cluster, FluxCD GitOps. 3 control planes `cp-1/2/3` (`.11`–`.13`, schedulable), API VIP `.10`, Gateway VIP `.50`. One worker, `llm-1` (`.14`), tainted, runs Clef and the Tdarr node. |
| Internet exposure | Cloudflare DNS used only for valid TLS certs (DNS-01); all A records → internal IPs; no port forwarding on UDM SE; remote access requires Netbird VPN. No Cloudflare proxy. |
| Netbird / ZeroTier | Netbird = primary remote-access VPN, runs as a Talos extension on every node (`wt0`, isolated from k8s networking). ZeroTier = gaming with friends only; planned on jolteon, a NixOS VM outside the cluster, and running nowhere until then. |
| LAN DNS | Two Blocky resolvers, cluster (`.53`) and NUT Pi (`.7`), from one config in git; DHCP hands out both. `*.<domain>` answers locally with no internet. Nodes use the Pi, then the UDM, never `.53`. See `design/decisions/dns.md`. |
| Cloudflare API tokens | One token per consumer (external-dns, cert-manager, Proxmox), Zone→DNS→Edit on `<domain>` only; isolated for independent revocation. |
| NFS / Postgres traffic | Cleartext on internal VLAN — accepted risk; private network, VPN-gated. |

### Storage, secrets, backups

| Topic | Decision |
|---|---|
| Tofu state | Local file `infra/terraform/terraform.tfstate` on the workstation — gitignored, not backed up (the `backend "pg"` block in `provider.tf` is commented out). If lost, the existing VMs and DNS records must be imported into a new state; a fresh `tofu apply` would try to create them again. See Gitea issue #198. |
| NixOS VM keys | The template holds no secrets. OpenTofu uploads each VM's SSH host key over SSH, from ephemeral variables, so no private key reaches the state or a plan. The encrypted keys are in `infra/terraform/secrets.sops.tfvars`, and so on public GitHub: either recipient in `.sops.yaml` opens them. |
| UniFi backup | Not backed up — VLAN/firewall rules reconfigured manually after reset. |

### Design rationale

| Topic | Decision | Rationale |
|---|---|---|
| OS | Talos Linux | Immutable, API-only, fully reproducible from config; no SSH attack surface |
| Control plane count | 3, all schedulable | etcd quorum survives 1-node loss; general workloads need no worker VMs — the one worker, `llm-1`, is tainted and exists to keep model inference off etcd members |
| CNI | Cilium | eBPF dataplane, replaces kube-proxy, built-in Gateway API, Hubble observability |
| Routing mode | Native, auto direct node routes | All nodes share one L2 /24, so no encapsulation is needed; drops the VXLAN layer under WireGuard (issue #207) |
| Ingress | Cilium Gateway API (not Traefik) | Cilium already required for CNI; single component to manage; Gateway API is the k8s standard |
| TLS | cert-manager + wildcard cert | Single cert covers all services; DNS-01 requires no inbound ports |
| DNS | external-dns with opt-in annotation | Prevents accidental wildcard DNS record creation; explicit per-route control |
| L2 vs BGP | L2 announcements | No BGP router available; L2 sufficient for /24 flat network |
| Storage default | democratic-csi NFS (not iSCSI) | NFS driver simpler (no Synology REST API); handles CNPG; controller-side mount avoids node-level NFS issues |
| Local storage | OpenEBS hostpath | SQLite/latency-sensitive workloads need local disk; simpler than local-path-provisioner; `extraMounts` patch already applied |
| Database | Shared CNPG cluster | Reduces PVC count and operational overhead vs per-app clusters; per-database roles provide isolation |
| CNPG image | Custom (pgvector + VectorChord) | Immich vector search runs on VectorChord (pgvector also bundled); single image used for all databases in cluster |
| Secrets | Sealed Secrets | GitOps-compatible; encrypted ciphertext safe to commit; no external key management infrastructure |
| Talos, OpenTofu, Packer secrets | SOPS + age | Reuses existing homelab SOPS infrastructure; no new key management |
| Key rotation | Disabled | Single stable key simplifies backup/restore; re-sealing all secrets on rotation would be significant churn |
| Image builds | GitHub Actions + GHCR (bootstrap-critical images) | Gitea is inside the cluster; circular dependency for images needed to bootstrap the cluster |
| Flux structure | Flat `apps/` with `dependsOn` (not infrastructure/configs/apps split) | Simpler; ordering fully captured by `dependsOn` without separate top-level layers |

---

## Networking

See `design/docs/networking.md` for the full reference. Summary:

- **CNI:** Cilium — native routing, BPF host routing, WireGuard pod-to-pod encryption,
  full kube-proxy replacement
- **Ingress:** Cilium Gateway API — single `shared` Gateway at `172.16.20.50` (L2
  announcement)
- **TLS:** cert-manager, wildcard `*.<domain>` via Let's Encrypt DNS-01/Cloudflare, issued
  by the `letsencrypt-production` `ClusterIssuer`
- **DNS:** external-dns publishes to Cloudflare, opt-in annotation per HTTPRoute/GRPCRoute;
  the LAN resolves through Blocky (`design/decisions/dns.md`)
- **Netbird VPN** runs as a Talos extension on every node, adding a `wt0` interface at
  `100.80.x.x/16`. Three guards in `talconfig.yaml` stop those IPs polluting Kubernetes
  networking: etcd `advertisedSubnets`/`listenSubnets`, kubelet
  `nodeIP.validSubnets`, and a per-node kube-apiserver `advertise-address` — all pinned
  to `172.16.20.0/24`.

---

## Storage

See `design/docs/storage.md` for the full reference. Summary:

- **Default StorageClass:** `nfs-client` (democratic-csi, NFS subdirectory from
  Synology `synology.<domain>:/volume2/Kubernetes`)
- **Local StorageClass:** `openebs-hostpath` (OpenEBS LocalPV at
  `/var/openebs/local`) — for workloads NFS is bad for: SQLite locking, latency-sensitive
  random I/O, fsync-per-write with long-lived file locks
- **Shared media:** Static NFS PV/PVC (`media-nfs`) pointing to Synology
  `/volume2/Media`
- **No iSCSI** — dropped; democratic-csi NFS handles all use cases including CNPG

---

## Databases

One shared CloudNativePG cluster (`postgres` namespace, 2 instances: primary + read
replica). Custom image `ghcr.io/lucid-void/postgres-cnpg-immich` bundles pgvector +
VectorChord; the cluster loads `shared_preload_libraries: [vchord.so]`. All databases
in the cluster use this image.

---

## Auth

Keycloak is the identity provider for all services. It runs in the `keycloak`
namespace backed by CNPG Postgres, deployed by the official Keycloak Operator.

- Native OIDC apps connect directly to Keycloak
- Sonarr, Radarr, Prowlarr and Bazarr do not log in through Keycloak themselves: an
  oauth2-proxy per hostname sits between the Gateway and the app, and a network policy closes
  the way round it. Except on Bazarr, the API paths skip the login and rely on the app's API key
  (`design/decisions/oauth2-proxy.md`)
- changedetection and Suwayomi get the same, each with its own client. changedetection's API
  and feeds stay open and rely on its key and token; Suwayomi has no open path
- OIDC clients are `KeycloakOIDCClient` CRs, each with a client secret that is
  sealed in git or generated in the cluster, never issued by the IdP

---

## GitOps

See `design/docs/gitops.md` for the full reference. Summary:

- **Git source:** Gitea `lucid-void/homelab` (the `home-kubernetes` `GitRepository`,
  branch `main`), path `kubernetes/`; GitHub holds the public copy of `main` and is the
  documented fallback source if Gitea is down (`design/decisions/gitea.md`)
- FluxCD with single root Kustomization pointing to `kubernetes/apps/`
- No `infrastructure/` split — operators (Cilium, Sealed Secrets, CNPG,
  democratic-csi) live in `kubernetes/apps/kube-system/` and
  `kubernetes/apps/cnpg-system/` etc., ordered by `dependsOn` chains
- Flux itself is installed and upgraded by flux-operator from a `FluxInstance`
  (`kubernetes/apps/flux-system/flux-operator/`); see `design/decisions/flux.md`
- Bootstrap (pre-Flux): `kubernetes/bootstrap/helmfile.yml` installs
  prometheus-operator-crds, Cilium, Spegel, Sealed Secrets, flux-operator; then
  `kubernetes/bootstrap/flux` applies the `FluxInstance`
- All subsequent changes go through git → Flux reconciliation

---

## Secrets

See `design/docs/secrets.md` for the full reference. Summary:

- **k8s app secrets:** Sealed Secrets — encrypted SealedSecret CRDs committed to git
- **Talos, OpenTofu and Packer secrets:** SOPS + age — `kubernetes/talos/talsecret.sops.yaml`
  and `talenv.sops.yaml` (via talhelper), `infra/terraform/secrets.sops.tfvars`,
  `infra/packer/credentials.sops.pkr.hcl`
- **Cloudflare API token:** Flux `postBuild.substituteFrom` on the sealed `cluster-secrets`
  Secret, filling the only two raw `Secret` manifests in git
- Controller in `kube-system`, name `sealed-secrets-controller`, key rotation disabled
- Backup: `sops -e` → Synology `Homelab` share, `_keys/sealed-secrets-key.sops.yaml`
