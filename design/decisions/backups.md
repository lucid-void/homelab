# Backups

**Contents:** Current state · Rules · Verify

**Read before editing:** `kubernetes/apps/*/backup/`, `kubernetes/apps/kube-system/etcd-snapshot/`, `kubernetes/images/backup-tools/`

## Current state

Offsite target is restic over an rclone crypt remote to Filen cloud. One restic repo per
job at `rclone:filen:backups/restic/{name}`. Every job is a `CronJob` in the app's own
namespace running `ghcr.io/lucid-void/backup-tools`. `openbao-backup` is the exception: the
image-scan gate fails `backup-tools` up to v1.2.0 for a new use, so it runs the rclone
image and downloads a checksum-pinned restic. Its login and snapshot are init containers, which send
no Gotify message when they fail; `KubeJobFailed` reports those.

| Time | Job | Quiescing |
|---|---|---|
| 00:30 | openbao-backup | none — Raft snapshot over the API |
| 01:00 | `etcd-snapshot` (in `kube-system`) | n/a |
| 01:30 | changedetection-backup | scale to 0 |
| 02:00 | homebox-backup | scale to 0 |
| 02:30 | obsidian-backup | scale to 0 |
| 03:00 | immich-backup | scale to 0 |
| 03:30 | postgres-backup | none — reads the CNPG read replica |
| 04:00 | paperless-backup | scale to 0 |
| 04:30 | media-config-backup | scale to 0: crosswatch, kavita, prowlarr, sabnzbd, seerr, suwayomi, tautulli — sonarr, radarr, romm and tdarr stay up |
| 05:00 | gitea-backup | scale to 0 |
| 05:30 | open-webui-backup | scale to 0 |
| 06:00 | freshrss-backup | none — the database is in Postgres |
| 06:15 | telegram-bot-backup | none — small JSON state files |
| 06:30 | reactive-resume-backup | none — uploads only, the database is in Postgres |
| 07:00 | minecraft-backup | quiesced |

Scale-down jobs go to 0 replicas and come back via `trap cleanup EXIT`.
`immich-backup` is the exception: it scales `immich-server` back to 1 as soon as
`restic backup` returns, before `forget --prune` and `check`, which never touch the live
PVC. The trap still repeats the scale-up for early failures. A SIGKILL (OOM, node
reboot, deadline) skips the trap, so `ImmichServerScaledToZero` (in
`vm-stack/app/vmrules.yml`) fires when `immich-server` has sat at 0 replicas for 30m
with no `immich-backup-*` Job active. homebox and gitea back up
SQLite/repos; immich and paperless dump Postgres plus PVCs into a single
snapshot. Apps with their own quiesced job are excluded from `postgres-backup`'s
`databases.yml` list.

Retention is `--group-by '' --keep-daily 30 --keep-monthly 12`.

**Postgres has no PITR** — no `ScheduledBackup`/`Backup`/`barmanObjectStore`, no WAL
archiving. `postgres-backup`'s logical dump is the only database backup.

**There are no VM/PBS backups.** Recovery is `tofu apply` + talhelper + Flux
reconciliation, with data restored from Filen. **Restore procedures are in
`design/runbook/recovery.md`, not here** — per-app restic and etcd both.

`etcd-snapshot` takes `talosctl etcd snapshot` from the first reachable control plane
(`.11` → `.12` → `.13`), downloading `talosctl` at runtime. Needs three SealedSecrets:
`restic-secret`, `rclone-secret`, `talosconfig-secret`. It is a **secondary** path —
rebuilding from git is primary, so the snapshot only covers in-cluster state git never
held. Never restore-tested.

`backup-tools` bundles bash, curl, **jq** (added in image v1.1.0 — older tags lack
it), kubectl, restic, rclone and postgresql19-client (v1.2.0+; v1.1.0 has 17) — but **not** python3, and its
`find` is busybox (no `-printf`, no `-readable`).

The Dockerfile's `ARG` defaults are the only source of its Alpine, kubectl and rclone
versions; the build workflow reads them from there. Never pass them as build-args from
the workflow: a stale copy there silently overrides the Dockerfile. Bump `IMAGE_VERSION`
in the workflow with every image change, or the build overwrites a tag already in use.

Gotify notifications are priority 5 on success, 8 on failure. The token is in
`gotify-secret`, managed by the `gotify-bootstrap` Job (not a SealedSecret), wired
`optional: true` so jobs run before bootstrap completes.

