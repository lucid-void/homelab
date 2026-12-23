# Jellyfin — plugins and theme

**Read before editing:** nothing in git. Everything here is applied through the Jellyfin
web UI and lives only on the config PVC, so this file is the rebuild script. It was first
run on 2026-09-21. The server deployment is `design/decisions/jellyfin.md`.

**Installed:** SSO Authentication, File Transformation, Plugin Pages, Home Screen
Sections, Media Bar, Jellyfin Enhanced, Intro Skipper, Trakt, Webhook. **Theme:**
Abyss, through Custom CSS.

**Contents** — read this list, then only the section you need:

- Plugins
  - Repositories to add
  - Install order matters
  - The plugins
  - KefinTweaks — considered and rejected
  - Version coupling is the standing hazard
  - The SSO plugin is a fork, and it is on the auth path
- Settings
  - Configure them over the API, not by clicking
  - Enabling Home Screen Sections requires a restart
  - What is set
  - Media Bar's `-1` means "use the built-in default"
  - Wiring Sonarr and Radarr without leaking cluster-internal URLs
  - Plugins auto-update, deliberately
  - Webhook → Gotify
- Theme
  - Import it pinned to a commit
  - Gotchas

## Plugins

Almost nothing here is from the official catalogue — the same class of unowned state as
Suwayomi's extension repos or Kavita's library settings.

### Repositories to add

Four URLs under *Dashboard → Plugins → Repositories* cover every plugin below:

| Repository | Serves |
|---|---|
| `https://www.iamparadox.dev/jellyfin/plugins/manifest.json` | File Transformation, Plugin Pages, Home Screen Sections, Media Bar |
| `https://raw.githubusercontent.com/n00bcodr/jellyfin-plugins/main/manifest.json` | Jellyfin Enhanced |
| `https://raw.githubusercontent.com/K0lin/jellyfin-plugin-sso/manifest-release/manifest.json` | SSO Authentication |
| `https://manifest.intro-skipper.org/manifest.json` | Intro Skipper |

The intro-skipper URL serves the manifest **only** to a caller sending a
`User-Agent: Jellyfin-Server/<version>` header, redirecting everything else to the org's
GitHub page — opening it in a browser looks like a dead link, and is not. It serves a
different manifest per server line (10.x vs 12.x), so there is no URL to pin.

### Install order matters

Most of these rewrite `jellyfin-web` at serve time, routed through one plugin.
**Install File Transformation first.** Home Screen Sections and Media Bar installed
ahead of their dependencies do not error — they install, report healthy and render
nothing, which reads as "the plugin is broken" rather than "a dependency is missing".

1. **File Transformation** — rewrites served web content without touching files on disk.
   Media Bar 3.x requires **File Transformation 3.x specifically**.
2. **Plugin Pages** — required by Home Screen Sections.

That is the whole dependency set. **JavaScript Injector** and **Custom Tabs** appear in
most guides for this stack, but were only ever needed by KefinTweaks and are not installed
— see the rejection note below.

### The plugins

| Plugin | Why | Notes |
|---|---|---|
| **SSO Authentication** | Keycloak OIDC | Required. A fork — see below. |
| **Jellyfin Enhanced** | Keyboard shortcuts, subtitle styling, TMDB/user reviews, Seerr integration, media calendar, Sonarr/Radarr download monitoring | From v11 it supports **10.11+ and 12.x only**. File Transformation is "highly recommended" and avoids injection permission problems. |
| **Home Screen Sections** | Server-provided custom rows on the home screen | Needs **3.0.2.0** on 12.x. Requires File Transformation *and* Plugin Pages. |
| **Media Bar** | Featured-content hero carousel on the home screen | Needs **3.0.0.0**, which covers both the classic Desktop layout and the new React/MUI one. |
| **Intro Skipper** | Skip intros/credits | Requires server 12.0+; build must match the exact server release. |
| **Webhook** | → Gotify, matching the cluster's alerting path | Official catalogue. |

