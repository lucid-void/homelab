# Gotify

**Read before editing:** `kubernetes/apps/monitoring/gotify/`, `kubernetes/apps/monitoring/gotify-bootstrap/`, `kubernetes/apps/monitoring/gotify-telegram/`, `kubernetes/apps/monitoring/telegram-bot/`

## Current state

Deployed in `monitoring` at `gotify.<domain>` (`gotify/server`, SQLite on an
nfs-client PVC, admin credentials in `gotify-admin-secret` SealedSecret).

**Token provisioning** is the `gotify-bootstrap` Job: creates app/client tokens through
the Gotify REST API and writes plain k8s Secrets into each namespace (`gotify-secret`
with key `GOTIFY_TOKEN`); the client token lands in `monitoring/gotify-client-secret`.
Gotify 3 discloses tokens only at creation/rotation — `GET /application` and
`GET /client` blank the `token` field — so the Job treats the destination **Secret as
the source of truth**: reuse the stored token when the app still exists, else
`POST /application` (missing app) or `PUT /application/{id}/security`
`{"regenerateToken":true}` (missing Secret). Rotation needs an elevated session, and
HTTP Basic auth satisfies elevation (`auth.RequireElevatedClient`), so no
`/client/{id}/elevate` step is needed. There is no client-token rotation endpoint
(`PUT /client/{id}` returns only the public prefix) — a lost client token means DELETE +
re-POST; created with `expiresAfterInactivitySeconds: 0` to opt out of v3's automatic
inactive-client cleanup. v2 env vars are unchanged
(`GOTIFY_SERVER_PORT`, `GOTIFY_DATABASE_*`, `GOTIFY_DEFAULTUSER_*`) — only list/map
values changed syntax in v3, and none are used here. Idempotent, so it can be re-run
after a DB reset to refresh all tokens.

It re-runs itself roughly hourly (`ttlSecondsAfterFinished: 3600` + 30m Kustomization
interval: the TTL deletes the finished Job, Flux recreates it), so a deleted Secret or a
wiped Gotify DB self-heals within the hour. The script lives in `app/bootstrap.sh`,
delivered by `configMapGenerator` (hash-suffixed name, deliberately **not**
`options.immutable` — the hash already prevents in-place revision edits, and the flag
would only block an emergency in-place patch), and runs on `backup-tools` (no
start-time `apk`), non-root with a read-only rootfs.

**Duplicate detection.** Two applications with one name means one of them is an orphan
holding a token nothing provisions or reads. The script cannot repair it — Gotify blanks
the token on GET, so nothing can tell which of the two the Secret belongs to — so it
counts the name matches, reports them as `DUPE:` and notifies at priority 8. Reported on
*every* run kind, unlike drift: adding an entry to the token list explains a created
app, never two apps with one name. The cause was `id=$(curl ... ) || true` around the
`GET /application`: a swallowed listing failure read as "app does not exist", so the run
POSTed a second application and overwrote the Secret with its token, orphaning the
first — and every later run then matched the orphan by name and "reused" the stored
token, so it stayed invisible. Both listings now fail the Job instead.

**Drift reporting.** The script hashes itself and stores that hash in the
`monitoring/gotify-bootstrap-state` ConfigMap: a `created`/`rotated` outcome on an
*unchanged* hash is real drift, logged as `DRIFT:` and pushed to Gotify at priority 8
via its own `gotify-bootstrap` app token in `monitoring/gotify-bootstrap-secret`; the
same outcome after the token list changed prints as expected. The Gotify message is the
durable record — the TTL deletes the pod's logs an hour later.
`activeDeadlineSeconds: 600` bounds the otherwise-unbounded `until curl .../health`
wait.

**Telegram alerts** are the `alerts` module of the bot in `monitoring/telegram-bot`: it
polls `GET /message?limit=100` every 10 s with the `gotify-client-secret` token, forwards
messages newer than a persisted `last_id`, and drops them while muted with `/alerts off`
(they stay in the Gotify UI). Polling replaced a WebSocket bridge to keep the bot stdlib-only,
with no `pip install` at boot. The `gotify-telegram` Kustomization survives only to own
`telegram-secret`, which the bot depends on.

**Second alert path (Gotify down).** The chain above is Alertmanager → `am-gotify-bridge`
→ Gotify → `telegram-bot`, and any one of them down used to mean silence. Two paths now
skip it, both in the `vm-stack` HelmRelease (`alertmanager.config`):

