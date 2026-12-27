# Telegram bot

**Read before editing:** `kubernetes/apps/monitoring/telegram-bot/`

**Contents** — read this list, then only the section you need:

- Current state
- Layout and modules
- Rules
- Verify

## Current state

Single-user Telegram bot `telegram-bot` in `monitoring`. Its PVC still carries a
`state.json` from the app's earlier life as a flight tracker, kept as the offset seed
(below). `/alerts` mutes Gotify forwarding, `/status` summarises cluster health. `alerts.py` runs Clef triage on Gotify messages below priority 8, and `news.py` sends a twice-daily FreshRSS digest of articles scored against `news-profile.json`. Nine
stdlib-only Python files (`core.py`, `alerts.py`, `status.py`, `clef.py`, `triage.py`, `freshrss.py`, `interests.py`, `news.py`, `main.py`) plus the data file `news-profile.json` (10 entries in total) are delivered by one `configMapGenerator` `files:`; state is
JSON on an `nfs-client` PVC.

It reuses the existing bot (`telegram-secret`, owned by the `gotify-telegram` Kustomization),
also loads `gotify-client-secret` (provisioned by `gotify-bootstrap`) for the alerts module,
and answers only `TELEGRAM_CHAT_ID`.

## Layout and modules

`core.py` owns the Telegram client, the owner-only check, the update offset (`/data/core.json`),
and a registry of commands and inline-button prefixes. `alerts.py` forwards Gotify messages to Telegram and owns `/alerts`. `status.py` answers `/status` from VictoriaMetrics. `main.py` builds the bot and registers modules. A module is any object with `name`,
`help` (lines), `commands` (`name -> fn(args)`), `callbacks` (`prefix -> fn(parts)`) and an
optional `start()`; the core hands it a `Ctx` with `send`, `log` and its own state path
`/data/<name>.json`.

To add a feature: write `<feature>.py` with a module class, add it to `files:` in
`app/kustomization.yml`, add one `bot.register(...)` line in `main.py`, and put its help lines
on the class. The core needs no change.

## Rules

- **Never name a module in `app/` `profile.py`** — it shadows Python's own `profile`
  module. The news scoring module is `interests.py`.
- **It is the only `getUpdates` consumer of the shared bot token.** `gotify-telegram` only
  sends. A second poller, or a webhook, on the same token makes Telegram answer `409` and
  the receiver loop will back off and log `getUpdates failed`.
- **Do not rename the app, Kustomization, Deployment or `telegram-bot-data` PVC without
  copying the state first.** A rename changes the Flux Kustomization name and `prune: true`
  deletes the PVC holding the alerts, news and offset state. When a rename is needed, keep
  a stub of the old Kustomization so the old PVC survives while a `migrate-state`
  initContainer copies it (skipped once `core.json` exists), then delete the stub and the
  initContainer in a later PR. The restic repo is `backups/restic/telegram-bot-backup`;
  snapshots taken under the old name live at `backups/restic/flight-tracker-backup` on
  Filen, so a restore of old state needs that path.
- **`core.json` is authoritative for the update offset; `state.json["offset"]` is only the
  first-start seed.** On the first start after the split the core reads the old offset from
  `state.json`, so Telegram does not replay old commands.
- **Duplicate command names or callback prefixes across modules fail at startup.** That is
  intentional.
- **`/alerts off` drops Gotify messages from Telegram** (they stay in the Gotify UI). `/alerts off 4h` expires by itself; no duration lasts until `/alerts on`.
- **Missing or corrupt `alerts.json` means alerts ON**, never muted.
- **First start with no `alerts.json` forwards nothing** and records the newest Gotify id, so
  old history is not replayed into Telegram.
- **`/status` relies on `ALERTS`, `kube_pod_status_phase`, `kube_deployment_status_replicas_unavailable`
  and `kube_cronjob_*` from vmsingle (env `VM_URL`).** A check whose data is missing is red
  `unavailable`, never green: with kube-state-metrics down the pod and backup series vanish,
  and reading that as zero would report a healthy cluster.
