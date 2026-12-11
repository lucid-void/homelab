# Runbook: Planned Maintenance Shutdown

One job: shut the cluster down on purpose and start it back up. Tools and conventions: [CONTEXT.md](CONTEXT.md).

Full power-down for hardware work (cabling, NAS fans, Proxmox host maintenance).
etcd lives on each node's **local Talos disk** (the Proxmox VM disk), not the NAS — so a
clean Talos shutdown is all that's needed to protect cluster state. etcd data is only ever
at risk if a node's `EPHEMERAL`/`STATE` partition is wiped. **Do not `talosctl reset` or
`tofu destroy` these nodes — only shut them down.**

## Shut down

First **pause the `homelab-watchdog` check on healthchecks.io**, or it pages Telegram and
email about 15 minutes after Alertmanager stops (`design/decisions/gotify.md`). It stays
paused until you resume it: resume it after the start-up checks below.

Bring the **cluster down before the NAS**. CNPG Postgres data is on `nfs-client` (the
Synology `kubernetes.nfs` share), so this order lets Postgres checkpoint cleanly while NFS
is still mounted.

```bash
# Halts all four nodes concurrently: stops pods (SIGTERM + grace),
# unmounts volumes, flushes + stops etcd, powers off the VM.
mise exec -- talosctl shutdown \
  --nodes 172.16.20.11,172.16.20.12,172.16.20.13,172.16.20.14 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

A *shutdown* does **not** call etcd `MemberRemove` — the 3-member list is preserved on
disk, so the nodes simply re-form quorum on next boot. No bootstrap or `force-new-cluster`
needed afterward.

- **No cordon/drain** — pointless for a full shutdown, and the CNPG PodDisruptionBudget
  blocks eviction anyway.
- If `clusterconfig/` isn't present, run `mise exec -- talhelper genconfig` in
  `kubernetes/talos/` first.

Then power off the Synology and do the hardware work.

**On a power cut this is meant to happen by itself, but the current UPS can't carry the load, so
for now expect a hard crash (see `design/decisions/ups.md`):** after 2 min on battery the NUT Pi (172.16.20.7)
shuts down the cluster, then the Synology and Proxmox, then itself and the UPS output. See
`design/decisions/ups.md`. For planned work that pulls the UPS's own mains plug, expect that
sequence to run. For planned work on the Pi itself, the UPS is unmonitored: nothing shuts down
cleanly if mains fails meanwhile.

## Start back up

Startup is automatic — the phases in [bootstrap.md](bootstrap.md) are only for a from-zero rebuild.

The VM resource (`infra/terraform/kubernetes.tf`) does not set `on_boot`, and the
`bpg/proxmox` provider defaults it to `true`. So:

| What you powered off | Restart |
|---|---|
| VMs only (Proxmox host stayed up) | Stay off — start manually: `qm start 2020 2021 2022 2014`, or Proxmox UI |
| The whole Proxmox host | VMs autostart with the host → Talos boots → etcd quorum recovers → kubelet → Flux reconciles |

**Bring the NAS up before the cluster.** Proxmox can't sequence its VM startup against the
external Synology, so if the cluster boots first, CNPG and NFS-backed apps crashloop until
NFS is serving, then self-heal (etcd/Talos itself is on local disk and unaffected). Either
power the NAS on first, or add a blind `startup { up_delay = N }` block in `kubernetes.tf`
to delay the VMs after host boot.

Verify after boot:

```bash
mise exec -- talosctl health \
  --nodes 172.16.20.11,172.16.20.12,172.16.20.13 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
mise exec -- kubectl get nodes
mise exec -- flux get kustomizations
```

Then resume the `homelab-watchdog` check on healthchecks.io.
