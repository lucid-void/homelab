# Runbook: Recovery Procedures

One job: get back from a failure or data loss. Tools and conventions: [CONTEXT.md](CONTEXT.md).

## Contents

- [Gitea down: point Flux at GitHub](#gitea-down-point-flux-at-github)
- [Gitea restored from backup](#gitea-restored-from-backup)
- [Rebuild a CNPG replica that cannot rejoin (pg_rewind deadlock)](#rebuild-a-cnpg-replica-that-cannot-rejoin-pg_rewind-deadlock)
- [Recreate one control plane (cluster has quorum)](#recreate-one-control-plane-cluster-has-quorum)
- [Recreate all control planes (full cluster wipe)](#recreate-all-control-planes-full-cluster-wipe)
- [Restore etcd from a snapshot](#restore-etcd-from-a-snapshot)
- [Restore an application backup from a given date](#restore-an-application-backup-from-a-given-date)
- [OpenBao: openbao-0 lost its disk](#openbao-openbao-0-lost-its-disk)
- [Restore OpenBao from a snapshot](#restore-openbao-from-a-snapshot)
- [Disaster recovery: rebuild application data from Filen](#disaster-recovery-rebuild-application-data-from-filen)
- [The Synology is lost](#the-synology-is-lost)
- [The restore drill failed](#the-restore-drill-failed)
- [Keycloak break-glass: locked out of the admin console](#keycloak-break-glass-locked-out-of-the-admin-console)
- [Rebuild the paperless search index](#rebuild-the-paperless-search-index)
- [etcd force-new-cluster (quorum already broken)](#etcd-force-new-cluster-quorum-already-broken)

## Gitea down: point Flux at GitHub

Flux fetches from the in-cluster Gitea. While Gitea is down it keeps applying the last
revision it fetched, so this is only needed to deploy a fix (often the fix for Gitea),
or when source-controller restarted and lost its artifact.

```bash
flux suspend kustomization cluster   # or it re-applies cluster.yml and flips back
kubectl -n flux-system patch gitrepository home-kubernetes --type merge \
  -p '{"spec":{"url":"ssh://git@github.com/lucid-void/Homelab.git","secretRef":{"name":"github-deploy-key"}}}'
flux reconcile source git home-kubernetes
```

Push the fix straight to GitHub `main` (the one exception to "never push to GitHub").
Once Gitea is healthy, bring it level first: `git push gitea origin/main:main`, which
must fast-forward. Then `flux resume kustomization cluster`, which restores the Gitea
URL from git.

## Gitea restored from backup

A restored Gitea holds `main` as of the backup, older than GitHub. Two things then go
wrong unless GitHub's `main` is pushed into it first: Flux rolls the cluster back to the
old revision, and the push mirror force-pushes the old `main` over GitHub, deleting
every newer commit there.

1. Before Gitea takes traffic, open `lucid-void/homelab` → Settings → Repository →
   Push Mirror and delete the mirror (re-add it at step 3).
2. `git fetch origin main && git push gitea origin/main:main` (a fast-forward).
3. Re-add the push mirror (`design/decisions/gitea.md`), press Synchronize now, and
   check both `git ls-remote` SHAs match.

## Rebuild a CNPG replica that cannot rejoin (pg_rewind deadlock)

Symptom: one instance never goes Ready, the `Cluster` sits on
`Instance Status Extraction Error: HTTP communication issue`, and the replica logs

```
pg_rewind: error: could not find common ancestor of the source and target cluster's timelines
```

Its data directory is unrecoverable — repeated crash/promote cycles advanced the
primary's timeline past any shared ancestor. **This deadlocks image rollouts:** CNPG
will not roll pods while it cannot read every instance's status, so a bad-image fix
committed to git applies to `status.image` and then goes nowhere. Check with
`kubectl get cluster postgres -n postgres -o jsonpath='{.status.image}'` — if that
already shows the good tag but the pods do not, this is why.

Confirm which copy is authoritative first (higher timeline + higher NextXID wins, and it
should be `currentPrimary`):

```bash
kubectl get cluster postgres -n postgres \
  -o jsonpath='{.status.instancesReportedState}{"\n"}'
```

Then rebuild the replica. **Order matters, and both steps are required:**

```bash
# 1. Move PGDATA aside from INSIDE the pod. Renaming, not deleting, keeps a fallback.
#    Safe because the replica's postmaster is already down (no socket in /controller/run).
kubectl exec -n postgres postgres-2 -c postgres -- \
  mv /var/lib/postgresql/data/pgdata /var/lib/postgresql/data/pgdata.broken

# 2. Delete BOTH the pod and the PVC. The PVC is what matters: CNPG only runs
#    pg_basebackup from a `<cluster>-<n>-join` Job, and it only creates that Job when
#    the instance's PVC is ABSENT. Emptying PGDATA alone does NOT trigger it — the
#    instance manager just dies on `stat .../pgdata: no such file or directory`.
kubectl delete pod postgres-2 -n postgres --wait=false
kubectl delete pvc postgres-2 -n postgres --wait=false

# 3. Watch the join Job, then the primary roll
kubectl get jobs -n postgres -w    # postgres-2-join → Complete
kubectl get cluster postgres -n postgres -w
```

Step 1 is load-bearing and is the non-obvious part. `nfs-client` derives its share path
from `<namespace>-<pvcname>` (`idTemplate` in the democratic-csi values) and the class is
`Retain`, so the **recreated PVC re-adopts the exact same directory**. Skip the
rename and `pg_basebackup` finds a populated PGDATA and you are back where you started.
Same trap that hit rebuilds of the old Gitea valkey cluster; see `design/docs/storage.md`.

The first join attempt may `Error` if the primary crashes mid-basebackup — the Job
retries on its own. At ~500 MB the basebackup takes seconds, so it completes even
between crashes of a sick primary. Once the replica is Ready the cluster reaches
`Cluster in healthy state` and CNPG immediately performs the deferred primary update —
with `primaryUpdateMethod: switchover` that is a switchover to the fresh replica, so the
primary may now be the other pod.

Verify before cleaning up, then reclaim the space:

```bash
kubectl exec -n postgres postgres-1 -c postgres -- psql -U postgres -xtAc \
  "select application_name, state, replay_lag, sent_lsn, replay_lsn from pg_stat_replication;"
# want: state=streaming, sent_lsn == replay_lsn, sub-second replay_lag

kubectl exec -n postgres postgres-2 -c postgres -- \
  rm -rf /var/lib/postgresql/data/pgdata.broken
```

The old PV is left `Released` (reclaim policy `Retain`) and holds no unique data once
the directory is re-adopted; deleting that PV object is optional housekeeping.

## Recreate one control plane (cluster has quorum)

With 3 CPs, losing one keeps etcd quorum. Cluster continues running throughout.

```bash
# 1. Reprovision via Tofu (review the plan before applying)
just plan && just apply

# 2. Apply Talos config to rebuilt node (--insecure: no PKI on fresh VM)
talosctl apply-config \
  --nodes 172.16.20.12 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml

# 3. Node contacts existing etcd and rejoins automatically
kubectl get nodes --watch   # NotReady → Ready
```

## Recreate all control planes (full cluster wipe)

Only if all three CPs are lost simultaneously. The `llm-1` worker is reprovisioned and
configured by the same `just plan && just apply` / `talhelper apply` steps, and rejoins as
a worker once the control plane is up.

```bash
# 1. Reprovision all four VMs — cp-1/2/3 and llm-1 (review the plan before applying)
just plan && just apply

# 2. Apply configs to all nodes (the three CPs and llm-1)
talhelper apply

# 3. Re-bootstrap etcd (ONE node only)
talosctl bootstrap \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig

# 4. Get fresh kubeconfig
talosctl kubeconfig \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.10 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig

# 5. Restore Sealed Secrets key (before Flux reconciles SealedSecrets)
sops -d /mnt/Homelab/_keys/sealed-secrets-key.sops.yaml | kubectl apply -f -

# 6. Bootstrap Cilium + Sealed Secrets (Phase 9)
helmfile --file kubernetes/bootstrap/helmfile.yml apply --skip-diff-on-install --suppress-diff

# 7. Install Flux (Phase 11)
kubectl apply -k kubernetes/bootstrap/flux   # FluxInstance + GitHub deploy key
kubectl -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=10m
kubectl apply -f kubernetes/flux/vars/cluster-secrets.sealed.yml
kubectl apply -f kubernetes/flux/vars/cluster-settings.yml
kubectl apply -k kubernetes/flux/config

# Flux reconciles everything; controller uses restored Sealed Secrets key
```

This rebuilds the cluster **from git**, which is the primary recovery path — every
manifest is in this repo, so Flux reconstructs the workloads. It does *not* restore
etcd itself. Use the snapshot path below only when you need in-cluster state that
git does not hold.

## Restore etcd from a snapshot

The `kube-system/etcd-snapshot` CronJob uploads a daily `talosctl etcd snapshot` to
`rclone:filen:backups/restic/etcd-snapshot` (30-day retention). Restoring it replaces
cluster state wholesale, so prefer the rebuild-from-git path above unless you
specifically need resources that were never in git.

```bash
# 1. Pull the snapshot out of restic (run anywhere with the restic + rclone creds;
#    RESTIC_PASSWORD / RESTIC_REPOSITORY match kube-system/restic-secret)
export RESTIC_REPOSITORY=rclone:filen:backups/restic/etcd-snapshot
restic snapshots                       # pick the one you want
restic restore <snapshot-id> --target /tmp/etcd-restore
# → /tmp/etcd-restore/tmp/etcd.snap

# 2. Reprovision the VMs and apply Talos configs, but DO NOT run talosctl bootstrap
#    (review the plan before applying)
just plan && just apply
talhelper apply

# 3. Bootstrap the single node directly from the snapshot instead
talosctl bootstrap \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --recover-from /tmp/etcd-restore/tmp/etcd.snap

# 4. Continue from step 4 of the full-wipe procedure (kubeconfig onwards)
```

`--recover-from` replaces the plain `talosctl bootstrap` in step 3 of the full wipe —
running both re-initialises etcd and discards the snapshot.

> **Untested.** No etcd snapshot has been restore-tested end-to-end (Gitea
> issue #199). Treat the steps above
> as the intended procedure, not a verified one.

## Restore an application backup from a given date

Every nightly run writes an independent point-in-time restic snapshot, so any retained
day can be restored on its own. Retention per repo is **30 dailies, then one per month
for 12 months** — so "3 days ago" and "5 days ago" are distinct restore points, but
beyond 30 days you land on whatever day of that month the monthly happened to keep.

Restore reads the repo directly and touches nothing in the cluster, so it is safe to
run against a live system as long as you restore to a scratch `--target`.

```bash
# Find the backup-tools tag the backup CronJobs currently use, and substitute it
# for <tag> below (use the one in the manifest of the app you are restoring).
grep -rho 'backup-tools:[^" ]*' kubernetes/apps | sort -u

# Run inside a throwaway pod that already has the repo credentials mounted.
# Swap the namespace/secret names for the app you want (repo = one per job).
kubectl run restic-restore -n paperless --rm -it --restart=Never \
  --image=ghcr.io/lucid-void/backup-tools:<tag> \
  --overrides='{"spec":{"securityContext":{"runAsUser":65534,"fsGroup":65534},
    "containers":[{"name":"r","image":"ghcr.io/lucid-void/backup-tools:<tag>",
    "stdin":true,"tty":true,"command":["/bin/bash"],
    "envFrom":[{"secretRef":{"name":"restic-secret"}}],
    "env":[{"name":"RCLONE_CONFIG","value":"/rclone-config/rclone.conf"},
           {"name":"HOME","value":"/tmp"}],
    "volumeMounts":[{"name":"rc","mountPath":"/rclone-config","readOnly":true}]}],
    "volumes":[{"name":"rc","secret":{"secretName":"rclone-secret","defaultMode":288}}]}}'

# then, inside the pod:
restic snapshots                          # list every restore point with its date
restic restore <snapshot-id> --target /tmp/r     # whole snapshot
restic restore <snapshot-id> --target /tmp/r --include /db/paperless.pgdump  # just the DB
```

To go back to a moment, take the ID of the newest snapshot in the list from before it:
`restic restore` cannot select by time. `restic dump <id> <path>` streams
a single file to stdout — handy for piping a `.pgdump` straight into `pg_restore`.

> **`HOME=/tmp` is required.** The image runs as uid 65534 with a non-writable `/`, and
> restic aborts its cache setup otherwise, with
> `unable to open cache: mkdir /.cache: permission denied`.
> Note also that `backup-tools` has **no `python3`** (`jq` is present
> from image v1.1.0 onward; older tags lack it), and its `find` is busybox (no
> `-printf`, no `-readable`).

> **Untested in place.** The weekly restore drill restores Keycloak, Gitea and Immich
> to scratch and boots them ("The restore drill failed" below); no application has
> been restored **into production**, and no other app has been restore-tested at all
> (Gitea issue #199).

> **Obsidian/CouchDB restores have two extra constraints.** The snapshot holds CouchDB
> *shard files*, not markdown — restoring produces a database, and the vault only comes
> back once a client re-syncs from it. And the shards are keyed by erlang node name, so
> the restored CouchDB must run with the **same `NODENAME` (`127.0.0.1`)** as the one
> that wrote them; a different value reads as an empty database. Restore into
> `/opt/couchdb/data` with couchdb scaled to 0, then scale back up.

## OpenBao: openbao-0 lost its disk

> Tested on a throwaway cluster with the same chart and config.

Use this when all three pods were stopped and `openbao-0` came back without its data: it
stays in `Init:0/1`, logs `REFUSING to initialize`, and the other two don't start. Leave
`allow-init` off. The data is on `openbao-1` and `openbao-2`.

```bash
kubectl logs -n openbao openbao-0 -c bootstrap-select
# Start the two that have data. Two of three is enough for Raft.
kubectl patch statefulset openbao -n openbao --type merge -p '{"spec":{"replicas":2,"ordinals":{"start":1}}}'
kubectl get pods -n openbao -w        # wait for openbao-1 and openbao-2 to be 1/1
# Bring openbao-0 back; it joins them and copies the data.
kubectl patch statefulset openbao -n openbao --type merge -p '{"spec":{"replicas":3,"ordinals":null}}'
```

Log in with break-glass and run `bao operator raft list-peers`: three voters. If only one of
the other disks survived, there is no quorum: restore the snapshot with the wipe, next section.

## Restore OpenBao from a snapshot

> Steps 2 to 4 tested on a throwaway cluster, step 1 not. Not yet run on the real
> one.

A restore replaces everything in OpenBao: secrets, policies, logins, recovery keys. It needs
the unseal key the snapshot was made with. Apps keep running on the Secrets they have.

1. **Fetch the snapshot.** It is encrypted with the unseal key, so a file on disk is safe as
   long as that key is. Take the image tag from the backup CronJobs.
   ```bash
   kubectl run restic-restore -n openbao --restart=Never --image=ghcr.io/lucid-void/backup-tools:<tag> \
     --overrides='{"spec":{"securityContext":{"runAsUser":65534,"fsGroup":65534},
       "containers":[{"name":"r","image":"ghcr.io/lucid-void/backup-tools:<tag>","command":["sleep","3600"],
       "envFrom":[{"secretRef":{"name":"restic-secret"}}],
       "env":[{"name":"RESTIC_REPOSITORY","value":"rclone:filen:backups/restic/openbao-backup"},
              {"name":"RCLONE_CONFIG","value":"/rclone-config/rclone.conf"},{"name":"HOME","value":"/tmp"}],
       "volumeMounts":[{"name":"rc","mountPath":"/rclone-config","readOnly":true}]}],
       "volumes":[{"name":"rc","secret":{"secretName":"rclone-secret","defaultMode":288}}]}}'
   kubectl exec -n openbao restic-restore -- restic snapshots --no-lock
   kubectl exec -n openbao restic-restore -- restic dump --no-lock latest /work/openbao.snap > openbao.snap
   kubectl delete pod -n openbao restic-restore
   ```
   `latest` is only right if OpenBao was healthy that night; otherwise pass the ID of an
   older snapshot. The `RESTIC_REPOSITORY` override matters: the shared secret points at the Minecraft repo.
2. **Only if OpenBao is broken or must be rebuilt: wipe it.** This deletes all data in it, so
   check `openbao.snap` is there and not empty first. A healthy cluster skips this step.
   First set `allow-init` to `"true"` in `openbao/app/bootstrap-configmap.yml`, merge it and
   wait for Flux; without it the new `openbao-0` waits in `Init:0/1`.
   ```bash
   kubectl scale statefulset openbao -n openbao --replicas=0
   kubectl wait --for=delete pod/openbao-0 pod/openbao-1 pod/openbao-2 -n openbao --timeout=120s
   kubectl delete pvc -n openbao data-openbao-0 data-openbao-1 data-openbao-2
   kubectl scale statefulset openbao -n openbao --replicas=3
   ```
   All three, always: a pod that keeps its old disk comes up as a second, old cluster.
   When all three are ready, set `allow-init` back to `"false"` and merge.
3. **Log in with break-glass and restore.** The password is the current one, from
   `openbao-breakglass`.
   ```bash
   kubectl exec -it -n openbao openbao-0 -c openbao -- bao login -no-print -method=userpass username=breakglass
   kubectl exec -i -n openbao openbao-0 -c openbao -- bao operator raft snapshot restore /dev/stdin < openbao.snap
   ```
   No `-force`. If it asks for one, the unseal key is not the snapshot's.
4. **Log in again and check.** The old token is gone, and the password is now the one from
   the time of the snapshot.
   ```bash
   kubectl exec -n openbao openbao-0 -c openbao -- bao operator raft list-peers
   kubectl exec -n openbao openbao-0 -c openbao -- bao kv metadata get -mount=kv homebox/app
   kubectl get externalsecret -A
   shred -u openbao.snap
   ```
   Then issue the bots' login again: `design/decisions/openbao.md`, "Script logins".

If the restore does not work, fill an empty OpenBao from the sealed copies:
`design/decisions/openbao.md`, "First login" step 4.

## Disaster recovery: rebuild application data from Filen

> **Untested.** Written from the repo state. It strings existing procedures
> together and none of it has been run end to end. Correct it on first use.

Use this when the app data is gone everywhere except the restic repositories on Filen:
the cluster and the Synology are both lost, or the Synology alone is (then start from
"The Synology is lost" below). **If the Synology survived, you don't need this.**
democratic-csi derives each PVC's directory from its namespace and name
(`design/docs/storage.md`, "Deleting a PVC does NOT delete the data"), so a cluster
rebuilt from git re-attaches the old data. Stop after step 2 and check the apps.

**Before you start, you need:** the Sealed Secrets controller key backup and the SOPS age
key that decrypts it. The restic and rclone credentials for Filen exist only as
SealedSecrets, so **without that key backup nothing on Filen can be decrypted**
(`design/docs/secrets.md`, "Backing Up the Controller Key"). Gitea runs in-cluster, so the repo comes
from GitHub.

1. **Rebuild the cluster from git.** Follow "Recreate all control planes"; its step 5
   restores the Sealed Secrets key. Gitea doesn't exist yet, so point Flux at GitHub
   straight away ("Gitea down: point Flux at GitHub").
2. **Stop the backups before they back up empty volumes.** Every app comes up on a new,
   empty PVC and every database starts empty. A nightly job would push empty snapshots
   into the repos you are about to restore from, and its `forget --prune` keeps counting
   days. Suspend them all until step 6, the owning Flux Kustomization first: Flux reverts
   every `kubectl` edit of an object it manages, also of a field that Git doesn't set.
   ```bash
   # the last column is the owning Kustomization
   kubectl get cronjob -A -L kustomize.toolkit.fluxcd.io/name | grep -E 'backup|etcd-snapshot|drill'
   flux suspend kustomization <owner>
   kubectl patch cronjob <name> -n <ns> --type merge -p '{"spec":{"suspend":true}}'
   ```
3. **Gitea first**, so Flux can move off GitHub. Restore `gitea-backup` (`/db/gitea.pgdump`
   plus `/data`; steps 4 and 5 below show how), then follow "Gitea restored from backup"
   and switch Flux back.
   Then OpenBao: `openbao-0` waits in `Init:0/1` until `allow-init` is `"true"` in
   `openbao/app/bootstrap-configmap.yml`. Merge that, wait for three ready pods, set it back to
   `"false"`, then follow "Restore OpenBao from a snapshot" without its step 2 (nothing to
   wipe). Homebox doesn't deploy until its value is back.
4. **Re-seed Postgres, one database at a time, with its app scaled to 0.** Sources:
   - `postgres-backup` → `/db/<db>.pgdump` for every name in
     `kubernetes/apps/postgres/backup/app/databases.yml`;
   - `immich-backup` → `/db/immich.pgdump`, `paperless-backup` → `/db/paperless.pgdump`,
     `gitea-backup` → `/db/gitea.pgdump`.

   The `Database` CRs have already created each database, empty and owned by its role,
   and an app that has booted once has run its migrations into it. So restore with
   `--clean` and give the objects back to the app's role. Use the restic pod from "Restore
   an application backup from a given date" (in the app's namespace, where its
   `restic-secret` is). There, `restic restore latest --target /tmp/r --include
   /db/<db>.pgdump`. Then, from your workstation:
   ```bash
   kubectl cp <ns>/restic-restore:/tmp/r/db/<db>.pgdump ./<db>.pgdump
   PRIMARY=$(kubectl get cluster postgres -n postgres -o jsonpath='{.status.currentPrimary}')
   kubectl exec -i -n postgres "$PRIMARY" -c postgres -- \
     pg_restore -U postgres --clean --if-exists --no-owner --role=<db-owner> -d <db> < ./<db>.pgdump
   shred -u ./<db>.pgdump
   ```
   The restore drill loads the same dumps with `pg_restore --no-owner --no-acl` into an
   empty database, and the dumps create their own extensions (`vector`, `vchord`). That
   part is proven. `--role` and `--clean` against a live database aren't. If an extension
   fails under `--role`, create it first as `postgres` and re-run.
   Do **Keycloak's** database before Keycloak's first boot if you can. Hold it at 0 the
   way step 2 of "Keycloak break-glass" does. Otherwise its `KeycloakRealmImport` builds
   a fresh `homelab` realm, which `--clean` then replaces.
5. **Restore each app's PVC content, app scaled to 0.** Extend the restic pod in "Restore an
   application backup from a given date" with the app's PVC, mounted at the path the
   backup script used (`restic backup … /library`, `/data`, `/media` and so on, in each
   app's `backup/app/script-configmap.yml`). Then `restic restore latest --target /` puts
   every file back at its own path. Mind the uid each app runs as (the backup jobs'
   `securityContext`). Obsidian/CouchDB has the extra constraints listed in that section.
6. **Check it, then turn the backups back on.**
   - Logins: Keycloak's restored database holds the same users and the same `sub` claims,
     so app SSO links stay valid. The re-linking in `design/decisions/keycloak.md`
     ("Account re-linking") is needed only if the realm came from the import instead.
   - Gatus all green; `coverage-audit` reports nothing new.
   - Un-suspend every CronJob from step 2 (the same patch with `false`), then
     `flux resume kustomization <owner>`. Run one backup by hand and read its log.
   - Run the restore drill ("The restore drill failed" has the manual commands).

Not covered: the Plex config, Gotify, Gatus, Grafana and Degoog are deliberately not
backed up (`design/decisions/backups.md`), so they come back from git as fresh installs.
Also not covered: anything on `openebs-hostpath` that has no backup job.

## The Synology is lost

> **Untested.** Written from the repo state. Never performed here. Correct it
> on first use. Where the repo doesn't say, it says "unknown — owner to fill in".

**What lives on it** (`design/docs/storage.md`, "Synology Share Layout"):
`/volume2/Kubernetes` (every `nfs-client` PVC, including both CNPG instances),
`/volume2/Media` (the static `media-nfs` PV) and the `Homelab` share's `_keys` folder (the
Sealed Secrets key backup). **What doesn't:** etcd and the Talos VMs
(Proxmox `local-lvm`), and every `openebs-hostpath` volume: Plex config, Minecraft
worlds, CouchDB. Those keep running, so the cluster itself survives a dead NAS.

1. **Back up the Sealed Secrets key somewhere else, now.** The only backup file
   of it was on the Synology, and the running cluster still holds the key. Follow
   "Backing Up the Controller Key" (`design/docs/secrets.md`), but write the encrypted
   file to a location that isn't the Synology. Without it the Filen backups can't be
   decrypted once the cluster goes too.
2. **Suspend the backup CronJobs** (step 2 of "Disaster recovery: rebuild application data
   from Filen"). Every app and every database is down or empty until step 6.
3. **Rebuild the NAS at the same address**, `172.16.20.2`, still answering as
   `synology.<domain>` (Blocky's `blocky.conf` and `infra/terraform/external.tf` already
   say so). Recreate the shared folders `Kubernetes` and `Media` on `volume2` with NFS
   (v4) exports to the Talos nodes, and `Homelab` (SMB, for the workstation). Export rules, squash setting and pool layout:
   unknown — owner to fill in. DSM settings the rest of the lab depends on:
   - network UPS client of the NUT Pi `172.16.20.7`, UPS name `ups`, login `monuser`
     (`design/decisions/ups.md`, "Never rename `ups`");
   - "Restart automatically when power supply issue is fixed" (same file, Recovery).
4. **Re-attach storage.** democratic-csi mounts `synology.<domain>:/volume2/Kubernetes`
   only at controller start (a `postStart` hook), so restart its controller
   (`kubectl get deploy -n democratic-csi`, then `kubectl rollout restart`). The static
   `media-nfs` PV points at `/volume2/Media` by path, so it works again once the export
   exists. Restart the media pods. Existing `nfs-client` PVs point at subdirectories that
   no longer exist, and whether a mount recreates them is unknown. If an app's mount
   fails, scale it to 0, delete its PVC, and let Flux recreate it.
   **Postgres:** both CNPG instances lost their data together. CNPG runs `initdb` only
   when it creates a `Cluster`, so deleting the instance pods and PVCs of the existing one
   leaves it stuck instead of bootstrapping it again. Recreate the `Cluster` itself. Its
   PVCs carry an owner reference to it, so they go with it:
   ```bash
   flux suspend kustomization postgres-cluster
   kubectl delete cluster postgres -n postgres
   kubectl get pv | grep 'postgres/postgres-'   # Released (Retain): delete these PVs too
   flux resume kustomization postgres-cluster
   ```
   Flux recreates the `Cluster`, CNPG initialises it empty, and the `Database` CRs create
   each database again. Then re-seed it.
5. **Restore the data from Filen.** Steps 4–6 of "Disaster recovery: rebuild application
   data from Filen": Postgres per database (Keycloak first), then each PVC.
   **`/volume2/Media` is not on Filen**: no job backs it up, and coverage-audit exempts
   `media/media-nfs` as "the Synology media share itself". Films and series come back by
   re-downloading through Sonarr and Radarr once their databases are restored. Anything
   else under `Media` is gone.
6. **Restore the key folder.** Re-mount `/mnt/Homelab` on the workstation (configured in
   `nixos-dotfiles`), create `/mnt/Homelab/_keys` and put the new Sealed Secrets key backup
   there.
7. Un-suspend the backups and run each once (step 6 of the Filen section).

## The restore drill failed

The weekly drill (`design/decisions/backups.md`, "Restore drill") reports to Gotify.
Start from the title of the message; the body carries the last ten log lines.

| Gotify title | Meaning | First step |
|---|---|---|
| `Restore drill: restore ✗` | Stage 1 could not pull from Filen, or the newest snapshot is over 48 h old | Check last night's backup of the app the log names; a stale snapshot means the **backup** is failing |
| `Restore drill: sso ✗` | Keycloak or Gitea did not boot on the restored data, or the login / repository check failed | Read the body: `login stopped at:` names the page it got stuck on |
| `Restore drill: immich ✗` | Immich did not boot, or a sampled photo does not match the database | Read the body: `checksum mismatch:` names the file |
| `ISOLATION BROKEN` in an `sso ✗` / `immich ✗` body | A boot pod could reach the internet, the Kubernetes API or cluster DNS; it stopped before any login | Check `networkpolicy.yml` and `kubectl get cnp -n restore-drill`; do not re-run until the policy is fixed |
| `… stale — bump the image` | The drill's pinned image is older than production; nothing was tested | Raise the tag and the matching `*_IMAGE_VERSION` env in `cronjob-sso.yml` / `cronjob-immich.yml` |
| alert `RestoreDrillNotPassing` / `RestoreDrillNeverPassed` | No ✓ for 9 days | `kubectl get cronjob,job -n restore-drill` — is it suspended, or failing before it can report? |

Re-run by hand, in order — the boot jobs refuse to start unless `drill-restore` finished
the same day, and `drill-immich` wipes the scratch volume when it ends:

```bash
kubectl -n restore-drill create job --from=cronjob/drill-restore drill-restore-manual
kubectl -n restore-drill logs -f job/drill-restore-manual        # wait for "READY written"
kubectl -n restore-drill create job --from=cronjob/drill-sso drill-sso-manual
kubectl -n restore-drill logs -f job/drill-sso-manual -c driver
kubectl -n restore-drill create job --from=cronjob/drill-immich drill-immich-manual
kubectl -n restore-drill logs -f job/drill-immich-manual -c driver
```

Each app runs as its own container in the boot pod, so its log is one `-c` away:
`-c keycloak`, `-c gitea`, `-c load-sso`, `-c fsck`, `-c immich-server`, `-c load-immich`,
`-c postgres`. A boot pod that fails in an init container (`load-sso`, `load-immich`)
never starts its driver; the loader reports to Gotify itself. A failed run's pod and logs
stay for a week (until the next scheduled run).

Common causes that are **not** a broken backup:

- **`login stopped at:` a Keycloak page** — the `restore-drill` user's password was
  rotated, a required action was added to it, or it was removed from the Gitea `user`
  group. The fix is in Keycloak, and the drill passes once a backup taken after the fix
  is restored.
- **`the drill-user Secret is missing`** — `drill-user-sealed.yml` is not in the
  kustomization.
- **`no restore from today`** — a boot job ran without `drill-restore` that day.
- **Mirrored `restic-*` Secrets are empty** — Reflector's hourly resync has not run
  since the namespace was created; wait for it.

## Keycloak break-glass: locked out of the admin console

> **Tested on a throwaway cluster only**, up to logging in as `breakglass`. Never performed here.

Use this when nobody can log in to the **master** realm console
(`https://sso.<domain>/admin/master/console/`): the `admin` password or its 2FA is lost,
`admin` was deleted, or a realm change locked it out. It creates a temporary master-realm
admin straight in the database. Every app gated on Keycloak keeps working throughout, apart
from the minutes Keycloak is down in step 2. The local admins of single apps (Gitea,
Jellyfin, LiteLLM, OpenBao's `breakglass`) do not help here. `keycloak-initial-admin` is no help either: its
`temp-admin` does not exist (`design/decisions/keycloak.md`, "Other gotchas").

1. **Note the production image**, so the one-off pod runs the same Keycloak version:
   ```bash
   kubectl get statefulset keycloak -n keycloak -o jsonpath='{.spec.template.spec.containers[0].image}'
   ```
2. **Stop Keycloak** so nothing else writes to the realm tables while the admin is added.
   Suspend Flux first, or it puts `instances: 1` straight back:
   ```bash
   flux suspend kustomization keycloak
   kubectl patch keycloak keycloak -n keycloak --type merge -p '{"spec":{"instances":0}}'
   kubectl get pods -n keycloak          # wait until no keycloak-0
   ```
3. **Create the temporary admin.** Generate the password in your own terminal. Never do
   this in an agent session; the value would land in its transcript.
   ```bash
   BG_PASS=$(openssl rand -hex 24); echo "$BG_PASS"    # keep it for step 4
   kubectl create secret generic keycloak-breakglass -n keycloak \
     --from-literal=username=breakglass --from-literal=password="$BG_PASS"
   cat > /tmp/kc-breakglass.yaml <<'EOF'
   apiVersion: v1
   kind: Pod
   metadata:
     name: keycloak-breakglass
     namespace: keycloak
     labels: {app: keycloak-breakglass}   # Postgres's network policy lets this in
   spec:
     restartPolicy: Never
     containers:
       - name: kc
         image: <image from step 1>
         args:
           - bootstrap-admin
           - user
           - --username:env=BG_USER
           - --password:env=BG_PASS
           - --no-prompt
         env:
           - {name: KC_DB, value: postgres}
           - {name: KC_DB_URL, value: "jdbc:postgresql://postgres-rw.postgres.svc.cluster.local:5432/keycloak?sslmode=disable"}
           - {name: KC_DB_USERNAME, valueFrom: {secretKeyRef: {name: keycloak-role-password, key: username}}}
           - {name: KC_DB_PASSWORD, valueFrom: {secretKeyRef: {name: keycloak-role-password, key: password}}}
           - {name: KC_FEATURES, value: "client-admin-api:v2"}
           - {name: BG_USER, valueFrom: {secretKeyRef: {name: keycloak-breakglass, key: username}}}
           - {name: BG_PASS, valueFrom: {secretKeyRef: {name: keycloak-breakglass, key: password}}}
   EOF
   kubectl apply -f /tmp/kc-breakglass.yaml
   kubectl logs -f -n keycloak keycloak-breakglass      # expect the user to be created in master
   ```
   The env and `KC_FEATURES` mirror `kubernetes/apps/keycloak/keycloak/app/keycloak.yml`.
   The restore drill boots the same upstream image with plain `--db*` options
   (`restore-drill/app/cronjob-sso.yml`), so the image needs no prior build step.
   The log must say `Created temporary admin user with username breakglass`. If it shows a
   usage error, check `kc.sh bootstrap-admin user --help` in the same image.
4. **Bring Keycloak back and repair the real admin.**
   ```bash
   kubectl delete pod keycloak-breakglass -n keycloak
   flux resume kustomization keycloak        # restores instances: 1
   ```
   Log in to the master console as `breakglass`, then fix `admin`: reset its password,
   remove the lost OTP credential, or recreate it with the `admin` realm role. Log in
   as `admin` to prove it works.
5. **Remove the break-glass account and its traces.** In the master console delete
   `breakglass`, then:
   ```bash
   kubectl delete secret keycloak-breakglass -n keycloak
   rm /tmp/kc-breakglass.yaml; unset BG_PASS
   ```

If the database itself is gone, this is the wrong procedure: restore the `keycloak`
database first ("Restore an application backup from a given date"; Keycloak's dump comes
from `postgres-backup`).

## Rebuild the paperless search index

`paperless-backup` deliberately excludes `/data/index` — it is the derived full-text
search index, not source data. After restoring a paperless snapshot, rebuild it:

```bash
kubectl exec -n paperless deploy/paperless-app -c app -- \
  document_index reindex
```

Until that runs, documents are present and readable but full-text search returns
nothing. The classification model (`/data/classification_model.pickle`) *is* in the
snapshot, but also regenerates on its own schedule, so a stale one is harmless.

## etcd force-new-cluster (quorum already broken)

If etcd has lost quorum, pick the node with the most recent data. Add a temporary patch in `talconfig.yaml` for that node:

```yaml
patches:
  - |-
    cluster:
      etcd:
        extraArgs:
          force-new-cluster: "true"
```

Apply, wait for it to be healthy, then wipe EPHEMERAL on the other nodes so they rejoin:

```bash
talosctl reset --system-labels-to-wipe EPHEMERAL \
  --nodes 172.16.20.12,172.16.20.13 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --reboot
```

After they rejoin, remove the `force-new-cluster` patch, regenerate, and apply.