**Not backed up, by the owner's decision (2026-11-14):** anything configured from git or
quickly redone — the Plex and Jellyfin config PVCs (a lost node means a re-scan), Gotify,
Gatus, Grafana and Degoog. Every PVC without a backup job carries its reason in
`kubernetes/apps/monitoring/coverage-audit/app/exemptions.json`, and `coverage-audit`
reports any PVC that has neither (`design/decisions/monitoring.md`).

`media-config-backup`, `open-webui-backup`, `freshrss-backup`, `telegram-bot-backup` and
`reactive-resume-backup` share one generic script (each job's `script-configmap.yml` holds
the same text), driven by `BACKUP_NAME`, `NAMESPACE` and `SCALE_DOWN`.

### Restore drill

`kubernetes/apps/restore-drill/` — a weekly proof that the Keycloak, Gitea and Immich
backups restore into something that runs. Three CronJobs share one scratch PVC
(`restore-drill-scratch`). Design: `docs/superpowers/specs/2026-11-14-restore-drill-design.md`.
What to do when it fails: `design/runbook/recovery.md`, "The restore drill failed".

| Saturday (UTC) | Job | Network | What it proves |
|---|---|---|---|
| 10:00 | `drill-restore` | internet + DNS + Gotify | the three repos open, the latest snapshot is under 48 h old, the data restores, a 1/52 slice of each repo passes `restic check` |
| 12:00 | `drill-sso` | Gotify only | real Keycloak and Gitea boot on the restored data; a login to Gitea through Keycloak works; repositories are on disk and pass `git fsck` |
| 13:00 | `drill-immich` | Gotify only | real Immich boots on the restored database; about 200 sampled originals match the SHA-1 the database holds; then wipes the scratch PVC |

It reports `Restore drill: sso ✓/✗` and `Restore drill: immich ✓/✗` to Gotify;
`drill-restore` only reports a failure. It does **not** prove a full Immich library
restore (database plus a sample only), older retention points, the operator/chart
rebuild path, or an in-place restore into production.

- **The drill namespace has no RBAC and mounts no production PVC**, and its network is
  default-deny (`networkpolicy.yml`, the only `CiliumNetworkPolicy` objects in the repo).
  Only `drill-restore` reaches the internet, and it runs no restored app. Never add
  either to make something work. Both boot drivers prove it every run (`egress_open` in
  `lib.sh`): before any login they try the internet, the Kubernetes API and cluster DNS,
  and fail with `ISOLATION BROKEN — this pod can reach: …` if any answers.
- **A failed drill pod is kept for a week** — the drill Jobs use
  `ttlSecondsAfterFinished: 604800`, not the backup jobs' 86400, and the K8s-Cleaner
  `failed-pods` rule skips the `restore-drill` namespace. The failed pod holds every
  app's log (`-c keycloak`, `-c gitea`, …); the Gotify body only has the driver's last
  ten lines. Before this, a failed Saturday run was unreadable within 6 hours.
- **Boot pods have no DNS.** Each app listens on a loopback address inside its pod, and
  `hostAliases` points `sso.<domain>` → `127.0.0.2` and `gitea.<domain>` →
  `127.0.0.3`, each serving HTTPS on 443 with a certificate generated at pod start. That
  is what lets the login settings stored in the two databases work unedited. Gotify is
  reached by the IP `drill-restore` wrote into the `READY` marker.
- **`READY` is the handshake.** `drill-restore` wipes the PVC first and writes `READY`
  last; both loaders refuse to run unless its `DRILL_DATE` is today. A boot job run on
  any other day fails with "no restore from today" — run `drill-restore` first.
- **`restore.sh` is read-only by behaviour, not by credential** — Filen has no read-only
  login. Every restic call goes through `r()`, which adds `--no-lock`; the script must
  never call `backup`, `forget`, `prune`, `unlock` or `init`. `tests/test_restore.sh`
  fails if it does.
- **"stale — bump the image" is not a bad backup.** The drill pins its own Keycloak,
  Gitea and Immich images. Production's Keycloak version comes from the operator, so
  the pin can fall behind; an image older than the restored data cannot be trusted to
  read it. The Keycloak and Immich loaders compare versions and report stale; Gitea
  records no app version, so there it shows as "Gitea did not come up" under
  `sso ✗`. Fix: raise the image tag **and** the matching
  `KEYCLOAK_IMAGE_VERSION` / `IMMICH_IMAGE_VERSION` env in the same file (Renovate moves
  both). Gitea can't fall behind on its own: production's version is pinned in the
  HelmRelease values and Renovate moves that pin together with the drill's (the `gitea`
  group in `.github/renovate.json`), so the two always land in one PR at the same
  version — see `gitea.md`.
