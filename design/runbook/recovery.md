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
- [The restore drill failed](#the-restore-drill-failed)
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
mise exec -- kubectl get cluster postgres -n postgres \
  -o jsonpath='{.status.instancesReportedState}{"\n"}'
```

Then rebuild the replica. **Order matters, and both steps are required:**

```bash
# 1. Move PGDATA aside from INSIDE the pod. Renaming, not deleting, keeps a fallback.
#    Safe because the replica's postmaster is already down (no socket in /controller/run).
mise exec -- kubectl exec -n postgres postgres-2 -c postgres -- \
  mv /var/lib/postgresql/data/pgdata /var/lib/postgresql/data/pgdata.broken

# 2. Delete BOTH the pod and the PVC. The PVC is what matters: CNPG only runs
#    pg_basebackup from a `<cluster>-<n>-join` Job, and it only creates that Job when
#    the instance's PVC is ABSENT. Emptying PGDATA alone does NOT trigger it — the
#    instance manager just dies on `stat .../pgdata: no such file or directory`.
mise exec -- kubectl delete pod postgres-2 -n postgres --wait=false
mise exec -- kubectl delete pvc postgres-2 -n postgres --wait=false

# 3. Watch the join Job, then the primary roll
mise exec -- kubectl get jobs -n postgres -w    # postgres-2-join → Complete
mise exec -- kubectl get cluster postgres -n postgres -w
```

Step 1 is load-bearing and is the non-obvious part. `nfs-client` derives its share path
from `<namespace>-<pvcname>` (`idTemplate` in the democratic-csi values) and the class is
`Retain`, so the **recreated PVC re-adopts the exact same directory**. Skip the
rename and `pg_basebackup` finds a populated PGDATA and you are back where you started.
Same trap as the Gitea valkey rebuild; see `design/docs/storage.md`.

The first join attempt may `Error` if the primary crashes mid-basebackup — the Job
retries on its own. At ~500 MB the basebackup takes seconds, so it completes even
between crashes of a sick primary. Once the replica is Ready the cluster reaches
`Cluster in healthy state` and CNPG immediately performs the deferred primary update —
with `primaryUpdateMethod: switchover` that is a switchover to the fresh replica, so the
primary may now be the other pod.

Verify before cleaning up, then reclaim the space:

```bash
mise exec -- kubectl exec -n postgres postgres-1 -c postgres -- psql -U postgres -xtAc \
  "select application_name, state, replay_lag, sent_lsn, replay_lsn from pg_stat_replication;"
# want: state=streaming, sent_lsn == replay_lsn, sub-second replay_lag

mise exec -- kubectl exec -n postgres postgres-2 -c postgres -- \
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
sops -d /mnt/backups/keys/sealed-secrets-key.sops.yaml | kubectl apply -f -

# 6. Bootstrap Cilium + Sealed Secrets (Phase 9)
helmfile --file kubernetes/bootstrap/helmfile.yml apply --skip-diff-on-install --suppress-diff

# 7. Install Flux (Phase 11)
kubectl create namespace flux-system
kubectl apply -f kubernetes/bootstrap/flux/github-deploy-key.sealed.yml
kubectl apply -k kubernetes/bootstrap/flux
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

> **Untested.** No etcd snapshot has been restore-tested end-to-end (TODO.md →
> Planned, "No backup has ever been restore-tested end-to-end"). Treat the steps above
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
mise exec -- kubectl run restic-restore -n paperless --rm -it --restart=Never \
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

`restic restore latest --time "2026-07-15 04:00:00"` picks the newest snapshot at or
before a timestamp, which is easier than copying an ID. `restic dump <id> <path>` streams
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
> (TODO.md → Planned, "Restore-test one backup end to end").

> **Obsidian/CouchDB restores have two extra constraints.** The snapshot holds CouchDB
> *shard files*, not markdown — restoring produces a database, and the vault only comes
> back once a client re-syncs from it. And the shards are keyed by erlang node name, so
> the restored CouchDB must run with the **same `NODENAME` (`127.0.0.1`)** as the one
> that wrote them; a different value reads as an empty database. Restore into
> `/opt/couchdb/data` with couchdb scaled to 0, then scale back up.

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
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-restore drill-restore-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-restore-manual        # wait for "READY written"
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-sso drill-sso-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-sso-manual -c driver
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-immich drill-immich-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-immich-manual -c driver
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

## Rebuild the paperless search index

`paperless-backup` deliberately excludes `/data/index` — it is the derived full-text
search index, not source data. After restoring a paperless snapshot, rebuild it:

```bash
mise exec -- kubectl exec -n paperless deploy/paperless-app -c app -- \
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
