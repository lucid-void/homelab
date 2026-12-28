# CloudNativePG

**Contents:** Current state · Generated passwords · Rules · Verify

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

**Passwords.** One Secret per managed role in the `postgres` namespace is the single source
of truth: `{app}-role-password`, generated in the cluster (next section). Reflector
(in `kube-system`) mirrors each one into the app namespace via
`reflector.v1.k8s.emberstack.com/reflection-auto-*` annotations on the Secret template, so
no app needs a duplicate. Apps read the `password` key via `secretKeyRef`.

Gitea does the same through its chart's `gitea.additionalConfigFromEnvs`
(`design/decisions/gitea.md`).

CNPG applies a changed role password at once only when the Secret carries the label
`cnpg.io/reload: "true"`. Without it the change waits for the next reconcile of the
`Cluster`, while Reflector has already given the app the new password. Of the Secrets in
use, only the generated `{app}-role-password` ones have the label today.

**Major-version upgrades** are CNPG's offline in-place `pg_upgrade --link`, triggered by
a new `major` in the `ClusterImageCatalog` plus `imageCatalogRef.major`. Every database
and every app on Postgres is down for its duration. The procedure is in
`design/runbook/operations.md`, "Upgrade Postgres to a new major version". The 17 → 19
upgrade has run on the cluster (`blocky-logs`, in place),
and both clusters now run 19, so the 17 catalog entry is removed. An upgrade moves more
than the catalog: every `pg_dump` client (`backup-tools`) has to be the new major too,
because `pg_dump` refuses to dump a newer server. `blocky-logs` uses the same catalog
with its own `imageCatalogRef.major`: move it in a separate PR, by the same procedure,
with no dumps to take, and drop the old catalog entry only after both clusters report
the new major in `status.pgDataImageInfo`.

**Network policy** (`cluster/app/networkpolicy.yml`): an ingress allowlist for the
`postgres` namespace, in an **audit stage**: nothing is dropped yet, and egress is not
restricted. Both policies set `enableDefaultDeny.ingress: false`, so Cilium adds a catch-all
allow below the named rules. Hubble still reports which rule let each new connection in, so
one with no policy name is a client the allowlist misses.

Cilium's own audit mode (`verdict=AUDIT`) is not used. It is either agent-wide
(`policyAuditMode`), which would also stop enforcing the `openbao`, `gitea-runner` and
`restore-drill` policies, or set per endpoint with `cilium-dbg`, which is lost when the
agent restarts and would then start dropping.

## Generated passwords

`kubernetes/apps/postgres/role-passwords/` (Kustomization `postgres-role-passwords`) holds one
`Password` generator, `postgres-role`, and one ExternalSecret per role. External Secrets makes
the password in the cluster: it is not in git, and OpenBao is not involved. The old
`{app}-role-secret` SealedSecrets are gone, so no app can go back to a sealed password by
reverting its own move: revert the commit that deleted the sealed files together with it.

```
ExternalSecret ──> Secret postgres/{app}-role-password ──> CNPG sets the role's password
                                                       └──> Reflector copy in the app's namespace ──> Reloader restarts the app
```

**Rotate:** change the app's `homelab/rotated` annotation in `externalsecrets.yml` and merge. The
running pod can't open new connections until Reloader has replaced it. Keycloak's operator does
this itself, within about a minute, without Reloader (`keycloak.md`).

**Not while the app's own backup Job runs.** A Job that has not dumped yet still has the old
password and fails. Moving an app or reverting the move also changes its Deployment, so Helm
starts the app again in the middle of the file copy.

**What makes a new password** (`refreshPolicy: OnChange`): any change to the ExternalSecret's
spec, labels or annotations, and recreating it. The labels include the ones Flux adds, so
renaming the Kustomization or changing its `commonMetadata` rotates every password in it.
Postgres and the app follow each time. A Flux re-apply without a change, an ESO restart and a
change to the generator do not make one.

- **A deleted Secret does not come back, and its ExternalSecret still says Ready.** Reflector
  deletes the copy too. The app keeps running until its next restart. Rotate to repair it.
- **`postgres-cluster` waits for `postgres-role-passwords`**, because CNPG does not retry a
  missing Secret (see Rules). So while ESO is not ready, Flux holds back changes to
  Postgres and to everything that depends on it. What runs keeps running.
- **On a rebuild every password is new.** The dumps hold no role passwords, so restored
  data works with it.

**Move another app here:**

1. Copy the ExternalSecret in `externalsecrets.yml`. Change the names, `username`, the
   annotation date and the Reflector namespaces. Use a new Secret name, `{app}-role-password`.
2. Point `passwordSecret.name` in `cluster/app/cluster.yml` at it, and every `secretKeyRef`
   of the app, backup jobs included (`grep -rn '{app}-role-secret' kubernetes`).
3. Set `secret.reloader.stakater.com/reload: {app}-role-password` on the app's controller,
   unless it has `reloader.stakater.com/auto: "true"`, which already covers the Secret.
4. Check that the app takes the password from its environment, not from a config file. If it
   keeps its own copy, first add a step that rewrites the copy at every start, in its own
   commit, so that the move can be reverted without it (FreshRSS: `oidc-apps.md`).
5. Keep the SealedSecret until the app has run on the new Secret for a while, then delete it.
   From then on the move can only be reverted together with that deletion.

## Rules

- **A new client of the shared cluster needs a rule in `networkpolicy.yml`** — today a
  missing one only shows up in the query under Verify; once enforced it is a connection
  timeout. Match a Job by ServiceAccount or by a pod label you set: its `job-name` label
  changes every run.
- **Remove `enableDefaultDeny` from both policies in one commit when enforcing** — default
  deny applies as soon as any policy selecting the pod asks for it.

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
- **Add `cnpg.io/reload: "true"` to `spec.template.metadata.labels` of a role's
  SealedSecret before rotating its password** — template metadata is not encrypted, so
  this needs no re-seal.
- **Drop a removed app's database and role in two merges, database first** — a `Database` with
  `ensure: absent`, then `ensure: absent` on the role in `managed.roles`. The operator (checked
  on 1.31) does not retry a role drop on a timer: one that failed because the role still owned a
  database stays in `cannotReconcile` after that database is gone, until something else changes
  the `Cluster` (the nudge below). Other roles are not held up. A failed database drop is retried
  every 30 s, but Flux still reports Ready: check `APPLIED` in `kubectl get database -n postgres`.
  Removing the `absent` entries afterwards touches nothing in Postgres.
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
kubectl get cluster postgres -n postgres
kubectl get cluster postgres -n postgres -o jsonpath='{.status.managedRolesStatus}'
kubectl get cluster postgres -n postgres -o jsonpath='{.status.image}'
```

Clients the network policy misses (audit stage). Hubble keeps only a few minutes of flows and
reports only new connections, so leave the last command running:

```bash
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &
hubble observe --server localhost:4245 --follow \
  --type policy-verdict --traffic-direction ingress --to-namespace postgres -o jsonpb \
  | jq -r --unbuffered '.flow | select(any(.ingress_allowed_by[]?; .name) | not)
      | [.time, .verdict, .source.namespace, .source.pod_name, (.source.labels // [] | join(",")),
         .destination.pod_name, .l4.TCP.destination_port] | @tsv'
```