Optional, from the official catalogue: **Playback Reporting** (watch statistics), **Trakt**
(scrobbling — installed, deliberately unauthorized, see below), **Open Subtitles** if
subtitle fetching is wanted. TMDb and TheTVDB providers ship built in — do not install
them.

**Never authorize the Trakt plugin.** There is no Trakt integration anywhere in this
design — watch history sync is Plex ↔ Jellyfin only, via CrossWatch
(`design/decisions/watch-sync.md`). Authorizing it opens a direct Jellyfin→Trakt scrobble
path that nothing in this repo manages or accounts for. Left installed because removing it
would only invite reinstalling it later; left unauthorized because "installed but not
configured" reads identically to an oversight six months from now, and this one is
deliberate.

### KefinTweaks — considered and rejected

Evaluated and **not installed**, on two independent grounds.

**Its v12 support is incomplete by its own account.** The v0.4.10 notes (2026-09-09) put
v12 support behind the older **'Desktop (legacy)' UI**; its README is staler still. Taking
it means putting every user on the legacy UI to suit one plugin — while Media Bar handles
the modern layout natively. The cost lands on the whole install.

**It is not a plugin and has no manifest** — a JavaScript bundle pulled from jsDelivr at
`@latest` through the JavaScript Injector plugin, running in every browser that loads the
UI, unpinned and invisible to Renovate. A sharper supply-chain edge than anything else
here, next to an auth path already leaning on a forked SSO plugin.

Revisit when the legacy-UI caveat is gone. Dropping it also drops **JavaScript Injector**
and **Custom Tabs**, which existed only to serve it; its features overlap Jellyfin
Enhanced, which is installed and supports 12.x.

### Version coupling is the standing hazard

Every plugin above is compiled against, or patches, a specific server version, and fails
silently rather than erroring. Home Screen Sections **3.0.1.0 was pulled** for breaking on
**12.1** — precisely the line pinned here. Hence the `major-update` Renovate label: before
merging a jellyfin bump, check SSO Authentication, File Transformation, Home Screen
Sections, Media Bar and Intro Skipper all ship a build for the target version. SSO first —
it turns cosmetic breakage into a lockout.

### The SSO plugin is a fork, and it is on the auth path

`9p4/jellyfin-plugin-sso`, which every guide still points at, **was archived 2026-05-12
and does not load on 10.11 or newer**. The `Flowfin` revival used here first is gone too:
its repo and manifest both return 404 (checked 2026-12-23). The source is now
`K0lin/jellyfin-plugin-sso`.

**Coming from the Flowfin build, uninstall "Community SSO for Jellyfin" first.** Both share
a plugin GUID but not a name, so Jellyfin does not clean up the old folder. It never
switches by itself either: K0lin's version number is the lower one. Then re-enter the
client secret, because the old plugin stored it encrypted and this one cannot decrypt it.
Settings and known limits are in `jellyfin.md`.

A third-party fork therefore mediates every login. The local Jellyfin admin is the
break-glass path and must keep a real password — do not delete it after SSO works.


## Settings

Applied 2026-09-21. Every value below lives in the plugin's XML on the config PVC and in
nothing else, so this section is the half of the rebuild script that the install list
above does not cover.

### Configure them over the API, not by clicking

`POST /Plugins/<guid>/Configuration` with the whole config object does exactly what the
dashboard's Save button does, and it is reproducible. Three things make it sharp:

- **Only one auth header works on 12.x.** `Authorization: MediaBrowser Token="<key>"`.
  The `X-Emby-Token` header and the `?api_key=` query parameter both **401** — they were
  dropped, so a script written against any pre-12 guide fails looking like a bad key.
- **Never round-trip the SSO plugin's config through the API.** The rule comes from the
  Flowfin build, which masked `OidSecret` as **`null`** on `GET`, so posting the config back
  wiped the client secret and locked out every SSO user. K0lin's build is untested here; its
  source shows no masking, in which case `GET` prints the secret in plain text instead. Use
  the provider form. Everything else here round-trips cleanly.