- **The `/status` backup line matches CronJobs by name (`*-backup`, `etcd-snapshot`)**, so a new
  backup job with another name is not covered until the pattern in `status.py` changes. A
  matching CronJob that never succeeded shows as `never`; it has no `last_successful_time`.
- **`/status` has no Flux line.** The Flux controllers emit no per-object Ready metric
  (`gotk_resource_info` is absent); it needs kube-state-metrics custom resource state in the
  `vm-stack` HelmRelease first. Flux events still reach Telegram through the alerts module.
- **Do not prune `gotify-telegram`** without sealing a separate `telegram-secret` for this
  app: `telegram-bot` `dependsOn` it for that Secret.
- **The `configMapGenerator` must set `namespace: monitoring`**, as `gotify-bootstrap`
  does. Without it kustomize leaves the Deployment's volume pointing at the un-hashed
  ConfigMap name and the pod sticks in `ContainerCreating`.
- **Never log request headers or Telegram exception text** — it embeds the
  credential. Log the exception type only.
- **Triage never drops priority >= 8, a message with no usable priority, or anything when Clef
  fails** (timeout 15 s, bad answer, service down; `clef.py` turns every transport error into
  `ClefError`, so `judge` never raises). Dropped messages stay in the Gotify UI; the last 20 are
  kept in `alerts.json` and listed by `/alerts dropped`, and corrupt entries are filtered on
  load. Triage runs outside the alerts lock; do not move it inside, it would freeze `/alerts`
  for the length of a burst. `/alerts dropped` times are UTC.
- **Triage cannot stall critical alerts.** Critical messages are sent first. After a Clef error
  triage skips Clef for 5 minutes (everything is forwarded unjudged), and each poll judges for at
  most 20 s: once that budget is spent the remaining low-priority messages are forwarded
  unjudged and no drops are recorded. Mute is checked before each message, so muting mid-batch
  stops judging.
- **The news module needs `FRESHRSS_USER` and `FRESHRSS_API_PASSWORD`** (FreshRSS's API password,
  which bypasses OIDC/2FA). They come from OpenBao (`openbao.md`, "Service tokens"), and from the
  sealed `freshrss-api-secret` while `freshrss-api-openbao` does not exist. **Keep both optional
  and never let this app depend on `telegram-bot-secrets`**, or alerts wait for OpenBao. Reloader
  does not react to a Secret that first appears; it does to every later change. Without them the
  module is simply not registered and the log says so; it needs BOTH keys non-empty.
  `DIGEST_HOURS` is validated (a comma list of hours 0-23; any bad value logs and falls back
  to 8,18).
- **The first news poll never scores the backlog, and neither does a changed profile `version`**
  (see the re-seed rule below). The poll stores its start time as `since` and
  every FreshRSS fetch passes it as `ot`, so articles older than the install are excluded (a
  poll fetches at most 250 unread articles, a bigger backlog would otherwise leak through); the first poll
  also seeds anything newer as seen without scoring it. A poll with neither a profile nor topics marks articles seen too; only articles that arrive while something exists to match can match.
  The FreshRSS client raises on a response whose `items` is not a list, so a malformed first
  response cannot seed an empty seen-list.
- **Articles published more than `NEWS_MAX_AGE_DAYS` ago (default 3) are never scored.** `ot` only
  filters on when FreshRSS stored an article, so a feed that serves old entries (Steam patch
  notes) got them into the digest. The check uses the feed's own `published` date, marks stale
  articles seen without a Clef call, and applies to ⏰ alerts too. An article with a missing or
  invalid `published` is kept: crawl time is no help, since it is recent for every new article,
  and losing real news silently is worse than one old item. The value is a whole number 1-365;
  any other value logs and falls back to 3.