- **Both drills' Postgres tags equal `imagecatalog.yml`'s, and all three move by hand
  together** — the Immich and SSO drills run the production `postgres-cnpg-immich` image
  (Keycloak and Gitea live on the same shared CNPG cluster), so each dump is checked on
  the exact build production runs, not a stock `postgres` of a different minor. Renovate
  is off for that package in all three places (`.github/renovate.json`); a drill-only
  bump (#346) once had the drill testing a build production does not run. The image has
  no entrypoint: start it with `initdb` + `postgres` as uid 26, as both CronJobs do.
- **Never override `SECRET_KEY`, `INTERNAL_TOKEN` or the JWT secrets on the drill's
  Gitea** — they come from the restored `app.ini`, and the stored login-source secret is
  encrypted with them.
- **The floors (`MIN_KEYCLOAK_USERS`, `MIN_GITEA_REPOS`, `MIN_IMMICH_ASSETS`,
  `MIN_SAMPLE_MATCHED`) are env on the driver containers** — they stop a backup that
  restores cleanly but is empty from passing. Keep them near half the real counts.
- **The `restore-drill` Keycloak user exists only for this** — created by hand in the
  `homelab` realm, member of the Gitea `user` group only, credentials in the
  `drill-user` SealedSecret (keys `username`, `password`). It has to exist in production
  to be inside the backup. Rotating its password means re-sealing, and the drill only
  passes again once a backup taken after the rotation has been restored.
- **The drill's repo credentials are Reflector mirrors under their own names**
  (`restic-gitea`, `restic-postgres`, `restic-immich`, `rclone-secret`), declared
  value-less in `mirrored-secrets.yml` with a `reflects:` annotation, because all three
  sources are called `restic-secret`. The sources allow it through
  `reflection-allowed-namespaces: "restore-drill"` on their SealedSecret templates.
- **A mirror created before its source allows it stays empty until Reflector's hourly
  resync** — Reflector logs `Source … does not permit it` once and does not retry when
  the source's annotation arrives later. Seen on first rollout (2026-11-15); expect it
  again on a cluster rebuild, where the drill namespace and the backup namespaces
  reconcile in no fixed order.
- **Run the drill's tests in the image, not only locally** — busybox differs from GNU
  where it hurts (see the awk rule below):
  `docker run --rm -v "$PWD/kubernetes/apps/restore-drill:/w:ro" --entrypoint bash ghcr.io/lucid-void/backup-tools:<tag> -c 'for t in /w/tests/test_*.sh; do bash "$t"; done'`
  (`test_fsck_gitea.sh` needs `git`, so that one runs locally only).

## Rules

- **busybox awk does not double a backslash in `gsub(/\\/, "\\\\")`** — the failure
  handler every backup script copies therefore emits invalid JSON whenever the last ten
  log lines contain a backslash, and Gotify drops the ✗ message silently. Verified in
  the image 2026-11-15. The drill's `fail_body` escapes with `jq -Rs` instead; the
  backup scripts still use the awk form.

- **The five generic jobs share the `media` namespace's `restic-secret` and
  `rclone-secret`** — as does `openbao-backup`. Reflector mirrors both into `ai`, `freshrss`,
  `monitoring`, `openbao` and `reactive-resume` from
  annotations on the SealedSecret templates in `media/minecraft-backup/app/`. Their
  repos therefore use the same restic password as `minecraft-backup`. Adding a namespace
  means adding it to both annotation lists on both files; template metadata is not
  encrypted, so no re-seal is needed.
- **Never drop the `RESTIC_REPOSITORY` env override on a job that uses the shared
  secret** — the secret's own `RESTIC_REPOSITORY` is the Minecraft repo, so without the
  override the job would back up into it and `forget --group-by ''` would prune
  Minecraft's snapshots. The generic script refuses to run unless the variable equals
  `rclone:filen:backups/restic/$BACKUP_NAME`.
- **`media-config-backup` copies sonarr, radarr, romm and tdarr while they run** — the
  first three keep their database in Postgres, so the PVC is plain config and assets.
  Tdarr's own database is on the PVC and is copied live, on purpose: stopping the server
  nightly would interrupt transcodes that run for hours. Treat a restored Tdarr database
  as possibly inconsistent and be ready to recreate libraries and flows.
- **`media-config-backup` has no `podAffinity` and runs as `2202:2200`** — its eleven apps
  sit on different nodes, and the `nfs-client` CSIDriver has `attachRequired: false`, so
  an RWO claim is not held to one node. The uid matches the media apps' `PUID`/`PGID`,
  so files they write `0600` stay readable.
- **`gitea-backup` mounts `gitea-shared-storage`, Gitea's only data claim** — the old
  `gitea-data` claim was never mounted by Gitea (its `existingClaim` value was a silent
  no-op) and has been removed, but the job backed up that unused volume until
  2026-11-14. Snapshots in the Gitea repo older than that hold a database
  dump but no repositories.
- **`reactive-resume-backup` runs as `1000:1000`, the app's own uid** — the app writes private
  uploads with mode `0600`, which uid 65534 cannot read. An empty volume is a valid backup.
- **`gitea-backup` runs as `1000:1000`, Gitea's own uid** — `/data/gitea` is mode `0700`,
  so as 65534 every snapshot lacked the config tree, including `app.ini` and the keys
  Gitea encrypts its secrets with, and restic exited 3 (first real run, 2026-11-15).
  Snapshots before the fix hold repositories at best, never `app.ini`.
- **Keep `--group-by ''` on every `forget`** — restic defaults to `--group-by host,paths`
  and every Job pod has a unique hostname, so each nightly snapshot forms a *group of
  one* that `--keep-daily 30` trivially keeps: retention deletes nothing and `--prune`
  becomes a permanent no-op. The log tell: N consecutive
  `Applying Policy: keep 30 daily snapshots` / `keep 1 snapshots:` blocks.
- **Every script runs `restic unlock --remove-all` right after the repo-init block** —
  a job killed mid-run (OOM, node reboot, `activeDeadlineSeconds`) leaves a lock that
  blocks *every following night* for that repo, not just its own run. restic only
  auto-expires a lock it can prove is dead, which requires the lock's hostname to match
  the current host, and every Job pod has a unique hostname — so plain `restic unlock`
  does not clear it and `--remove-all` is the only thing that does. Any restic command
  blocked on a held lock exits **11** in ~2s. Observed 2026-08-05 on `immich-backup`
  (`Exit 11`: the snapshot was written, only `forget --prune` and `check` were skipped,
  so Gotify reported a failure against an otherwise intact repo). `--remove-all` is safe
  **here only** because each repo has exactly one job and every CronJob is
  `concurrencyPolicy: Forbid` — never copy it to a repo with concurrent writers, where
  it would delete a live writer's lock.
- **Every restic job needs a writable cache: set `RESTIC_CACHE_DIR` (or a writable `HOME`)** —
  a non-root pod with no `HOME` makes restic use `/.cache`, which it cannot create.
  restic in `backup-tools` v1.2.0 then fails at `restic cat config` with
  `unable to open cache: mkdir /.cache: permission denied`, exit 1; v1.1.0 only warned.
  The pattern is an emptyDir `restic-cache` at `/cache` with `RESTIC_CACHE_DIR=/cache`
  and `HOME=/cache`. immich uses a PVC there to keep the cache warm between runs.
- **Bump `TALOS_VERSION` in the `etcd-snapshot` script alongside every Talos upgrade** —
  it is pinned there and the job downloads that exact `talosctl` at runtime.
- **`etcd-snapshot` also runs `restic check --read-data-subset=1/10`** — spot-checks
  real data, not just metadata.
- **Restore etcd with `talosctl bootstrap --recover-from <snap>` *instead of* plain
  `talosctl bootstrap`** — running both discards the snapshot. Procedure in
  `design/runbook/recovery.md`.
- **Use the official rclone binary from `downloads.rclone.org` in any image that needs
  the `filen` backend** — it arrived in rclone v1.69 and Alpine's `apk add rclone`
  installs something older that lacks it.
- **A backup job whose data PVC is RWO *and* `nfs-client` needs `podAffinity` onto the
  app's node** (homebox) — scale-down happens inside the script, so the job
  mounts the PVC while the app pod still holds it, and an `nfs-client` PV can bind
  anywhere. immich is exempt only because `immich-library` is RWX.
- **A hostpath-backed (`openebs-hostpath`) job must NOT have `podAffinity`** (obsidian) —
  that PV already carries nodeAffinity from its first bind, so the scheduler is
  constrained anyway, while podAffinity on the app pod makes the job unschedulable
  whenever the app is already at 0 replicas — exactly the state a prior failed run
  leaves behind.
- **Exclude derived data the app writes non-world-readable** — most jobs run as uid 65534
  against read-only PVC mounts, so any file the app leaves unreadable fails the whole
  run: restic exits **3** ("snapshot saved, but at least one source file could not be
  read") and `set -e` aborts *after* the snapshot is written but *before*
  `forget --prune` and `check`. The Gotify body then reads like a success
  (`snapshot … saved`) with a one-line
  `Warning: at least one source file could not be read` above it. Paperless's
  Tantivy search index writes `meta.json`/`.managed.json` mode `0600` as uid 1000, hence
  `--exclude=/data/index`; the index is derived data, rebuilt with
  `document_index reindex` (`design/runbook/recovery.md`). Do not instead loosen the backup's
  uid — that couples it to the app image. This is Paperless-specific: it holds because
  only one derived path is unreadable there. When the unreadable set is nearly the
  whole tree and there's no PUID/PGID knob to fix it at the source, loosening the uid
  is correct instead — see changedetection in `design/decisions/changedetection.md`.
- **Diagnose an unreadable-file failure from a pod running as the backup's uid with the
  same read-only mounts** — a `find` inside the app pod lies twice: it runs as root, and
  paperless bind-mounts the PVCs at `/data` and `/media`, not at the
  `/usr/src/paperless/*` paths.
- **Always post to the in-cluster Service `http://gotify.monitoring.svc.cluster.local/message`,
  never `https://gotify.<domain>`** — the public hostname needs DNS plus egress out
  to the Gateway and back, exactly what breaks in the commonest failure mode (a node
  reboot killing egress). Applies to every job-style Gotify caller: every app backup,
  `etcd-snapshot`, `kubent` and `security-report`. Legitimate public-hostname uses: the
  HTTPRoute, the Gatus check (deliberately probing the public path) and the homepage
  link.
- **Keep the log capture and the tail in the failure body** — scripts capture everything
  with `exec > >(tee "$LOG") 2>&1` and the handler awk-JSON-escapes `tail -10 "$LOG"`
  into the Gotify message, which is what makes a failure triageable without kubectl.
  `notify_gotify` ends in `>/dev/null || true`, so a failed notification leaves no trace
  in the job log and the backup fails silently.
- **Keep `gsub(/[[:cntrl:]]/, " ")` in that awk** — a raw control character is invalid
  JSON, so Gotify rejects the whole message and `|| true` hides it. `minecraft-backup`'s
  `du -sh` inventory puts tabs in the log tail, so every early failure there lost its ✗
  (observed 2026-11-04: the only trace was `KubeJobFailed`).
- **Only init a repo on `restic cat config` rc=10** — that is the "does not exist" code
  (restic 0.17+); 12 is a wrong password and 1 is anything else, including a Filen blip.
  The old `&>/dev/null` plus init on any failure hid the real error and reported
  `config file already exists` instead (obsidian 2026-09-27, minecraft 2026-11-04).
- **Leave `backoffLimit: 0` / `restartPolicy: Never` alone** — Job backoff is
  ~10s/20s/40s while the real-world failure (a node reboot) lasts minutes, so retries
  would not help and would only re-enter the scale-down/scale-up cycle. The daily cadence
  is the recovery mechanism.
- **Every CronJob carries `ttlSecondsAfterFinished: 86400`** — without it
  `failedJobsHistoryLimit: 3` retains a failed Job until three *more* failures evict it,
  so one bad night leaves the object there while `KubeJobFailed` re-fires roughly twice
  a day forever. Nothing is lost: each script posts its own Gotify ✗ with the log tail,
  and that message persists in Gotify's own DB (`/app/data/gotify.db`) independently of
  the Job object — so the *alert* stops being the record.
- **Pair that TTL with `ignore-check.kube-linter.io/job-ttl-seconds-after-finished` on
  top-level metadata** — kube-linter's `job-ttl-seconds-after-finished` check warns a
  jobTemplate-level TTL can conflict with the history limits. They are complementary
  here: whichever fires first removes the Job, and three runs of a daily job cannot
  accumulate inside 24h, so the TTL always wins and the limits stay a cap.
- **A jobTemplate change affects only *new* Jobs** — an existing lingering Job must be
  deleted by hand.
- **Prefer `backup-tools` plus a ConfigMap-mounted script over `apk add curl jq kubectl`
  at container start**, and move all consumers to a new image tag together — leaving some
  behind keeps two copies of a ~200MB layer on every node's `/var`, the partition that
  trips `NodeFilesystemAlmostFull`. Only `gitea-db-bootstrap` and `kavita-bootstrap`
  still do a start-time `apk add`.

## Verify

```bash
mise exec -- kubectl get cronjobs -A -o custom-columns=NAME:.metadata.name,LAST:.status.lastSuccessfulTime
mise exec -- kubectl get cronjob <name> -n <ns> -o jsonpath='{.spec.jobTemplate.spec.ttlSecondsAfterFinished}'
grep -rn "group-by" kubernetes/apps/*/backup/
```
