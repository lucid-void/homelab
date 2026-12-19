# TODO

Open work only. A finished item is deleted, not struck through. Grep this file for your
topic rather than reading it whole; owner-only items are at the top.

**Contents:** Planned · Accepted gaps

## Planned

- **CRITICAL — needs the owner. Put the recovery keys somewhere that survives losing the rack.**
  The Sealed Secrets controller key backup and the SOPS age key copy both sit on the Synology
  (`/volume2/backups/keys/`); the only other copies are `recovery.key` on the workstation and a
  paper copy of the age key. The restic and rclone credentials for Filen exist in git only as
  SealedSecrets. Lose the Synology and the workstation together and the offsite backups cannot
  be decrypted. To do: store the Sealed Secrets key, the age key, and each restic password and
  rclone config in a password manager or a second offsite location; then record where in
  `design/docs/secrets.md`, including whether the age key has a passphrase and how
  `/mnt/backups` is mounted on the workstation (the runbook's restore commands depend on it).
- **CRITICAL — needs the owner. Restore-test one backup end to end.** No application snapshot
  and no etcd snapshot has ever been restored. Pick one app (Immich is the highest value),
  restore into a clean PVC and a fresh CNPG database, and write the procedure that worked into
  `design/runbook/recovery.md` — today it only restores to a scratch directory. The etcd path
  (`talosctl bootstrap --recover-from`) is equally unexercised.
  The weekly restore drill (`design/decisions/backups.md`) now covers restore-to-scratch
  and booting for Keycloak, Gitea and Immich's database; it never restores into
  production, so this item stays open for an in-place restore, a full Immich library
  restore and etcd.
- **CRITICAL — needs the owner. The gitignored `*-secret.yml` plaintext files are the only
  source for re-sealing, and they are on one workstation.** If the controller key is lost,
  every SealedSecret has to be re-sealed from plaintext; some sealed files have no plaintext
  beside them at all (`design/docs/secrets.md`). Decide where the plaintext lives (password
  manager, or SOPS-encrypted in git), then write the re-seal procedure in `design/runbook/recovery.md`.
- **Needs the owner. Back up the OpenTofu state or move it to a remote backend.** It is the
  local gitignored `infra/terraform/terraform.tfstate`; the `backend "pg"` block in
  `infra/terraform/provider.tf` is commented out. Losing it means importing the existing VMs
  and DNS records by hand.
- **Needs the owner. OpenBao pilot: pass the restore test before any other app moves.** Right
  after a successful `openbao-backup`: write a marker (`kv/homebox/restore-test`), then follow
  "Restore OpenBao from a snapshot" in `design/runbook/recovery.md` including the wipe. Pass:
  the marker is gone, `homebox/app` is back, the recovery keys and break-glass from before
  still work, `homebox-openbao` syncs. Homebox keeps running on its Secret throughout. Then
  write the date and any correction into the runbook, and add OpenBao to the restore drill.
- **Switch `openbao-backup` to `backup-tools` once that image is rebuilt without Critical
  CVEs.** It downloads restic at run time until then (`design/decisions/backups.md`).
- **Rotate the Sonarr Postgres password.** Sonarr prints it in its startup log, and it landed in an
  agent transcript on 2026-11-08.
- **ZeroTier VM (.23) stayed down after both 2026-11-08 restarts.** Find out why it doesn't start
  with the Proxmox host.
- **NUT Pi (`nut-server`, 172.16.20.7) integrations.** The grouped shutdown is configured
  end to end (`design/decisions/ups.md`). Still to do: a NUT exporter + VMRule alerts (on battery, FSD,
  a client missing from `ups-cluster`), Gatus/Homepage entries, a UniFi DHCP reservation and
  DNS name, and rotating the Pi's root password (it was shared in an agent session). The
  exporter + alerts are written but held back: `ghcr.io/druggeri/nut_exporter` (3.3.0) carries
  Critical OpenSSL CVEs, which fail the image-scan gate for a new image. Wait for an upstream
  image without Critical CVEs, then open the PR.
- **Needs the owner. Plug-pull test of the APC with the ping-wait fix.** The 2026-12-04 run found
  the step 4 bug; the ping-wait fix has only passed a dry run. Pull mains at real load, check the
  shutdown order, the 240 s killpower and unattended recovery, then update the Status line in
  `design/decisions/ups.md`.
- **From February 2027: re-check NUT's `apcmicrolink` driver for the APC.** The SMC1500I only
  reports battery, runtime and status over `usbhid-ups`; load, watts, voltage, current and
  temperature need the MicroLink protocol (no Modbus on this unit). A test run of `apcmicrolink`
  from NUT master read all of them over USB on 2026-12-06, but the driver had no killpower and its
  USB mode was experimental, so it can't replace `usbhid-ups` yet. Swap only once a NUT release has
  driver-assisted shutdown for it, then redo the plug-pull test. Details: `design/decisions/ups.md`.
- **`matcha` and `vanilla.<domain>` have no public record** despite the external-dns
  annotation on the Velocity Service. The LAN resolvers mask it; Netbird clients can't
  resolve them. The annotations in git look right, so start with the external-dns logs
  for the `service` source (`kubectl logs -n network deploy/external-dns`). (`pi` is
  fixed in `infra/terraform/external.tf`; the owner runs `tofu apply`.)
- **Find what makes Plex run out of memory overnight.** OOM-killed about every 28 minutes
  between 00:25 and 04:25 UTC at the old 4Gi limit; raised to 8Gi on 2026-11-09 without
  establishing the cause. If kills continue, find the job.
- **Ignore stale news articles.** Skip articles published more than 3 days ago (needs the
  `published` field from the FreshRSS API; old Steam patch notes still get through today).
- **Rotate the GitHub PAT in `~/.claude/settings.local.json`** (workstation, not the
  cluster). It was never committed — `git log -S` finds it in no commit and a global
  gitignore covers the file — but it was read aloud into an agent transcript on
  2026-09-20 and must be treated as disclosed. Regenerate at
  https://github.com/settings/tokens. Unrelated to Flux's `github-deploy-key`, which is
  a separate sealed credential and was not exposed.
- **Keycloak groups and the ten browser-flow gates exist only in the server.** No CRD
  expresses group membership, group→role mapping, or `authenticationFlowBindingOverrides`,
  so none of it is reproducible from git — a realm rebuild loses every entitlement and
  reopens all ten clients to any realm user. The layout is written down in
  `design/decisions/keycloak.md`, which is a record, not a restore path. Decide whether
  to accept that or drive it from OpenTofu's Keycloak provider.
- **Hermes has no Gatus check and no backup job** (coverage-audit, 3 gaps).
  `hermes.<domain>` (`hermes/hermes`) is missing from Gatus (`design/docs/gitops.md`
  step 9); its Homepage tile is in the collapsed `Admin` group. Neither `hermes/hermes-data` (`nfs-client`, at
  `/opt/data`: memories, `state.db`, skills, cron) nor `hermes/home-hermes-sandbox` (the
  sandbox's `/home/agent`) is mounted by a backup CronJob. For each gap, either wire it in
  or add an exemption with a reason to `coverage-audit`'s `exemptions.json`. The sandbox
  home holds only re-clonable repos and scratch files, so it is likely an exemption;
  `hermes-data` is not.
- **`pve` and `synology` are on neither Gatus nor Homepage.** The add-a-service path now
  covers both surfaces (`design/docs/gitops.md` steps 9 and 10, plus step 8 for gating a
  new OIDC client), and the seven services that had drifted onto the cluster
  unregistered — Jellyfin, Keycloak, Open WebUI, LiteLLM, RomM, Obsidian LiveSync,
  kromgo — are all wired in (2026-09-20). What is left is the decision: `llama-swap` and
  `minecraft-valkey` are deliberately absent (ClusterIP-only), but `pve` and `synology`
  are real hosts with no Gatus check at all.
- **Jellyfin's usable state lives outside git.** SSO is finished (2026-09-21): groups,
  the `jellyfin_roles` flat mapper, and the `browser-jellyfin` flow bound to the client,
  plus the UI plugins on the config PVC. None of it is expressible in a CRD or a
  manifest, so a realm rebuild or a lost cp-2 disk redoes all of it by hand —
  `design/decisions/jellyfin.md` and `jellyfin-ui.md` are the record. Still outstanding:
  - The **Webhook plugin → Gotify**, so Jellyfin joins the cluster's alerting path.
  - The **Abyss theme** — no Custom CSS is set, so the UI is stock.
  - The local Jellyfin admin is the break-glass path for a forked SSO plugin on the auth
    path. It must keep a real password.
- **Seerr is pointed at Plex and cannot serve both.** It talks to one media server at a
  time, so Jellyfin users cannot request through it and Jellyfin Enhanced's Seerr
  integration has no account to act as. Decide which server owns requests.
- **`client-admin-api:v2` is EXPERIMENTAL.** Keycloak types it below PREVIEW, so any
  `keycloak-k8s-resources` bump can remove it and break `KeycloakOIDCClient`
  reconciliation. Watch for it going PREVIEW/stable, or be ready to fall back to
  console-managed clients. Logins survive either way.
- **kube-proxy is an orphaned bootstrap DaemonSet.** `cluster.proxy.disabled: true` is
  set in `talconfig.yaml` so Talos won't recreate it, but the running DaemonSet predates
  that setting, isn't in git, and Talos won't garbage-collect a bootstrap manifest it no
  longer manages. Delete it (`kubectl delete daemonset kube-proxy -n kube-system`) and
  verify service connectivity from all three control planes — no Flux/git rollback path
  for this one, so it wants a maintenance window.
- **Control-plane leader-election flapping investigation was never closed.**
  kube-controller-manager/kube-scheduler intermittently lost their lease and restarted
  (~1 per 17–20 min at the worst). CPU contention and etcd disk I/O (the TSDB sharing
  etcd's disk on the leader node) were both tested and ruled out — stopping the TSDB
  write path entirely did not change the flap rate. Last finding: a crash log showed
  `etcdserver: request timed out` with etcd logs otherwise silent (no slow-apply/fsync
  warnings) and low disk/CPU/memory — the signature of raft not committing in time
  (quorum/peer/CPU-scheduling), not local disk. `listen-metrics-urls: http://0.0.0.0:2381`
  (etcd) and `bind-address: "0.0.0.0"` (controller-manager, scheduler) in
  `talconfig.yaml` were added specifically to expose the metrics needed to confirm
  this and are still live for that reason. Never checked:
  `etcd_server_proposals_pending`, `etcd_network_peer_round_trip_time_seconds`,
  `etcd_disk_backend_commit_duration_seconds`. **Unverified as of 2026-09-18:** current
  `kube-controller-manager`/`kube-scheduler` pod restart counts are low (2 per node
  over the last 20 days, vs. hundreds/week historically), which suggests the flap rate
  has dropped substantially — but this was not root-caused via the metrics above and
  must be re-checked against the live cluster before treating it as resolved.
  **Data point 2026-11-27:** `cilium-operator` on cp-1 lost its lease and restarted at
  02:14Z. Its lease GET to KubePrism (`localhost:7445`) timed out for 5 s, while etcd
  WAL fsync p99 stayed at about 15 ms, iowait was 0 and node CPU was about 25%. Two
  minutes earlier (02:02–02:11Z) the Telegram bot got `URLError` reaching Telegram, so
  check whether a LAN/WAN blip lines up before blaming etcd.
- **`drill-sso` has never passed** (`RestoreDrillNeverPassed` has fired since the drill
  was added). `drill-restore` and `drill-immich` both pass. Read the next run's Gotify
  report (Saturday 12:00) or its pod logs, and check the "stale — bump the image" case in
  `design/decisions/backups.md` first: production Gitea records no app version, so a
  mismatched image shows only as "Gitea did not come up".
- **Confirm the Trivy snakeoil false positive is gone, then delete this entry.**
  `drill-sso`'s old `postgres:17.x-bookworm` sidecar reported one High `private-key`
  finding, `/etc/ssl/private/ssl-cert-snakeoil.key` (Debian's `ssl-cert` package). Since
  `e43a208` (2026-12-03) the drill runs the production `postgres-cnpg-immich` image, which
  the `postgres` namespace already runs without that finding, so it has most likely
  closed itself. Check that the next Monday `security-report` lists no exposed-secret
  finding; do not add a Trivy exception, which would hide a real one. Also find out how
  the drill was scanned at all: `restore-drill` is not in trivy-operator's
  `targetNamespaces` (`kubernetes/apps/security/trivy-operator/app/helmrelease.yml`).
- Move Gitea's `valkey` cluster off NFS (`emptyDir` or `openebs-hostpath`) — the bundled
  chart persists AOF to `nfs-client` PVCs, the same fsync-locking trap RomM's embedded
  Valkey avoids by using `emptyDir`. Replica placement is also imperative runtime state
  (`CLUSTER REPLICATE` run by hand so no replica shares a node with its primary) that
  lives only in `nodes.conf` and won't survive a cluster rebuild.
- Replace the `filebrowser/filebrowser` Minecraft file-manager sidecar — upstream
  archived the project 2026-09-01 with 8+ open advisories (some high severity,
  including out-of-scope file deletion via symlink-following). Migrate to the
  maintained `gtsteffaniak/filebrowser` fork (different config schema — the
  `filebrowser-init` initContainer needs reworking), drop it in favor of `kubectl cp`,
  or explicitly accept the risk — currently undecided, and the deadline has passed.
- Migrate the per-app backup CronJobs to VolSync — seven imperative restic scripts
  wearing GitOps clothes; VolSync's `ReplicationSource`/`ReplicationDestination` makes
  restore declarative and rehearsable, which also closes the next item.
- **Needs the owner. Delete the unused `gitea-data` PVC, then the dead Helm value.** Gitea has
  always run on the chart's default claim `gitea-shared-storage`; `persistence.existingClaim:
  gitea-data` in the HelmRelease is a silent no-op and `gitea-data` (`gitea/app/pvc.yml`) is
  mounted by nothing. Until 2026-11-14 `gitea-backup` backed up that unused volume, so the
  Gitea restic repo held no repositories before then. To do: look inside `gitea-data` once
  to confirm it holds nothing worth keeping, remove `pvc.yml`, the `existingClaim` line and
  the `gitea/gitea-data` entry in `coverage-audit`'s `exemptions.json`. Do not repoint the
  chart at `gitea-data`.
- **Needs the owner. Give homelab-ops (the Orca bot) its own Gitea user.** Today the gitea
  MCP token (`~/.config/gitea-mcp/token` on the workstation) belongs to the `renovate`
  user, so agent PRs show as authored by `renovate`, and the token lacks `write:issue`, so
  PR comments fail. To do: create a dedicated bot user with `write:repository`,
  `write:issue` and `read:*` scopes and no merge rights on `main`, issue its token, swap it
  into the MCP config, and record the account in `design/decisions/gitea.md`.
- **Make the pull request review bot review Renovate PRs only** — PRs authored by
  `renovate` on `renovate/*` branches, not worker or owner PRs. Depends on the item above:
  until agent PRs have their own author, "authored by `renovate`" cannot tell them apart,
  so filter on the `renovate/` branch prefix meanwhile, and add the author check once
  homelab-ops has its own user.
- **Run each new backup job once and read its log.** `media-config-backup`,
  `open-webui-backup`, `freshrss-backup` and `telegram-bot-backup` (added 2026-11-14 as `flight-tracker-backup`) have
  not completed a run yet. Watch for restic exit 3 (a file the job's uid cannot read) and
  for the shared-secret mirror in `ai`, `freshrss` and `monitoring`
  (`design/decisions/backups.md`).
- **Back up Reactive Resume's uploads, once `backup-tools` is rebuilt.** The app shipped
  without an uploads backup (owner decision 2026-12-15), because a new CronJob on the current
  `backup-tools` image fails the image scan on Criticals. The CVs are in the nightly
  `postgres-backup` dump; only the files on `reactive-resume-data` are uncovered. To do:
  1. Rebuild `backup-tools` with a new tag, and fix `ALPINE_VERSION` in
     `.github/workflows/backup-tools.yml`: it overrides the Dockerfile's newer Alpine.
  2. Add the job, modelled on `freshrss-backup`, with its Reflector namespaces and Gotify
     token. Run it as `1000:1000`: the app writes private uploads with mode `0600`.
  3. Remove the `reactive-resume/reactive-resume-data` entry from `coverage-audit`'s
     `exemptions.json`.
- **Needs the owner. No alert path survives Gotify being down.** Confirmed: every alert
  goes Alertmanager → `am-gotify-bridge` → Gotify, and the Telegram bot reads from
  Gotify (`design/decisions/gotify.md`), so with Gotify down a failing backup (its
  `gotify-secret` is `optional: true` so jobs run before bootstrap) or any other alert
  reaches no one. Pick a secondary channel (SMTP sidecar, a separate webhook, an
  Alertmanager receiver that bypasses Gotify). The stuck-`Certificate` half is done:
  `cert-manager-monitoring` (`design/decisions/monitoring.md`).
- Per-namespace NetworkPolicies — only `restore-drill`, `gitea-runner`, `hermes` and
  `openbao` have a `CiliumNetworkPolicy`, so most pods can reach each other. Hubble UI is now deployed
  (`hubble-relay`, `hubble-ui` in `kube-system`), which was the prerequisite for
  deriving default-deny rules from observed traffic rather than guesswork — start with
  `postgres` (cleartext intra-cluster Postgres + any pod RCE = full DB access).
- Cilium runs VXLAN tunnel + legacy (iptables) host routing on a single flat L2 segment
  — `routingMode: native` + `autoDirectNodeRoutes: true` + BPF masquerade/host-routing
  fit a flat single-subnet topology better and `kubeProxyReplacement` is already on. Do
  it deliberately (the cluster's only network) and re-verify the pool-b LoadBalancer
  paths (Plex `172.16.20.51`, Velocity `172.16.20.52`) after each step.
- CNPG has no WAL archiving or PITR — only the nightly `pg_dump` via `postgres-backup`,
  so up to 24 h of writes are lost on a restore. Add it with the Barman Cloud **plugin**
  (in-tree `barmanObjectStore` is removed in CNPG 1.31). Needs the owner first: pick an
  S3-compatible target that is not the Synology the data already lives on (Cloudflare R2's
  free tier is 10 GB; check the cluster's size against it). Then: the `plugin-barman-cloud`
  chart beside the operator, a sealed credentials Secret, an `ObjectStore` with a
  `retentionPolicy`, a `plugins` entry on the `Cluster` (`isWALArchiver: true`), and a
  `ScheduledBackup` (`method: plugin`; its cron has a leading seconds field). Worked
  reference: `apps/infisical/` in github.com/jakehulberg/homelab. Enabling archiving rolls
  the pods; if the old primary hangs in Terminating on `wal archive plugin is not
  available`, force-deleting that pod is safe. Finish with a restore into a new `Cluster`
  — an untested PITR is not a backup.
- **Rehearse the Postgres major-version upgrade before the first real one.** The
  procedure is written (`design/runbook/operations.md`, "Upgrade Postgres to a new major
version")
  but has never been run. It needs a scratch copy of the shared cluster, so it can be tried
  without taking down every app database at once. Include a check that the new major's
`initdb` defaults (PostgreSQL 18 turns on data checksums) match what `pg_upgrade` needs.
- **Try the Immich upgrade checklist on the next minor or major bump**
  (`design/decisions/immich.md`, "Upgrading Immich", written 2026-12-10, untested). The
  rollback
  (restore the pre-upgrade `pg_dump`, previous tag) has never been run.
- **Immich v4 follow-ups** (`kubernetes/apps/immich/immich/app/helmrelease.yml`; found
  after the 2026-12-19 upgrade to v4.0.0):
  - Mount `/cache` on `immich-server`. v4 recommends it, and it will soon hold
    reverse-geocoding data. Ephemeral and on fast storage (`emptyDir` or
    `openebs-hostpath`), not NFS. Today only the ML container mounts `/cache`.
  - Replace the deprecated `IMMICH_LOG_LEVEL` with `IMMICH_CONFIG_LOGGING_LEVEL`.
  - Schema drift: primary key `geodata_places_pkey` is missing. Run
    `immich-admin schema-check` in the server pod and fix what it reports.
  - The v4 core plugin import fails with a duplicate key on `plugin_name_uq`. It is
    non-fatal; check whether it recurs after the next restart.
  - v4 makes the v2 ML models the default, which re-indexes smart search. Either pin
    `MACHINE_LEARNING_MODEL_REVISION` or accept the re-index.
- **Decide whether to upgrade `blocky-logs` (`network`) to PostgreSQL 19.** It stays on
  `major: 17` (`postgres-cnpg-immich:v1.1.0`) after the shared cluster's 17 → 19
  upgrade, so the catalog keeps a 17 entry for it. Same procedure, single instance, no
  backups to take (`design/decisions/dns.md`).
- **Fix the stale `OPTFLAGS=""` comment in `kubernetes/apps/postgres/cluster/app/imagecatalog.yml`.**
  `main` builds pgvector with `OPTFLAGS="-march=x86-64-v3"` (`design/decisions/immich.md`).
  The PostgreSQL 19 PR (#180) fixes it; delete this entry once that merges.
- Obsidian LiveSync shares one CouchDB **admin** credential across every device — not
  revocable per-device, far more powerful than the vault it protects. Enable LiveSync's
  client-side E2EE passphrase (stops the server reading the vault at all — highest
  value, not captured in this repo) and/or add per-device non-admin CouchDB users
  scoped to the vault DB via `_security`. Neither is built, and there is currently no
  plain-text copy of the vault anywhere in the backup chain.
- Storage capacity has no quota or real telemetry — Immich library and
  `/volume2/Media` grow uncapped; the only coverage is one 85% threshold
  (`SynologyShareAlmostFull`) off a single pinned `nfs-client` PVC's
  `kubelet_volume_stats`, not real Synology SNMP/node-exporter telemetry.
- Single offsite backup target (Filen), not immutable — a cluster compromise or a
  runaway delete script can wipe recent snapshots before 30-day retention ages them
  out. Enable restic append-only mode on a separate account, or add a second offsite
  target for the highest-value snapshots (Keycloak, SOPS age key, Sealed Secrets key,
  Immich/Paperless).
- VictoriaLogs (`vlogs`) is disabled in the vm-stack HelmRelease — container logs are
  ephemeral on each node (`/var/log/pods/`) with no forensic trail beyond the real-time
  Gotify push for Falco events.
- Image policy is minor-semver tags only — no digest pinning, no signature
  verification. Decide explicitly: accept the risk, or move to digest pinning plus
  Kyverno/cosign `verifyImages` for the custom `ghcr.io/lucid-void/*` images at
  minimum.
- UDM SE is still a single point of failure for the gateway and DHCP. DNS no longer depends
  on it (`design/decisions/dns.md`).
- **Rehearse the Keycloak break-glass procedure once** (`design/runbook/recovery.md`,
  written 2026-12-10, never run). The restore drill boots Keycloak on a restored copy, which
  is a safe place to try `kc.sh bootstrap-admin` without touching production.
- Matrix (Dendrite) deployment — homeserver on an `nfs-client` PVC, Keycloak OIDC/SSO
  wiring (client plus its own `browser-matrix` flow gate). Not yet built.
- Karakeep deployment — bookmark/read-later archive: stores a full snapshot of each saved
  page and full-text searches it, closing the gap FreshRSS leaves (it delivers articles
  but keeps nothing). Not yet built. Needs a CNPG database, a Meilisearch sidecar for the
  search index, an `nfs-client` PVC for page snapshots and assets, a Keycloak OIDC client
  plus its `browser-karakeep` flow gate, and a restic backup CronJob. Auto-tagging runs
  against the existing LiteLLM endpoint (`llm.<domain>`) over its OpenAI-compatible
  API rather than a hosted provider.
- Soulbeet deployment — music downloader and library organizer (upstream `terry90/soulbeet`):
  searches Soulseek through slskd, tags with bundled beets, plays through Navidrome, so it
  needs slskd and Navidrome alongside it. Not yet built. Upstream wants its SQLite `/data` on
  local disk, not NFS; its README says OIDC login is supported (details in its `docs/sso.md`, not yet read).
- Tdarr: manifests built, see `design/decisions/tdarr.md`. Still to do after deploy: the test-encode
  phase, creating the libraries and flow in the UI, the pilot and the full run. Open: the 3–6 Mbps
  H.264 band (about 714 GB) is outside the v1 filter. A v2 design review drafted overnight on
  2026-12-10 was dropped unmerged, so this question is still open.
- Host firewall on the Talos nodes (default-deny inbound with an allowlist) — not yet
  implemented. Talos has no SSH and no nftables config of its own to edit, so this means
  `NetworkRuleConfig` documents in `talconfig.yaml`.

## Accepted gaps

- NFS and intra-cluster Postgres traffic run cleartext on the internal VLAN — accepted
  risk; private network, VPN-gated (see `design/architecture.md` → Key decisions).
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