- **A POST replaces the whole object**, so always GET first and mutate, never post a
  partial config.

The plugin GUID is in `meta.json` in each plugin's directory under
`/config/data/plugins/<Name>_<version>/`.

### Enabling Home Screen Sections requires a restart

Flipping `Enabled` at runtime leaves the plugin half-alive: it registers no section
handlers, and `GET /HomeScreen/Sections?userId=<id>` then **blocks forever** instead of
erroring. Worse, the stuck request appears to hold per-user state, so every later request
for that user queues behind it — which reads as "every section is broken" when bisecting.
The same call with no `userId` answers instantly the whole time, which is the tell.

Restart the pod after enabling. Both users answered in under a tenth of a second
afterwards.

### What is set

| Plugin | Settings |
|---|---|
| **Home Screen Sections** | Enabled, lazy load on, ten sections (below), Movies/Shows set as the default libraries, Sonarr and Radarr wired, dates `DD/MM/YYYY` |
| **Intro Skipper** | `UseFileTransformationPlugin` **on**, `ProcessThreads` 2 × `MaxParallelism` 2 at `BelowNormal`, commercial scanning off, `ReanalyzeSettledSeasons` on, auto-skip off |
| **Jellyfin Enhanced** | Quality/language/rating tags, coloured ratings, metadata icons, watch progress, file sizes, release dates, reviews; Bookmarks / Activity Feed / Calendar / Downloads pages via Plugin Pages; active streams (own only); arr links |
| **Media Bar** | Shuffle 15 s, 25 items (12 films / 13 shows), preload 2, page backdrop synced, trailers on |
| **File Transformation** | Stock. Its `Transformations` list reads empty in config because other plugins register theirs at runtime — that is not a broken install. |
| **Webhook** | Two Gotify destinations — plugin events at priority 7, account events at 5. See below. |

Home screen row order: My Media, Continue Watching / Next Up, Recently Added Movies,
Recently Added Shows, Because You Watched, Watch Again, My List, Collections, Upcoming
Shows, Upcoming Movies. Ten rows against `NumSectionsPerPage` 10. Music, book, audiobook,
music-video and Live TV sections are all left off — there are no such libraries, only
**Movies** and **Shows** — and the Discover / My Requests sections are off because they
need Jellyseerr.

**`BecauseYouWatched` will not appear until there is local play history** to anchor it.
Nine of ten rows rendering is the healthy state on a fresh library, not a misconfiguration.

### Media Bar's `-1` means "use the built-in default"

Every numeric in its `WebConfig` ships as `-1`, which is a sentinel, not a value. The real
defaults and the accepted ranges are compiled into the plugin — the settings above are
deliberate departures from them, so do not read them as the defaults written out longhand.

### Wiring Sonarr and Radarr without leaking cluster-internal URLs

Home Screen Sections calls the arrs **server-side**, so it takes the cluster-internal
service URLs directly.

Jellyfin Enhanced is the awkward one: `SonarrInstances` / `RadarrInstances` are **JSON
strings**, each holding `Name`, `Url`, `ApiKey`, `Enabled` and `UrlMappings`, and the same
`Url` is used both server-side *and* as the href of a link the browser follows. The
`UrlMappings` field resolves that, and it is keyed on **the Jellyfin URL the browser is
using**, not on the arr's address:

```
https://jellyfin.<domain>|https://sonarr.<domain>
```

So `Url` stays internal for the server's own calls, and anyone browsing through the
Gateway gets a link to the public host. Getting this backwards yields links to
`*.svc.cluster.local` that only resolve inside the cluster.

The API keys are read out of each arr's own `config.xml` on its PVC, and they come to rest
in Jellyfin's plugin config on **its** PVC — unowned state in two places, git in neither.

### Plugins auto-update, deliberately