- **A poll scores at most 40 articles, and every one of them costs a Clef call.** The headline
  scan (below) asks 3 questions on the title of every article, matched or not: about 8 s. A
  full poll is therefore about 6 minutes of Clef before any tier scoring, and up to 9 when most
  articles match (measured: 32 articles, 22 delivered, 61 calls, 7 minutes); the rest wait for
  the next poll. Extra `/topics` are scored at most 3 per Clef call, so an article with 10 extra
  topics is 4 calls; profile scoring asks at most 3 questions per call (the spoiler check is a
  separate one-question call). News uses its own 60 s Clef client; triage uses a 15 s one. A
  Clef failure on any call leaves that article unseen so nothing is lost. Pending matches for
  topics unfollowed since are dropped at digest time.
- **Clef time is questions x text length.** Measured: 3 questions on a title about 8 s, 2 about
  6 s, 3 questions with a 600-character summary 20 to 25 s. That is why the headline scan and
  the same-story check send the title only (`summary: ""`); adding the summary to either would
  push a full poll past 15 minutes.
- **News is scored from `news-profile.json`**, not from `/topics`. The file holds the 14 groups in 3
  tiers, keywords, ruled-out products, spoiler topics, paywalled domains, the `0.7` delivery
  threshold and the exact Clef question wording, so tuning is a JSON edit (Reloader restarts the
  bot). Matching and scoring are pure functions in `interests.py`.
