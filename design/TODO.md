# TODO

Accepted gaps only: known weaknesses that were looked at and accepted, kept here so a
reader finds them beside the design. Planned work is not tracked in this file.

**Contents:** Planned · Accepted gaps

## Planned

Planned work lives in Gitea issues labelled `planned` on `lucid-void/homelab`:
https://gitea.<domain>/lucid-void/homelab/issues?state=open&labels=8
— open one issue per item there, with an area label, never an entry in this file.

## Accepted gaps

- NFS and intra-cluster Postgres traffic run cleartext on the internal VLAN — accepted
  risk; private network, VPN-gated (see `design/architecture.md` → Key decisions).
- No image digest pinning or signature verification — accepted risk, decided on
  2026-12-20 (Gitea #222); see `design/decisions/images.md` → *No digest pinning or
  signature verification*.
- No Synology telemetry (SNMP, node-exporter) and no share quotas: the Immich library and
  `/volume2/Media` grow uncapped, and the only coverage is the 85% `SynologyShareAlmostFull`
  alert. Owner decision 2026-12-23 (Gitea #210).
- Every Obsidian LiveSync device shares one CouchDB admin login: a device cannot be
  revoked alone, and any device can delete the database. Mitigated by LiveSync end-to-end
  encryption (owner-confirmed; set client-side, so not verifiable from git), VPN-gated
  access and the daily restic backup. Owner decision 2026-12-23 (Gitea #221).
- 64 single-replica Deployments, 2 PDBs, and `postgres-primary` allows 0 disruptions —
  a Talos rolling upgrade blocks on it and takes most services down as it proceeds.
  Reasonable homelab trade-off; design/runbook/operations.md's upgrade section should state it
  explicitly rather than let it be discovered mid-upgrade.
- `openebs-hostpath` PVC `storage:` requests are fiction — there is no quota, so the
  real ceiling is node free space shared with containerd/etcd/logs. Accepted because
  the alerts that actually matter (`NodeFilesystemAlmostFull`, the Minecraft
  world-size exporter) measure real usage instead of the claim, so the fiction is
  cosmetic rather than dangerous.
- Evaluate `proxmox-csi-plugin` (`sergelogvinov/proxmox-csi-plugin`) — not yet evaluated,
  no decision. Would give real RWO block volumes with enforced sizes and expansion for the
  SQLite/`openebs-hostpath` workloads and CNPG, and volumes that can follow a pod across
  nodes. Open questions: whether the Proxmox storage backing the VMs is shared or
  node-local; it needs a write-scoped Proxmox API token in the cluster; backups need a path
  outside the Synology; its disks are created outside OpenTofu.
- Evaluate Synology-backed storage other than NFS, e.g. iSCSI via democratic-csi or
  `synology-csi` — not yet evaluated, no decision. The earlier "No iSCSI" call in
  `design/architecture.md` was about Synology REST API complexity; revisit it as part of this.
- **Telegram bot rough edge, accepted (2026-09-30 review):** `http.client.HTTPException`
  subclasses (`IncompleteRead`, `BadStatusLine`) are not caught, so one can kill the
  receiver thread and restart the pod.