The built-in **Update Plugins** task carries a startup trigger *and* a 24-hour interval
trigger, so plugins move on their own — the SSO plugin upgraded itself mid-session during
a routine pod restart. This is left on by choice, but it interacts badly with the version
coupling above: **a pod restart is when plugin upgrades land**, so a restart is never
purely a restart. After one, check that SSO still redirects before assuming the cluster is
healthy:

```bash
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  https://jellyfin.<domain>/sso/OID/start/keycloak
```

A **302 carrying a `request_uri=urn:ietf:params:oauth:request_uri:...`** is the proof that
matters: the plugin pushed the authorization request to Keycloak, which it can only do
with a readable discovery document and a valid client secret. Anything else is a lockout
in progress, and the local admin is how you get back in.


### Webhook → Gotify

Two destinations, both on the **built-in Gotify type** — not the Generic one. Every guide
reaches for Generic plus an `X-Gotify-Key` header; it is unnecessary, because
`GotifyOptions` is native and handles the token itself.

| Destination | Events | Priority |
|---|---|---|
| Jellyfin plugins | `PluginInstalled`, `PluginUpdated`, `PluginUninstalled`, `PluginInstallationFailed`, `PendingRestart` | 7 |
| Jellyfin accounts | `AuthenticationFailure`, `UserCreated`, `UserDeleted`, `UserLockedOut` | 5 |

One entry carries one priority, which is the only reason these are two entries and not
one. The plugin set is 7 because the plugin that can move on its own is the one holding
SSO — this destination exists precisely because that happened unnoticed.

Deliberately **not** subscribed: `ItemAdded` (Sonarr and Radarr import constantly),
`PlaybackStart`/`Stop` (Trakt already scrobbles), `TaskCompleted` and `UserDataSaved`
(noise), `AuthenticationSuccess`.

`WebhookUri` is `http://gotify.monitoring.svc.cluster.local` — the in-cluster Service,
matching every other Gotify producer, and **without** `/message`: the client builds
`{WebhookUri}/message?token=…` itself, so including it would post to `/message/message`.

The token comes from `media/jellyfin-gotify-secret`, provisioned by `gotify-bootstrap` —
but **Jellyfin cannot read a Secret**, so it is pasted into the plugin config and a
rotation never reaches it. `design/decisions/gotify.md` carries that rule.

#### Four ways this fails silently

Each of these cost a round trip, and none produce an obvious error:

1. **The template must be base64-encoded.** `BaseOption.GetCompiledTemplate()` runs the
   stored string through `Base64Decode` before handing it to Handlebars, so a plain-text
   template throws inside the *sender*, not at save time. The dashboard encodes on save;
   anything writing the config directly has to do it too.
2. **`SendAllProperties: true` silently overrides the template.** With it on, the body is
   the raw property bag — `{"ServerId":…,"NotificationType":…}` — and the `Template` is
   never rendered at all. Gotify then rejects it with
   `Field 'message' is required`, which reads like a template bug and is not one. It must
   be **off** for a templated destination.
3. **Config changes only take effect after a pod restart.** Destinations are bound at
   startup, so editing the config on a running server produces *nothing* — no delivery,
   no error, not even a log line. Every "it still is not working" here was really "the
   server has not been restarted yet".
4. **`AuthenticationFailure` does not fire for an unknown username.** Jellyfin throws
   before raising the event, so testing with a made-up user proves nothing. Test with
   `UserCreated`/`UserDeleted` instead — create a throwaway user and delete it.

The template itself must render a complete Gotify message object, since the rendered text
*is* the POST body:

```handlebars
{
  "title": "Jellyfin: {{NotificationType}}",
  "message": "{{#if PluginName}}Plugin: {{PluginName}} {{PluginVersion}}\n{{/if}}{{#if NotificationUsername}}User: {{NotificationUsername}}\n{{/if}}Server: {{ServerName}}",
  "priority": {{Priority}}
}
```

