# Media and manga stacks

**Read before editing:** `kubernetes/apps/media/` (excluding `plex/`, `jellyfin/`, `romm/`, `minecraft*/`, which keep their own decision files)

## Current state

**Media stack.** sonarr/radarr/prowlarr/bazarr/sabnzbd/seerr in the `media` namespace, all
`bjw-s/app-template`. A new *arr app goes into the log collector's exclude filter first: it
logs its database password (`design/decisions/monitoring.md`). Linuxserver images run `PUID=2202`/`PGID=2200`. Seerr has no
linuxserver image — it uses `ghcr.io/seerr-team/seerr` with pod `securityContext`
(`runAsUser`/`runAsGroup`/`fsGroup`) instead of PUID/PGID env vars. Shared `media-nfs`
RWX PVC for the Synology Media share; per-service `nfs-client` PVC for config.

**SABnzbd behind the Gateway.** SABnzbd answers 403 to any request with an
`X-Forwarded-For` header unless `verify_xff_header` is on and the sender is in
`xff_trusted_hosts`; the Gateway always adds that header. The `trust-gateway`
initContainer sets those two keys in `sabnzbd.ini` on every start and leaves the other
settings alone, so a change to either in the web UI lasts only until the next restart.
It trusts the pod CIDR: the Gateway connects from the Cilium ingress IPs, one per node,
which can change when a node is rebuilt. The cost is that any pod can state a false client
address. That grants no access a pod lacks, since SABnzbd already counts private
addresses as local, but it can sidestep the per-address login lockout. With no list set,
SABnzbd trusts every private range, which is wider. On a first install there is no file
yet, so the container does nothing until the next start.

**Sonarr, Radarr and Prowlarr have no login of their own** (`<APP>__AUTH__METHOD=External`):
an oauth2-proxy asks Keycloak, and each app's `networkpolicy.yml` lists who may skip it
(`design/decisions/oauth2-proxy.md`). They reach each other, and Seerr and Jellyfin's
plugins reach them, by in-cluster URL and API key. From outside the cluster, their API,
calendar feeds and Prowlarr's indexer URLs need no Keycloak login: there the app checks its
API key, and that key is the only lock.

**Prowlarr on Postgres** since December 2026, because `/ping` froze and the liveness probe kept
restarting it (32 restarts in a month). Whether the move stops that is not certain.

- **Proven:** in a freeze the web server still answered other calls. `/ping` only reads the config
  table, then SQLite in WAL mode on NFS. In 7 days Prowlarr failed 75 of 19,921 liveness probes;
  Sonarr and Radarr, on Postgres, failed none.
- **Assumed:** that SQLite on NFS is what hung. IO pressure was zero in a freeze, so a lock inside
  Prowlarr is possible. The freezes became far more common with Prowlarr 3.x, but Cilium was
  upgraded in the same minute.
- **If it still freezes,** read `/proc/<pid>/task/*/wchan` during one: an NFS or RPC wait means
  storage, a futex or a sleep means a lock in Prowlarr. `failureThreshold` stays at 5 (Sonarr and
  Radarr: 15), so that a freeze still shows as a restart.

The `import-*` init containers copied `prowlarr.db` over once (`prowlarr/app/sqlite-import/`). They
stop Prowlarr from starting on an empty database, skip once `homelab.sqlite_import` holds
`IMPORT_ID`, and never write to the PVC. The API key is in `config.xml`, not in the database.

- **Never change `IMPORT_ID` on a live database:** a new value replaces Postgres with the old
  `prowlarr.db`. That is only right when trying the move again after going back to SQLite.
- **Remove the init containers, their ConfigMap and the HelmRelease `timeout` once the move is
  final.** Until then an empty Postgres (a rebuild) is filled from the old file.

**Bazarr** finds subtitles for what Sonarr and Radarr hold and writes them next to the videos.
It mounts `media-nfs` at `/Media` like they do, so it needs no path mappings, and calls them
at their in-cluster URLs with their API keys. Its database is CNPG Postgres, set through
`POSTGRES_*` variables; the config PVC holds `config.yaml`, logs and caches. Its own login
stays off (`auth.type: null`, the default), and it sits behind the same oauth2-proxy with no
open path. The Sonarr, Radarr, language and provider settings are made in its web UI and live
on the PVC, not in git.