- **`telegram-direct`**: Alertmanager's own `telegram_configs`, reading the bot token and
  chat id from `telegram-secret` mounted at `/etc/am-extra/telegram` (`bot_token_file`,
  `chat_id_file`). It gets alerts labelled `route: direct` (only
  `AlertChainComponentDown`: `gotify`, `am-gotify-bridge` or `telegram-bot` with no
  available replica for 5m; Telegram only) and every `severity=critical` (Telegram *and*
  Gotify, so criticals arrive twice while Gotify is healthy). Messages start with
  `[direct]`. `vm-stack` `dependsOn: gotify-telegram`, which owns the Secret.
- **`deadman`**: the always-firing `Watchdog` goes to a webhook whose `url_file` holds a
  Healthchecks.io ping URL, from the owner-sealed `healthchecks-ping` Secret (key `url`)
  at `/etc/am-extra/deadman`. About one ping a minute; the check (Period 5 min, Grace
  10 min) notifies Telegram and email from outside when the pings stop, which covers
  Alertmanager, vmalert, the cluster, power and the WAN being down.

The bridge answers `502` when a Gotify POST fails, so Alertmanager retries (it retries
only 5xx) and counts the failure; it used to answer `200` and drop the alert.

## Rules

- **Both mounted Secrets are `optional: true`; keep them so.** Alertmanager reads the
  files only when it sends, so a missing Secret fails only that receiver: Telegram
  retries ("could not read …"), the dead-man webhook fails each attempt as unrecoverable
  ("read url_file"). Without `healthchecks-ping`, `AlertmanagerFailedToSendAlerts` and the
  critical `AlertmanagerClusterFailedToSendAlerts` fire for `integration="webhook"`,
  which the bridge shares, so that pair cannot tell a bridge failure from a failed ping.
- **`/alerts off` does not mute `[direct]` messages.** It mutes only what the bot
  forwards from Gotify; the direct path exists for when the bot is broken. Silence in
  Alertmanager instead.
- **The `Watchdog` route must stay above the `severity="none"` blackhole**, or the
  pings stop and Healthchecks.io pages.
- **Planned downtime trips the dead-man check.** Pause it on healthchecks.io first; the
  check is set to "Ignore the ping, stay in the paused state", so it stays paused until
  resumed by hand (`design/runbook/shutdown.md`). Without that setting the next ping
  would unpause it within a minute.
- **Every consumer but one reads its token from a Secret; Jellyfin cannot.** The
  `jellyfin` token is provisioned into `media/jellyfin-gotify-secret` like any other, but
  its consumer is a *plugin*, and the Webhook plugin has no Secret indirection — the
  token is pasted into its config on Jellyfin's config PVC. So a rotation never reaches
  it: Jellyfin keeps posting a dead token and Gotify answers `401`, silently. Rotation
  only fires when that Secret loses its key, which is exactly what the drift report
  names — so **a `DRIFT:` line mentioning `jellyfin` means "go re-paste the token into
  the plugin"**, not "already repaired" as it does for every other entry.
- **Never let a Gotify listing call fail soft** — `curl ... || true` around
  `GET /application` or `GET /client` turns a transient blip into a permanent duplicate
  application, because an empty id is indistinguishable from "does not exist" and the
  create branch runs.
- **Never re-add a "look up the token each run" path** — Gotify 3 blanks tokens on GET,
  so that pattern creates a duplicate application every run; the destination Secret must
  stay the source of truth.
- **A Gotify DB reset rewinds message ids.** The alerts module sees the newest id below its
  stored `last_id`, resets to 0 and forwards what the server now holds. That matters because
  the `DRIFT` message follows a reset; skipping ids would swallow it.
- **A rotated client token restarts the bot pod** (Reloader watches the Secret). The alerts
  module keeps `last_id` in `/data/alerts.json`, so a restart replays nothing.

## Verify

```bash
mise exec -- kubectl get job gotify-bootstrap -n monitoring
mise exec -- kubectl get configmap gotify-bootstrap-state -n monitoring -o yaml  # lastRunDupes should be 0
mise exec -- kubectl logs -n monitoring deploy/gotify-telegram
# second alert path: telegram and webhook sends, and failures (no "Notify failed" lines)
mise exec -- kubectl logs -n monitoring vmalertmanager-vm-stack-victoria-metrics-k8s-stack-0 -c alertmanager | grep -i "notify"
```

Drills (live): scale `gotify`, `am-gotify-bridge` or `telegram-bot` to 0 for 10 min and
expect a `[direct]` `AlertChainComponentDown` on Telegram after 5–6 min, and nothing
through the bot; warnings raised meanwhile reach Gotify after it is back. Silence
`alertname="Watchdog"` in Alertmanager for 20 min and expect Healthchecks.io to report
the check down on Telegram and email within about 15 min, and up after the silence ends.
Rerun the Watchdog drill after every `vm-stack` upgrade.
