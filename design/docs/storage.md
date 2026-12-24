# Storage

**Contents:** Storage Classes · democratic-csi (`nfs-client`) · Static NFS PVC (`media-nfs`) · OpenEBS LocalPV (`openebs-hostpath`) · Storage Taxonomy · CNPG Postgres Storage · Synology Share Layout

## Storage Classes

| StorageClass | Provisioner | Access Modes | Default | Use case |
|---|---|---|---|---|
| `nfs-client` | democratic-csi (NFS subdirectory) | RWO / RWX | **Yes** | All app data, CNPG Postgres instances |
| `openebs-hostpath` | OpenEBS LocalPV | RWO | No | Workloads NFS is bad for: SQLite locking (Plex, Proton Mail Bridge), latency-sensitive random I/O (Minecraft worlds), fsync-per-write with long-lived file locks (CouchDB) |

---

## democratic-csi (`nfs-client`)

**Provisioner:** `synology.democratic-csi.nfs-client` (the chart composes
`<family>.democratic-csi.<driver>` from `driver.config.driver: nfs-client`)

The controller mounts the Synology parent NFS share (`synology.<domain>:/volume2/Kubernetes`, mounted in the controller at `/mnt/kubernetes.nfs`) at startup via a `postStart` lifecycle hook. For each PVC, it creates a subdirectory under that share. No Synology REST API is needed.

**Controller requirements:** `hostNetwork: true`, `hostIPC: true`, `SYS_ADMIN`, `privileged: true`.
The `democratic-csi` namespace has `pod-security.kubernetes.io/enforce: privileged` to permit this.

Dynamic PVCs mount **inside privileged containers** — they are not subject to the Talos kubelet mount namespace restriction (see below). NFS v4 vs v4.1 is irrelevant for dynamic PVCs.

### Deleting a PVC does NOT delete the data

The share path is derived **deterministically from the namespace and PVC name**, not
from the PV UID:

```
/volume2/Kubernetes/v/<namespace>-<pvc-name>
e.g. /volume2/Kubernetes/v/gitea-gitea-shared-storage
```

The StorageClass is also `reclaimPolicy: Retain`. Together these mean:

- `kubectl delete pvc` leaves the directory and its contents untouched on the Synology.
- Recreating a PVC **with the same name in the same namespace** binds a *new* PV that
  points at the *same old directory* — the application comes back up on its previous
  data, silently.

So "delete the PVC and let it recreate clean" is a **no-op** here — a standard recovery
move on most clusters that does nothing on this one.

To actually start clean, wipe the contents in place while nothing mounts them:

```bash
kubectl scale sts <name> -n <ns> --replicas=0
# run a throwaway root pod mounting each PVC, then:
#   find /d -mindepth 1 -maxdepth 1 -exec rm -rf {} +
kubectl scale sts <name> -n <ns> --replicas=<n>
```

Note the `Retain` policy also means every deleted PVC leaves a `Released` PV behind.
These accumulate and are never reclaimed automatically.

### Cleaning up `Released` PVs: never go by PV name

Because the share path is derived from namespace+PVC name, **several `Released` PVs and
a live `Bound` PV can all point at the same directory** — each delete/recreate cycle of
the same PVC mints another PV object over the same data. In practice most `Released` PVs
share a directory with a *currently mounted* volume. Deleting those directories destroys
live data, so always compare `spec.nfs.path` against the mounted set (below) rather than
assuming a `Released` PV owns its directory.

So the two halves of the cleanup have different safety rules:

- **Deleting the PV object is always safe.** The StorageClass is `Retain`, so
  Kubernetes never calls `DeleteVolume` and the directory is untouched.
- **Deleting the directory requires a cross-reference by `share` path**, not by PV name
  or by claim name:

```bash
kubectl get pv -o json | jq -r '
  .items[] | select(.spec.csi.volumeAttributes.share) |
  "\(.spec.csi.volumeAttributes.share)\t\(.status.phase)"' | sort | uniq -c
```

Only a path whose every row is `Released` is safe to remove. Also confirm no
`VolumeAttachment` references the PV and that no PVC of that name still exists.

To inspect or remove a directory, use the `csi-driver` container of the
`democratic-csi-nfs-controller` pod — it already has the parent share mounted at
`/mnt/kubernetes.nfs`, so no throwaway pod is needed:

```bash
kubectl exec -n democratic-csi <controller-pod> -c csi-driver -- ls /mnt/kubernetes.nfs/v
```