**Manga stack.** Suwayomi-Server (downloader) + Kavita (reader) in `media`, both
`app-template`, writing/reading `media-nfs` subPath `Manga`. Single `app-template`
HelmRelease: controller `app` (`ghcr.io/suwayomi/suwayomi-server`, port `4567`,
embedded H2 DB — no CNPG) + controller `flaresolverr`
(`ghcr.io/flaresolverr/flaresolverr`, service `suwayomi-flaresolverr:8191`); services
are `suwayomi-app`/`suwayomi-flaresolverr` (HTTPRoute → `suwayomi-app:4567`). Config via
env: `BIND_PORT`, `DOWNLOAD_AS_CBZ=true`, `AUTH_MODE=none`,
`FLARESOLVERR_ENABLED`/`FLARESOLVERR_URL` — see `server-reference.conf` upstream. Runs
as uid 2202/gid 2200 (the image `chmod 777`s `/home/suwayomi` so arbitrary UIDs work).
Data dir `/home/suwayomi/.local/share/Tachidesk` is on the `suwayomi-config`
nfs-client PVC; downloads are a nested mount — `media-nfs` subPath `Manga` mounted at
`…/Tachidesk/downloads` so CBZs land on the Synology share for Kavita. No login of its
own and no API key: the oauth2-proxy `suwayomi-proxy` asks Keycloak on every path, and
`networkpolicy.yml` closes the way round it (`design/decisions/oauth2-proxy.md`). OPDS
readers and phone apps therefore cannot connect. FlareSolverr is not covered by either.
Suwayomi ships with no extension repos
(legal reasons); `EXTENSION_REPOS` seeds the Keiyoushi repo
(`["https://github.com/keiyoushi/extensions/tree/repo"]`) so sources are installable —
installing a source and adding a manga is runtime app-state, done in the web UI, not
GitOps. For licensed English titles use a source like ComicK/Bato/WeebCentral
(Keiyoushi), not MangaDex (licensed-empty). Degoog's Google engine also uses this FlareSolverr, so scaling Suwayomi to 0 breaks Google results in Degoog.

Kavita's first admin is created by an idempotent `kavita-bootstrap` Job
(POST `/api/account/register`; first user auto-becomes admin; creds from
`kavita-admin-secret` SealedSecret; HTTP 400 = admin already exists, treated as
success).

**Kavita OIDC.** Kavita reads OIDC creds only from `/config/appsettings.json` under key
`OpenIdConnectSettings` (`Authority`+`ClientId`+`Secret`, all three required for
`Enabled`) — it does not bind env vars and manages this file itself. Callback URI:
`https://kavita.<domain>/signin-oidc` (ASP.NET middleware const). Wiring: a
`KeycloakOIDCClient` CR registers the client and the sealed flat `kavita-oidc-secret`
(`OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET`) lands in `media`; a `backup-tools`
initContainer (`oidc-config`, run as root) idempotently merges `{Authority,ClientId,Secret}` into
appsettings.json on each boot (`Authority` static). app-template initContainer env is
the raw k8s array schema and only allows `value`/`fieldRef`/`resourceFieldRef` (no
`secretKeyRef`), and `secretRef.optional` is stripped, so the secret is injected via
non-optional `envFrom` — the pod waits in `CreateContainerConfigError` until the
SealedSecrets controller unseals it, then self-heals. The client secret itself is generated
(`keycloak.md`): it overrides the sealed one in the init container, and
`reloader.stakater.com/auto` restarts Kavita on a rotation. Do not rotate between 04:30 and 05:00
UTC, when `media-config-backup` scales Kavita to 0. `kavita-bootstrap` must not send the secret:
a run that started before a rotation would write the old one back.

**Kavita roles follow the `kavita_roles` claim on every login**, through
`syncUserSettings=true` and `rolesClaim=kavita_roles`. It reads its own vocabulary:
`Login`, `admin` (matched case-insensitively) and `library-<name>`, granted by the
`/kavita/*` groups in `entitlements.conf`. With sync on, the `default*` settings below no
longer apply, so **a new library needs a new `library-<name>` role** on the client and in
those groups, or non-admins cannot see it. The bootstrap admin is never synced.

OIDC account provisioning is a DB setting, not appsettings.json/env —
`provisionAccounts`/`requireVerifiedEmail`/`defaultRoles`/`defaultLibraries` default
off/empty. `kavita-bootstrap` configures them via `POST /api/settings`:
`provisionAccounts=true`, `requireVerifiedEmail=false`, `defaultRoles=["Login"]`
(non-admin reader — `Login` is the minimum to authenticate), `defaultLibraries=<all>`,
`defaultAgeRestriction=-1` (NotApplicable) + `defaultIncludeUnknowns=true`. `UpdateSettings`
writes `Authority`/`ClientId`/`Secret` back to appsettings.json and the GET masks the
secret, so the Job re-injects the real `OIDC_CLIENT_SECRET` from `kavita-oidc-secret` in
the POST.

## Rules

- **Do not deploy Tranga, Kaizoku or mangal** — Tranga's
  4-connector set (WeebCentral/MangaDex/AsuraComic/Mangaworld) cannot reliably source
  licensed English titles (e.g. MangaDex is licensed-empty for some, WeebCentral's
  image-URL extraction breaks upstream). Kaizoku and mangal are archived upstream.
  Suwayomi's Tachiyomi/Mihon extension ecosystem gives far broader coverage.
- **Keep `defaultAgeRestriction=-1` and `defaultIncludeUnknowns=true` on Kavita** —
  Suwayomi's manga carry no age-rating metadata (→ `Unknown`), and Kavita's own defaults
  (`Unknown`/`includeUnknowns=false`) filter all such content out, leaving non-admin
  users an empty library. Admins bypass age restrictions regardless.
- **Always re-inject the real `OIDC_CLIENT_SECRET` when calling Kavita's
  `POST /api/settings`** — the preceding GET returns a masked secret, and posting that
  back verbatim breaks OIDC.

## Verify

```bash
kubectl get deployments -n media
kubectl get pod -n media -l app.kubernetes.io/name=kavita -o jsonpath='{.items[*].status.phase}'
```