`{{Priority}}` is injected by the Gotify client from the destination's own `Priority`, so
it needs no quoting. Handlebars HTML-escapes `{{ }}`, which is what keeps a title
containing a quote from breaking the JSON.

**The token appears in Jellyfin's own logs.** It is a query parameter, so any delivery
failure logs the full URL including the token at `[WRN]`. Rotating it means re-pasting it
here anyway; just do not paste those log lines anywhere public.

#### Verify

Installing and immediately uninstalling a plugin fires both plugin events without ever
loading it, so it leaves no config, database or state behind:

```bash
# install then immediately uninstall any small plugin from the dashboard, then:
mise exec -- kubectl logs -n media -l app.kubernetes.io/name=jellyfin | grep -i gotify
```

A clean run logs **nothing at all** from `Jellyfin.Plugin.Webhook` — it is quiet on
success and only speaks up on failure, so no output is the pass condition. Confirm the
two priority-7 messages (`PluginInstalled`, `PluginUninstalled`) arrived by reading
Gotify itself, with the client token from `monitoring/gotify-client-secret`:

```bash
curl -s "http://gotify.monitoring.svc.cluster.local/message?limit=5" \
  -H "X-Gotify-Key: ${CLIENT_TOKEN}"
```

## Theme

**Abyss** (`AumGupta/abyss-jellyfin`).

Jellyfin 12's React/MUI migration broke essentially the whole community theme scene: the
curated `awesome-jellyfin` list now hides every theme it used to carry — Ultrachromic,
Zesty, Finity, Flow, scyfin, Catppuccin, NetFin, Jamfin — as "may not work anymore",
leaving Abyss, Jellyfish and ElegantFin.

Abyss was chosen because it is tested against **12.1.x specifically** and styles **both**
the modern React/MUI interface and Desktop (Legacy) from one stylesheet, so it survives a
Display Mode change instead of forcing one. CSS variables declared after the import cover
accent colour, corner radius and fonts; it ships a "Lite mode" for weak clients.

Not chosen: **Jellyfish** (n00bcodr), a close second, sharing an author with Jellyfin
Enhanced; **ElegantFin**, which on v12 needs an un-upstreamed fork
(`mihaif7/elegantfin-jf12`).

### Import it pinned to a commit

*Dashboard → General → Custom CSS* holds one line (per-user overrides live in each user's
Display settings):

```css
@import url("https://cdn.jsdelivr.net/gh/AumGupta/abyss-jellyfin@c655780b4acd6b0bee3c61917bac314af02a4b9f/abyss.css");
```

Upstream documents `@main`, the unpinned-CDN shape KefinTweaks was rejected over. To update,
read the upstream diff and change the commit. A stylesheet can restyle and hide but not
execute, so it is a smaller hazard than KefinTweaks' JS — but the pin costs nothing.

**The pin does not cover every external fetch.** Besides jsDelivr for the stylesheet itself,
every client that loads the UI requests:

- `fonts.googleapis.com` — Google Sans, unpinned.
- `cdn.jsdelivr.net/npm/material-icons` — the Material Icons Round webfont, version-pinned.

Avoiding them means pasting the CSS inline without those two rules (the leading `@import`
and the `@font-face` block); icons then fall back to what Jellyfin ships, type to the system
stack.

### Gotchas

- **Custom CSS never reaches `/dashboard` on Jellyfin 12.** The admin dashboard is a
  separate React app that does not load it, so admin pages stay stock forever. Upstream
  behaviour, not a broken theme.
- **The theme must match Display Mode** (*Settings → Display → Display Mode*). Abyss
  covers Auto/modern and Desktop (Legacy) both, which is why it was picked, but a
  half-styled UI is the symptom to check this against first.
- **Re-check the theme after any Jellyfin image bump.** A pinned stylesheet does not
  follow Jellyfin's markup, so it degrades silently — same failure class as the UI plugins,
  without even a plugin dashboard to show a red mark.
