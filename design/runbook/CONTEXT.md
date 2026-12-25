# Runbook: operational procedures for the homelab-k8s cluster

One job: route to the one procedure you need. Open one file below, then only the section you need.
The procedures here are the only sanctioned imperative steps; everything else goes through git and Flux.

## Files

- [bootstrap.md](bootstrap.md): Bootstrap — New Cluster from Zero. Phase 1 — Talos cluster secrets (once only); Phase 2 — Review talconfig.yaml; Phase 3 — Generate node configs; Phase 4 — Build Talos Packer template; Phase 5 — Provision VMs (Tofu); Phase 6 — Apply Talos machine configs; Phase 7 — Bootstrap etcd (once, one node only); Phase 8 — kubeconfig; Phase 9 — Bootstrap Cilium + Sealed Secrets; Phase 10 — Back up the Sealed Secrets key; Phase 11 — Install Flux; Phase 12 — Infrastructure reconciles
- [operations.md](operations.md): Ongoing Operations. Patch Talos machine config; Reboot a node safely; Grow the node disks; Before resizing or adding a VM: check host memory; Upgrade Talos; Upgrade Kubernetes; Upgrade Flux; Upgrade Postgres to a new major version (CNPG); Add a New Secret; Rotate the Gitea database password; Rotate the Kavita OIDC client secret; Add a New Application; Force Flux Reconciliation; Re-run gotify-bootstrap (after Gotify DB reset); Configure Proxmox SSO via Keycloak OIDC; Bootstrap Proton Mail Bridge (one-time, and after a vault loss); Onboard a device to Obsidian LiveSync; Defragment etcd (`etcdDatabaseHighFragmentationRatio`)
- [nixos-vms.md](nixos-vms.md): NixOS VMs. Build the template; Add a host; Read the plan; When an apply fails; Rebuild a host; Leafeon's cutover; Replace the old glaceon
- [shutdown.md](shutdown.md): Planned Maintenance Shutdown. Shut down; Start back up
- [recovery.md](recovery.md): Recovery Procedures. Gitea down: point Flux at GitHub; Gitea restored from backup; Rebuild a CNPG replica that cannot rejoin (pg_rewind deadlock); Recreate one control plane (cluster has quorum); Recreate all control planes (full cluster wipe); Restore etcd from a snapshot; Restore an application backup from a given date; OpenBao: openbao-0 lost its disk; Restore OpenBao from a snapshot; Disaster recovery: rebuild application data from Filen; The Synology is lost; The restore drill failed; Keycloak break-glass: locked out of the admin console; Rebuild the paperless search index; etcd force-new-cluster (quorum already broken)
- [troubleshooting.md](troubleshooting.md): Troubleshooting. Node not joining; Flux reconciliation failures; SealedSecret not decrypting; Cilium connectivity; Cilium agent: `table filter is incompatible, use 'nft' tool`; Netbird IPs in cluster networking; CNPG pod stuck; Stale VolumeAttachment blocking pod scheduling; PVC stuck in Terminating; Gotify-bootstrap Job immutable field error

## Prerequisites (one-time, workstation)

Every tool below is managed by mise (`mise.toml`) and is **not** on `PATH` — there is
nothing to install and no `brew` on this workstation. Nothing is pinned yet: every entry
in `mise.toml` currently floats on `latest`, so check versions before relying on them —
`talosctl` in particular should match `talosVersion` in `kubernetes/talos/talconfig.yaml`.
Invoke each one through mise:

```bash
mise install                      # once, to materialise the tools
mise exec -- talosctl version
mise exec -- kubectl|flux|kubeseal|talhelper|helm|helmfile|kubeconform|sops|age
```

Commands in this runbook are mostly written bare for readability (`talosctl`, `kubectl`,
`helmfile`, `talhelper`, `sops`, `kubeseal`, `flux`, …); each must be prefixed with
`mise exec --` (or run inside `mise exec -- $SHELL`).