- **Release feeds are skipped** (`skip_release_feeds: true`): tags are not news and filled every
  Tier 1 slot; items queued earlier are dropped at the next digest. With the flag off, a GitHub
  `releases` or `tags` feed (by the feed's site URL)
  whose FreshRSS category is a group's category matches that group with no keywords and no Clef
  call. Elsewhere whole-word keywords decide; `scoped_keywords` (Signal, Matrix, Pixel, Thread,
  Matter, Renovate, Atmosphere and similar) only count inside the group's categories.
  "Zephyr" is deliberately not a keyword: it matches the whole Zephyr RTOS project, not just ZMK,
  and ZMK posts name "ZMK".
- **FreshRSS category names are part of the config.** `categories` in the profile must equal the
  OPML category names; a renamed category silently stops matching. At startup the bot logs profile
  categories with no subscribed feed (`warn_unused_categories`, from `FreshRSS.labels()`).
- **Score = tier weight (1.0 / 0.6 / 0.3), adjusted by at most 3 Clef answers:** marketing without
  numbers x0.6, Tier 2 substantive +0.2 (release feeds count as substantive), Tier 3 major +0.5;
  paywalled domains x0.5 (an unparseable article URL counts as not paywalled); llama.cpp `bNNNN`
  builds x0.5 unless the text mentions Vulkan, Intel Arc or SYCL. A spoiler topic (Expedition 33,
  Steel Ball Run) gets one extra one-question Clef call first, unless the text has an allow term
  such as "patch notes". Ruled-out products are dropped without any call.
- **Headlines are scored for every feed, not only for profile matches** (`headlines` in the
  profile). Three questions (`tech`, `world`, `stir`) are asked on the title; importance is the
  highest answer. At `at` (0.6) or more the article is a headline: it is delivered even when it
  matches no group (stored with tier 0 and no group) or scores under 0.7 in its tier. Ruled-out
  products and spoilers still drop it, and immediate alerts still need the tier rule. Release
  feeds and `skip_categories` are not scanned; `T2 Investing/career` is skipped because one
  forum there posts about 170 items a day. Without the section nothing changes.
- **The headline wording is calibrated, change it with a test run.** On real titles: a CEO
  resigning 0.91 to 0.95, a head of state impeached 0.82 to 0.91, a ceasefire 0.88, a big-name
  statement 0.71 to 0.83; a driver update 0.02, a deadly building collapse 0.39 (the `world`
  question says "rather than a local accident" for this; without it that scored 0.81). Of 54
  ordinary articles 5 passed, 4 of them real outages. Known misses: a terse title ("Elevated
  errors on claude.ai" 0.40, the Dutch "Claude heeft storing" 0.75) and a milestone release
  ("llama.cpp v1.0" 0.21), which still reach the digest through their tier.
- **Driver download posts need a "serious" yes** (`routine_updates` in the profile). Tweakers
  titles starting `Driver-update - ` match Investing through "AMD" or "Nvidia", and Clef calls
  any changelog substantive, so every driver release was delivered. A title matching
  `title_regex` that also matched a group now gets one one-question call on title and summary
  first (about 6.5 s). Under `at` (0.5) it is dropped as `routine update` with no further
  calls, whatever its headline score would be; at or above, normal scoring follows. Posts that
  match no group and release feeds are not asked. Measured on the two real posts: the Adrenalin
  release that stopped constant SSD writes 0.88 to 0.91, a game-support GeForce release 0.02.
  On made-up summaries: security fixes 0.96, a hotfix for overheating cards 0.91, game support
  or small fixes 0.02. Tweakers' separate news article on a driver bug has an ordinary title
  and is not gated. `Software-update - ` posts are not covered. Without the section nothing
  changes.
- **One line per story** (`same_story` in the profile). When an article is delivered, one Clef
  call compares its title with at most 3 queued titles (one per story, those sharing the most
  significant words; no shared word, no call) and it joins the best story at 0.5 or more. The
  digest prints the most important article of a story and `(+N)` for the rest. A story takes
  the best tier of its members. Follow-ups of a long saga partly join the first article; that
  is accepted. A story is only compared with what is queued, so it can lead two digests in a
  row with new articles.
- **Delivery.** 0.7 or more, or a headline, goes to the 08:00/18:00 digest. `🚨 Headlines` comes
  first: the 5 most important stories. Then the tiers with a quota each (10 / 8 / 4), each tier
  cycling through its groups to pick and printing the pick most important first. A headline
  that does not fit the top section falls back to its tier; one that matched no group is
  skipped. What does not fit is dropped (footer "N more skipped"), not carried, so a digest is
  the news since the last one. Sent as HTML: one `• linked title` line per story under a
  section header, no group tag, no link previews. Alerts use the same format (`⏰ linked title`). Tier 3 items that are delivered (Clef must also say "major") and that Clef judges time-sensitive are sent at once: they are queued
  in `news.json` (`alerts`, at most 50) and retried every 30 s until Telegram accepts them; a
  failed send keeps them queued.
- **A new profile `version` re-seeds the module** like a first run (new `since`; `ot=now` keeps the backlog
  out, nothing is scored), so an OPML import or a big profile change never replays the
  backlog. Pure tuning (thresholds, wording, keywords) should not bump `version`.
- **A missing or broken profile turns news off** with one log line; the rest of the bot runs.
  Every malformed case (huge numbers, NaN, a bad or over-nested regex, over-nested JSON) is
  reported as `ProfileError`, never a crash.
- **`/topics` lists the profile groups read-only;** extra free-text topics (max 10) still work and
  count as Tier 2 with score 0.8.
- **Digest times are 08:00 and 18:00 in `DIGEST_TZ`**; if the zone database is missing the bot
  logs it and uses UTC. The first digest check only starts the schedule.
- **A failed digest send is retried, not lost.** `Telegram.send` returns True/False;
  `maybe_digest` puts the pending matches and the previous slot back when it returns False, so
  the next loop pass (about 30 s) tries again.
- **Article text is untrusted.** A crafted article can fool the classifier into a false match or
  a false headline, and a queued title is pasted into the same-story question of a later
  article; the result is a wrong or merged line in a digest, nothing more.
- **Topics are stored per chat id** in `/data/news.json`, but the core still answers only
  `TELEGRAM_CHAT_ID`, so there is one list today. Multi-user needs the core to pass the chat id to
  commands.

## Verify

```bash
kubectl get deploy,pvc -n monitoring | grep telegram-bot
kubectl logs -n monitoring deploy/telegram-bot
python3 -m unittest discover -s kubernetes/apps/monitoring/telegram-bot/tests
```

Then send `/status` to the bot.