### Usage

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: myapp-data
  namespace: myapp
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nfs-client
  resources:
    requests:
      storage: 5Gi
```

Manifests: `kubernetes/apps/democratic-csi/`

---

## Static NFS PVC (`media-nfs`)

The Synology `Media` share (`172.16.20.2:/volume2/Media`) is exposed as a **static** PV/PVC pair named `media-nfs` in the `media` namespace. This is not provisioned by democratic-csi — it is a manual binding to a pre-existing NFS export.

> **Rule — always set `nfsvers=4` in a static PV's `mountOptions`, never `nfsvers=4.1`:**
> the Talos kernel supports only NFSv4 for host-level static PV mounts. `nfsvers=4.1`
> fails with "Protocol not supported" at the kernel level. This applies only to
> host-level (static PV) mounts — democratic-csi dynamic PVCs are unaffected, because
> they mount inside privileged containers rather than through the host kernel's NFS
> client.

```yaml
# PV
apiVersion: v1
kind: PersistentVolume
metadata:
  name: media-nfs
spec:
  capacity:
    storage: 2Ti
  accessModes: [ReadWriteMany]
  nfs:
    server: 172.16.20.2
    path: /volume2/Media
  mountOptions:
    - nfsvers=4   # NOT nfsvers=4.1 — Talos kernel limitation
    - hard
  persistentVolumeReclaimPolicy: Retain
```

Manifest: `kubernetes/apps/media/media-nfs/`

---

## OpenEBS LocalPV (`openebs-hostpath`)

**Provisioner:** `openebs.io/local`
**Base path:** `/var/openebs/local`
**Node affinity:** Set automatically when the PVC first binds — the PV is pinned to that node permanently.

### Capacity is not enforced

An `openebs-hostpath` PVC is a **plain directory on the node's `EPHEMERAL` partition**, not a quota-backed volume. The `storage:` request in the PVC spec is advisory — a claim that says `20Gi` will happily grow past that, and will keep going until the *node* runs out of disk. Consequences worth remembering:

- **`kubelet_volume_stats_*` for these PVCs report the node filesystem**, not the directory. A "volume 85% full" alert on a hostpath PVC means *the node* is 85% full — which may have nothing to do with the workload named in the alert.
- **They cannot be expanded in place**, because there is nothing to expand; the only lever is growing the node disk (see `design/runbook/operations.md` → *Grow the node disks*).
- Everything on the node competes for the same space: container images, etcd, logs, and every other hostpath PVC.

Nodes are 100 GB (`EPHEMERAL` ≈ 105 GB after Talos claims the other partitions); `llm-1`
is provisioned with 250 GB. Current consumers:

| Node | `/var/lib/containerd` | `/var/openebs` |
|---|---|---|
| cp-1 | ~14 GB | ~15 GB (Plex config) + 164 KB (CouchDB / Obsidian vault) |
| cp-2 | ~30 GB | ~1.4 GB → ~2.5 GB (matcha world, pregenerated) |
| cp-3 | ~28 GB | ~1.4 GB → ~2.5 GB (vanilla world, pregenerated) |

`obsidian/couchdb-data` is pinned to **cp-1**, sharing the node with Plex's config. The
full hostpath set, read from PV node affinity: cp-1 — `plex-config-local`,
`couchdb-data`, `vmsingle-…`, `protonmail-bridge-config`, `data-openbao-0`; cp-2 —
`jellyfin-config-local`, `matcha-data`, `data-openbao-2`; cp-3 — `vanilla-data`,
`data-trivy-server-0`, `data-openbao-1`; `llm-1` — `clef-data`. It
is negligible in size — an Obsidian vault is text plus one header per chunk — so it
does not change the capacity picture, but it is a fourth hostpath consumer and it means
cp-1 now carries both a media-server config DB and the notes sync backend. Re-check
node placement after any rebuild with:

```bash
kubectl get pv -o custom-columns=PVC:.spec.claimRef.name,\
NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]
```

Every node also holds the log collector's buffer in `/var/lib/vlagent-data`, at most 1 GB
and normally near empty (`design/decisions/monitoring.md`).

Container images dominate, not application data. See *Image garbage collection* below.

### Image garbage collection

kubelet's defaults (`imageGCHighThresholdPercent: 85`, low 80) never fired on these nodes — they sat at 72–76% full while `/var/lib/containerd` accumulated ~30 GB of unused images from Renovate bumps, Trivy scan jobs and rolled-back tags. Reclaiming only at 85% also means the first cleanup coincides with disk pressure and pod eviction.

`talconfig.yaml` now sets, under `machine.kubelet.extraConfig`:

```yaml
imageGCHighThresholdPercent: 70
imageGCLowThresholdPercent: 55
```

This is a **ceiling, not a cleanup** — it prunes only once a node crosses 70%. Applying it does not reclaim anything immediately. Verify with:

```bash
kubectl get --raw "/api/v1/nodes/<node>/proxy/configz" | jq .kubeletconfig.imageGCHighThresholdPercent
```

Two consumers, for two different reasons:

- **Plex config** — SQLite WAL locking errors occur over NFS.
- **Minecraft worlds** (`matcha-data`, `vanilla-data`) — random small I/O that a blocked
  tick loop turns into a TPS drop. The Synology is also HDD-backed and simultaneously
  serving the media stack, so seek contention with a Plex scan or a SAB download would
  land directly on gameplay.

Node-pinning is the price, and it is cheap here: all three control planes are VMs on the same Proxmox host, so a node failure worth rescheduling around is either a VM failure (data intact on the host, just wait for the node) or a host failure (everything is down regardless). See `design/docs/services.md` → Media for how the world data is still backed up off-node.

### Talos Mount Namespace Constraint

The Talos kubelet runs in a **private mount namespace**. Pod-created `hostPath` directories are invisible to the kubelet unless explicitly shared. For the OpenEBS base path to work, all nodes must have this patch applied via `talconfig.yaml`:

```yaml
machine:
  kubelet:
    extraMounts:
      - destination: /var/openebs/local
        type: bind
        source: /var/openebs/local
        options: [bind, rshared, rw]
