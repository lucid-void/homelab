# CloudNativePG

**Read before editing:** `kubernetes/apps/postgres/`, `kubernetes/apps/*/database/`, `kubernetes/apps/kube-system/reflector/`

## Current state

One shared CNPG cluster, `postgres` in the `postgres` namespace (primary + one read
replica), chart `cloudnative-pg`. It is configured
`primaryUpdateStrategy: unsupervised` (the default) + `primaryUpdateMethod: switchover`,
and `ENABLE_INSTANCE_MANAGER_IN_PLACE_UPDATES` is unset (default `false`).

A second, single-instance cluster, `blocky-logs` in `network`, holds only Blocky's query log.
It is separate because the NUT Pi reaches it over the LAN at `172.16.20.54:5432`, which must
not expose the database behind SSO. It isn't backed up and needs no managed roles
(`design/decisions/dns.md`). Everything below describes the shared cluster.

**Backups are logical dumps only.** There is **no** `ScheduledBackup`/`Backup`/
`barmanObjectStore` — no WAL archiving, no PITR. The only DB backup is the
`postgres-backup` CronJob (03:30) doing `pg_dump` off the read replica. Consequence:
CNPG 1.31's removal of in-tree Barman Cloud support is a non-event here. Apps that run their
own quiesced backup job are excluded from `postgres-backup`'s `databases.yml` list.

**Passwords.** CNPG managed-role secrets (`{app}-role-secret`) in the `postgres`
namespace are the single source of truth. Reflector (in `kube-system`,
emberstack/reflector chart `7.*`) mirrors each one into the app namespace via
`reflector.v1.k8s.emberstack.com/reflection-auto-*` annotations on the SealedSecret
template, so no app needs a duplicate SealedSecret. Apps read the `password` key via
`secretKeyRef`.

Gitea is the exception: its chart offers only `extraEnvFrom` (no per-key `valueFrom`),
so a `gitea-db-bootstrap` Job remaps `password` → `GITEA__database__PASSWD` into a
separate Secret consumed through `extraEnvFrom`.

**Major-version upgrades** are CNPG's offline in-place `pg_upgrade --link`, triggered by
a new `major` in the `ClusterImageCatalog` plus `imageCatalogRef.major`. Every database
and every app on Postgres is down for its duration. The procedure is in
`design/runbook/operations.md`, "Upgrade Postgres to a new major version". The 17 → 19
upgrade has run on the cluster: `blocky-logs` moved in place on 2026-12-20 (PR 233),
and both clusters now run 19, so the 17 catalog entry is removed. An upgrade moves more
than the catalog: every `pg_dump` client (`backup-tools`) has to be the new major too,
because `pg_dump` refuses to dump a newer server. `blocky-logs` uses the same catalog
with its own `imageCatalogRef.major`: move it in a separate PR, by the same procedure,
with no dumps to take, and drop the old catalog entry only after both clusters report
the new major in `status.pgDataImageInfo`.

## Rules

- **Leave `enableSuperuserAccess: true` on the shared cluster** — the backup CronJob
  dumps every database as `postgres`, and the immich extension job needs superuser to
  create its extensions; turning it off breaks both silently at the next run.
- **Expect a write interruption on any CNPG *minor* operator bump** — the bump changes
  the instance manager, and with in-place updates off the operator does a rolling update
  of the Postgres pods, replica first then primary. With `primaryUpdateMethod: switchover`
  the updated replica is promoted before the old primary restarts, so writes stall only
  for the switchover. The ~2–5 min outage measured earlier was under the old default,
  `restart` (phase `Primary instance is being restarted without a switchover`); the
  switchover path has not been timed yet.
- **Keep `primaryUpdateMethod: switchover`, and never rely on which pod is primary** —
  after every rolling update the primary is the other pod. Clients must use the
  `postgres-rw` / `postgres-ro` Services, never `postgres-1` by name. With the replica
  down there is nothing to promote, and CNPG falls back to restarting the primary in
  place.
- **Do not panic when Paperless CrashLoopBackOffs through an operator bump** — it exits
  1 and then self-recovers. Immich, gitea, freshrss, sonarr/radarr and romm
  reconnect without restarting.
- **Confirm `kubectl get cluster postgres -n postgres` reports
  `Cluster in healthy state` with 2 ready before declaring an upgrade done** — the
  HelmRelease going Ready says nothing about the database pods.
- **Nudge the `Cluster` object after adding any new Postgres-backed app** — adding a
  service adds its `{app}-role-secret` SealedSecret (in `{app}-database`) *and* its
  managed role (in `postgres-cluster`). They reconcile near-simultaneously, and if CNPG
  evaluates the role before Sealed Secrets has decrypted the secret it records
  `cannotReconcile: failed to get password secret … not found` and **never retries** —
  the status stays frozen indefinitely. Cascade: no role → the `Database` CR fails
  `role "x" does not exist` → no DB → the app crash-loops on
  `password authentication failed` (`28P01`). Expect this on *every* new app.
- **`flux reconcile` does not fix the managed-role race** — the `Cluster` object already
  matches git, so no watch event fires. Annotate it instead:
  `kubectl annotate cluster postgres -n postgres reconcile-nudge="$(date +%s)" --overwrite`,
  then remove the annotation.
- **A replica that cannot rejoin blocks *all* image rollouts** —
  `pg_rewind: could not find common ancestor of the source and target cluster's timelines`
  means that replica's PGDATA is unrecoverable, and CNPG then refuses any
  rolling update because it will not roll pods while it cannot read every instance's
  status (`Instance Status Extraction Error: HTTP communication issue`). An image fix
  lands in `status.image` and stops there while the pods keep running the bad tag.
- **Rebuilding that replica needs BOTH a PGDATA rename AND a PVC delete** — CNPG only
  runs `pg_basebackup` from a `<cluster>-<n>-join` Job and only creates that Job when
  the PVC is **absent** (emptying PGDATA alone just makes the instance manager die on
  `stat .../pgdata`), while the rename is required because `nfs-client` re-adopts the
  same `<ns>-<pvc>` directory on recreate. Full procedure: design/runbook/recovery.md → "Rebuild
  a CNPG replica that cannot rejoin".

## Verify

```bash
mise exec -- kubectl get cluster postgres -n postgres
mise exec -- kubectl get cluster postgres -n postgres -o jsonpath='{.status.managedRolesStatus}'
mise exec -- kubectl get cluster postgres -n postgres -o jsonpath='{.status.image}'
```