```

This is already in `controlPlane.patches` in `talconfig.yaml`. Apply with `talosctl apply-config` — no reboot required.

Manifests: `kubernetes/apps/openebs/`

---

## Storage Taxonomy

| Category | StorageClass | Examples |
|---|---|---|
| App persistent data (RWO) | `nfs-client` | CNPG instances, Immich library, Paperless docs, Gitea repos, Gotify SQLite, Gatus, VictoriaLogs |
| Shared media (RWX) | Static NFS PV | `media-nfs` — Synology `/volume2/Media` shared by all media services |
| Local persistent (RWO, NFS-hostile I/O) | `openebs-hostpath` | Plex config, Minecraft worlds, OpenBao Raft |
| Ephemeral | `emptyDir` | Valkey caches, Jellyfin transcode scratch, gitea-runner workspaces, Job scratch |
| Config/secrets | ConfigMap + SealedSecret | All app configuration |

---

## CNPG Postgres Storage

CloudNativePG provisions one `nfs-client` PVC per cluster instance. The shared `postgres` cluster has 2 instances = 2 PVCs.

The custom Postgres image (`ghcr.io/lucid-void/postgres-cnpg-immich`) bundles pgvector + VectorChord — Immich's vector search runs on VectorChord (`vchord`). All databases in the cluster use this image.

**No CNPG-native backup is configured** — there is no `ScheduledBackup`, no `Backup`, and no `barmanObjectStore`, so there is no WAL archiving and no point-in-time recovery. The only database backup is the `postgres-backup` CronJob (03:30), which takes logical `pg_dump`s from the read replica and ships them to Filen via restic. See Gitea issue #201.

A side benefit: CloudNativePG 1.31 removes in-tree Barman Cloud support, and this cluster is unaffected because it never used it.

---

## Synology Share Layout

| Synology path | Kubernetes use |
|---|---|
| `/volume2/Kubernetes/` | democratic-csi parent share — one subdirectory per PVC, under `v/` |
| `/volume2/Media/` | Static `media-nfs` PVC for all media services — holds `Series/`, `Series_done/`, `Movies/`, `Downloads/`, `Photos/`, `Manga/`. The Tdarr server and node mount it read-write; originals they replace are parked in `.tdarr-trash/` at the share root (not a library) for 14 days — see `design/decisions/tdarr.md` |
| `/volume2/backups/keys/` | Sealed Secrets key backup, SOPS age key backup |

Losing the Synology takes every `nfs-client` PVC, both CNPG instances, the media share
and the key backups at once. `openebs-hostpath` volumes and etcd survive. The recovery
path, untested, is "The Synology is lost" in `design/runbook/recovery.md`.
