# Service Inventory

All services are managed by FluxCD via HelmReleases or raw manifests in `kubernetes/apps/`.
Every service is reachable only on the internal network or via Netbird VPN.

**Contents** — read this list, then only the section you need:

- Infrastructure / Platform
- Databases
- Auth
- Monitoring & Alerting
- Security
- Applications
- Media
- OIDC Callback URIs (non-obvious)

## Infrastructure / Platform

| Service | Namespace | Kind | Hostname | Auth | Notes |
|---|---|---|---|---|---|
| Cilium | kube-system | HelmRelease | — | — | CNI, Gateway API controller, kube-proxy replacement |
| Gateway API CRDs | kube-system | Kustomization (git) | — | — | experimental channel bundle; installs HTTPRoute, GRPCRoute, TCPRoute (v1), etc. |
| Sealed Secrets | kube-system | HelmRelease | — | — | Controller name `sealed-secrets-controller`; key rotation disabled |
| OpenBao | openbao | HelmRelease | `openbao.<domain>` | Keycloak OIDC (client `openbao`, gate `admin`); break-glass only from inside a pod | Secrets store for Homebox, a few service tokens and scripts; 3 replicas, Raft on `openebs-hostpath`. See `design/decisions/openbao.md` |
| openbao-backup | openbao | CronJob | — | — | Daily 00:30; Raft snapshot over the API; restic → rclone-filen |
| External Secrets Operator | external-secrets | HelmRelease | — | — | Copies OpenBao values into Secrets; `ClusterSecretStore` `openbao`, limited to the namespaces in its `conditions`. Generates the `{app}-role-password` database passwords |
| Reflector | kube-system | HelmRelease | — | — | Mirrors Secrets/ConfigMaps across namespaces |
| flux-operator | flux-system | HelmRelease | — | — | Installs Flux from the `FluxInstance` `flux`; see `design/decisions/flux.md` |
| flux-web | flux-system | HelmRelease (flux-operator chart, `web.serverOnly`) | `flux.<domain>` (HTTPRoute) | Keycloak OIDC, client `flux`; `user` → `flux-web-viewer` (no Secrets), `admin` → `flux-web-admin` | Flux Web UI; its own Kustomization so it cannot block the operator |
| Reloader | kube-system | HelmRelease | — | — | Rolling restarts on ConfigMap/Secret changes; the image tag must be set explicitly in values — the chart default renders a doubled `v` and the pod cannot pull |
| Descheduler | kube-system | HelmRelease | — | — | CronJob every 5 min, default policies |
| K8s-Cleaner | kube-system | HelmRelease | — | — | Controller Deployment (projectsveltos) plus two `Cleaner` CRs, `succeeded-pods` and `failed-pods`, each scheduled every 6h |
| Spegel | kube-system | HelmRelease | — | — | P2P image cache across nodes |
| etcd-snapshot | kube-system | CronJob | — | — | Daily 01:00; `talosctl etcd snapshot` from first reachable CP (`.11`→`.12`→`.13`); restic → `rclone:filen:backups/restic/etcd-snapshot`, 30-day retention |
| CNPG operator | cnpg-system | HelmRelease | — | — | CloudNativePG; manages `postgres` cluster |
| democratic-csi | democratic-csi | HelmRelease | — | — | `nfs-client` StorageClass (default); controller mounts Synology share |
| OpenEBS | openebs | HelmRelease | — | — | `openebs-hostpath` StorageClass; LocalPV at `/var/openebs/local` |
| cert-manager | cert-manager | HelmRelease | — | — | ClusterIssuer `letsencrypt-production` (DNS-01/Cloudflare) |
| external-dns | network | HelmRelease | — | — | `gateway-httproute` + `gateway-grpcroute` sources; opt-in annotation |
| blocky | network | HelmRelease | — | — | LAN DNS + ad blocking on `172.16.20.53:53`; second instance on the Pi (`design/decisions/dns.md`) |
| Shared Gateway | gateway | Gateway (Cilium) | `*.<domain>` → 172.16.20.50 | — | Single HTTPS Gateway; wildcard cert `shared-tls` |

---

## Databases

| Service | Namespace | Kind | Auth | Notes |
|---|---|---|---|---|
| CNPG cluster `postgres` | postgres | Cluster (CNPG) | Per-DB roles | 2 instances (1 primary + 1 replica); custom image with pgvector + VectorChord (Immich vector search on VectorChord); connects via `postgres-rw.postgres.svc.cluster.local:5432` |
| CNPG cluster `blocky-logs` | network | Cluster (CNPG) | Owner + read-only `grafana_ro` | 1 instance; Blocky's 14-day query log only; LAN LoadBalancer `172.16.20.54:5432` for the Pi (`design/decisions/dns.md`) |
| postgres-backup | postgres | CronJob | — | Daily 03:30; dumps all k8s DBs; restic → rclone-filen |

---

## Auth

| Service | Namespace | Kind | Hostname | Auth | Notes |
|---|---|---|---|---|---|
| Keycloak | keycloak | Keycloak CR (operator) | `sso.<domain>` | Self (OIDC provider) | **The identity provider.** Official Keycloak Operator from a tag-pinned GitRepository; realm `homelab` from a `KeycloakRealmImport`; CNPG Postgres. Service is `keycloak-service`. Realm mail via a socat sidecar to the Proton Bridge |
| Keycloak clients | keycloak | KeycloakOIDCClient CRs | — | — | One CR per app under `kubernetes/apps/keycloak/clients/`, each with a client secret that is sealed or generated in the cluster (`design/decisions/keycloak.md`). Requires the EXPERIMENTAL `client-admin-api:v2` server feature |
| keycloak-entitlements | keycloak | Job | — | — | Converges role mappers, groups, group→role mappings and browser-flow gates from `entitlements.conf`. Re-runs ~hourly and reports changes to Gotify. See `design/decisions/keycloak.md` |
| sso-audit | postgres | CronJob | — | — | Daily 07:15. Read-only comparison of Keycloak's gates and admin roles against Gitea, Immich, Paperless and RomM; mismatches go to Gotify |

---

## Monitoring & Alerting

| Service | Namespace | Kind | Hostname | Auth | Notes |
|---|---|---|---|---|---|
| Gotify | monitoring | HelmRelease | `gotify.<domain>` | SealedSecret admin creds | `gotify/server`; SQLite on `nfs-client` PVC; push notifications hub |
| gotify-bootstrap | monitoring | Job | — | — | Creates app/client tokens via Gotify REST API; writes `gotify-secret` into each app namespace; idempotent — Gotify 3 only discloses tokens on create/rotate, so the destination Secret is the source of truth and is reused when present. Re-runs ~hourly (TTL 3600 + 30m reconcile) and reports unexplained repairs as drift; script lives in a hash-suffixed generated ConfigMap, so editing it recreates the Job (`force: true`) |
| flux-notifications | monitoring | Provider + Alert | — | — | Flux notification-controller `Provider` (generic webhook → Gotify) + `Alert` at `eventSeverity: error`. Closes the "meta-hole": Flux itself can't fail silently. Watches `Kustomization` cluster-wide (all in flux-system — gapless backstop) + `HelmRelease` per app namespace. Token: `flux` app token in `monitoring/flux-gotify` (`headers: X-Gotify-Key`, written by gotify-bootstrap) |
| gotify-telegram | monitoring | Deployment | — | — | Python WebSocket bridge: Gotify `/stream` → Telegram Bot API; priority colours: 🔴 ≥8, 🟡 ≥5, 🟢 <5 |
| telegram-bot | monitoring | Deployment | — | — | Single-user Telegram bot: forwards Gotify messages after Clef triage, sends a FreshRSS news digest, answers `/status`. No route; reuses `telegram-secret`, answers only the owner's chat. State on an `nfs-client` PVC |
| telegram-bot-backup | monitoring | CronJob | — | — | Daily 06:15; the bot's state PVC, no downtime; restic → rclone-filen |
| am-gotify-bridge | monitoring | Deployment | — | — | Python HTTP bridge: AlertManager webhook → Gotify; listens :5000; reads `gotify-secret`; priority 8 firing / 5 resolved |
| dns-monitoring | monitoring | Kustomization | — | — | Scrapes both Blocky resolvers; Grafana dashboards `Blocky` and `Blocky query`; `Blocky Logs` datasource |
| UnPoller | monitoring | Deployment | — | Read-only local UniFi account | Polls the UDM SE every 60s and exports Prometheus metrics; five Grafana dashboards, `UniFi-Poller: …` (sites, clients, gateway, switches, access points). No route. See `design/decisions/monitoring.md` |
| coverage-audit | monitoring | CronJob | — | — | Daily 07:30. Read-only: reports to Gotify any routed hostname with no Gatus check or Homepage tile, and any PVC with no backup job. Deliberate gaps are in its `exemptions.json`. See `design/decisions/monitoring.md` |
| Gatus | monitoring | HelmRelease | `gatus.<domain>` | **none** | HTTP/HTTPS health checks + cert expiry for all services. Not on SSO — it has never had an OIDC client or secret |
| VictoriaMetrics Stack | monitoring | HelmRelease | — | — | `victoria-metrics-k8s-stack`; includes VMSingle (30Gi openebs-hostpath), VMAgent, VMAlert, AlertManager, Grafana, kube-state-metrics, node-exporter |
| VictoriaLogs | monitoring | VLSingle + VLAgent | — | — | Container logs from every node, 30 days or 10 GB, on an `nfs-client` PVC; read through Grafana only. Proton Mail Bridge and the *arr apps are excluded because they log credentials (`design/decisions/monitoring.md`) |
| Grafana | monitoring | HelmRelease (subchart) | `grafana.<domain>` | Keycloak OIDC | Dashboards for VictoriaMetrics data; client ID from the sealed `grafana-oidc-secret`, client secret generated (`keycloak.md`). Role comes from a JMESPath `role_attribute_path` over the flat `grafana_roles` claim (client roles `admin`/`editor`/`viewer`), strict, so a login whose role cannot be read is refused |

---

## Security

| Service | Namespace | Kind | Hostname | Auth | Notes |
|---|---|---|---|---|---|
| Falco | security | HelmRelease | — | — | Runtime security; `driver.kind: modern_ebpf` (Talos-compatible); Falcosidekick → Gotify |
| Trivy Operator | security | HelmRelease | — | — | In-cluster CVE + config audit scanning; `scanJobsConcurrentLimit: 2` |
| security-report | security | CronJob | — | — | Weekly (Mon 08:00); posts Trivy findings to Gotify, exploited vulnerabilities first, then fixable Criticals |
| exploited-cve-check | security | CronJob | — | — | Daily (07:45); matches Trivy reports against the CISA list of exploited vulnerabilities; posts new matches to Gotify |

---

## Applications

| Service | Namespace | Kind | Hostname | Auth | Storage |
|---|---|---|---|---|---|
| Immich | immich | HelmRelease | `immich.<domain>` | Keycloak OIDC | `nfs-client` PVC (library); CNPG Postgres (VectorChord embeddings) |
| immich-backup | immich | CronJob | — | — | Daily 03:00; Postgres dump + library PVC; restic → rclone-filen |
| Paperless-ngx | paperless | HelmRelease | `paperless.<domain>` | Keycloak OIDC (django-allauth) | `nfs-client` PVCs (data + media); CNPG Postgres |
| paperless-backup | paperless | CronJob | — | — | Daily 04:00; Postgres dump + data/media PVCs; restic → rclone-filen |
| Proton Mail Bridge | paperless | HelmRelease | — (ClusterIP `protonmail-bridge`: `:143` IMAP for Paperless, `:25` SMTP for Keycloak) | Proton account, entered once via CLI; state in the pod's vault | `openebs-hostpath` PVC (vault + gluon SQLite + message cache). Not backed up — recovery is a re-login |
| Gitea | gitea | HelmRelease | `gitea.<domain>` (HTTPS via HTTPRoute; git-over-SSH on `:22` via TCPRoute) | Keycloak OIDC (web); SSH keys (git) | `nfs-client` PVC (repos/LFS/attachments); CNPG Postgres; bundled standalone `valkey` for cache/session/queue |
| gitea-valkey-primary | gitea | StatefulSet (chart dep) | — | — | Cache/session/queue backing Gitea. One standalone pod, no auth, data on `emptyDir`: a restart drops sessions and queued jobs |
| gitea-backup | gitea | CronJob | — | — | Daily 05:00; Postgres dump + the `gitea-shared-storage` PVC (the one Gitea really uses); restic → rclone-filen |
| FreshRSS | freshrss | HelmRelease | `rss.<domain>` | Keycloak OIDC (Apache mod_auth_openidc) | `nfs-client` PVC (config); CNPG Postgres |
| freshrss-backup | freshrss | CronJob | — | — | Daily 06:00; `freshrss-data` PVC, no downtime; restic → rclone-filen |
| Reactive Resume | reactive-resume | HelmRelease | `cv.<domain>` | Keycloak OIDC only (client `reactive-resume`, gate `user`); password login off | `reactive-resume-data` PVC (`nfs-client`, uploads); CNPG Postgres (`reactiveresume`) |
| reactive-resume-backup | reactive-resume | CronJob | — | — | Daily 06:30; `reactive-resume-data` PVC (uploads), no downtime; restic → rclone-filen |
| Homebox | homebox | HelmRelease | `homebox.<domain>` | Built-in | `nfs-client` PVC (SQLite data dir) |
| homebox-backup | homebox | CronJob | — | — | Daily 02:00; SQLite data dir; restic → rclone-filen |
| CouchDB (Obsidian LiveSync) | obsidian | HelmRelease | `obsidian.<domain>` | **CouchDB HTTP Basic** (SealedSecret) — not on SSO | `couchdb-data` PVC (`openebs-hostpath`, RWO — shards + _users) |
| obsidian-backup | obsidian | CronJob | — | — | Daily 02:30; quiesced CouchDB data dir; restic → rclone-filen |
| Homepage | homepage | HelmRelease | `home.<domain>` | — | No storage. Tiles live in the chart's `helm-values.yml` (a `configMapGenerator`, so an edit makes a new ConfigMap and a Helm upgrade — Reloader is not in this path). Seven groups: **Media**, **AI** (LiteLLM), **Games**, **Documents**, **Development**, **Infrastructure**, and **Admin** (Kubernetes API), which starts collapsed. Every new externally-reachable service gets a tile — step 10 of gitops.md's "Adding a New Application" |
| Clef | ai | Deployment | — (ClusterIP `clef:8080`) | none — ClusterIP only, called by the Telegram bot | `clef-data` PVC (`openebs-hostpath`, RWO, node-local on `llm-1`): pinned venv and 19 GB weights, re-downloadable, not backed up. CPU-only decision model; requests 6Gi, limit 24Gi |
| LiteLLM | ai | HelmRelease | `llm.<domain>` | LiteLLM virtual keys (one per client), master key in `litellm-secret`; admin UI via Keycloak SSO (client `litellm`, admin-only) | Models declared in `config-configmap.yml`, provider addresses and keys in OpenBao (`ai/litellm`); CNPG Postgres (`litellm`) for keys/budgets/spend. Memory limit is sized from the startup migration spike, see `design/decisions/llm.md` |
| Degoog | degoog | HelmRelease | `degoog.<domain>` | — | Self-hosted search engine aggregator; `ghcr.io/degoog-org/degoog`; `nfs-client` PVC for engines/plugins/themes data; custom `currency-slot` plugin ("10 usd to eur", ECB rates via Frankfurter) lives in git and is mounted from a ConfigMap, the rest come from the Store. The Google engine fetches through the Store's FlareSolverr transport, pointed at `suwayomi-flaresolverr.media:8191/v1` (set in the UI, so it lives in `plugin-settings.json` on the PVC, not in git) |
| OpenSpeedTest | openspeedtest | HelmRelease | `speed.<domain>` | — (no SSO: no accounts or data, LAN-only) | Browser speed test through the shared Gateway (Envoy), so results match the path every app uses; `docker.io/openspeedtest/latest`, stateless. HTTPRoute sets `timeouts.request: 60s` because Cilium otherwise keeps Envoy's 15s route timeout, too short for a slow client's ~35 MB upload POST |

---

## Media

All media services are in the `media` namespace using `bjw-s/app-template`.
Linuxserver images with `PUID=2202` / `PGID=2200`. Shared `media-nfs` RWX PVC mounts Synology `/volume2/Media`.

| Service | Hostname | Image | Storage |
|---|---|---|---|
| Sonarr | `sonarr.<domain>` | `lscr.io/linuxserver/sonarr` | Config PVC (`nfs-client`) + `media-nfs`. Login: Keycloak through `servarr-proxy` |
| Radarr | `radarr.<domain>` | `lscr.io/linuxserver/radarr` | Config PVC (`nfs-client`) + `media-nfs`. Login: Keycloak through `servarr-proxy` |
| Prowlarr | `prowlarr.<domain>` | `lscr.io/linuxserver/prowlarr` | Config PVC (`nfs-client`), which also keeps the SQLite files from before the move to Postgres. Login: Keycloak through `servarr-proxy` |
| Bazarr | `bazarr.<domain>` | `lscr.io/linuxserver/bazarr` | Config PVC (`nfs-client`) + `media-nfs` (subtitles are written next to the videos). Login: Keycloak through `servarr-proxy` |
| servarr-proxy | — (behind the four hostnames above) | `quay.io/oauth2-proxy/oauth2-proxy` | none — one proxy per app, Keycloak client `servarr`, group `/servarr/admin`; except on Bazarr, the API paths skip the login and need the app's API key; see `design/decisions/oauth2-proxy.md` |
| SABnzbd | `nzb.<domain>` | `lscr.io/linuxserver/sabnzbd` | Config PVC (`nfs-client`) + `media-nfs` |
| Seerr | `seerr.<domain>` | `ghcr.io/seerr-team/seerr` | Config PVC (`nfs-client`) — pod `securityContext` instead of PUID/PGID |
| Plex | `plex.<domain>` | `lscr.io/linuxserver/plex` | Config PVC (`openebs-hostpath`, pinned to cp-1) + `media-nfs` (readOnly) |
| Jellyfin | `jellyfin.<domain>` | `lscr.io/linuxserver/jellyfin` | Config PVC (`openebs-hostpath`, pinned to **cp-2** — deliberately not cp-1, where Plex's is) + `media-nfs` (readOnly) + `emptyDir` at `/config/transcodes` |
| Suwayomi | `suwayomi.<domain>` | `ghcr.io/suwayomi/suwayomi-server` (+ `flaresolverr`) | `suwayomi-config` PVC (`nfs-client`, embedded H2) + `media-nfs` subPath `Manga` (downloads). Login: Keycloak through `suwayomi-proxy`, no path without it |
| Kavita | `kavita.<domain>` | `lscr.io/linuxserver/kavita` | `kavita-config` PVC (`nfs-client`, internal SQLite) + `media-nfs` subPath `Manga` (readOnly) |
| Tdarr | `tdarr.<domain>` | `ghcr.io/haveagitgat/tdarr` + `tdarr_node` | `tdarr-config` PVC (`nfs-client`, server only) + `media-nfs` (read-write, server and node); the node is pinned to **llm-1**, CPU x265 only, and its queue runs on boot (`startPaused: false` — set it back to `true` before changing a policy, see `design/decisions/tdarr.md`). No SSO (Tdarr has no OIDC) |
| RomM | `romm.<domain>` | `rommapp/romm` | `romm-config` PVC (`nfs-client`) + `media-nfs` subPath `Games` (ROM library) + `emptyDir` at `/redis-data` — CNPG Postgres for the app DB |
| Tautulli | `tautulli.<domain>` | `lscr.io/linuxserver/tautulli` | `tautulli-config` PVC (`nfs-client`, internal SQLite) — Plex monitoring and stats. linuxserver, not the official `ghcr.io/tautulli/tautulli`: that one fails the CI image scan on Criticals. No SSO (Tautulli has no OIDC): its own login, set in the UI on first visit. Plex URL in its settings: `http://plex.media.svc.cluster.local:32400` |
| CrossWatch | `crosswatch.<domain>` | `ghcr.io/cenodude/crosswatch` | `crosswatch-config` PVC (`nfs-client`) — Plex↔Jellyfin watch-history sync; see `design/decisions/watch-sync.md` |
| matcha (Minecraft) | `matcha.<domain>` (TCP 25565 via Velocity) · `matcha-map.<domain>` | `itzg/minecraft-server` (Paper) | `matcha-data` PVC (`openebs-hostpath`) + `mc-backups` (`nfs-client`, RWX) |
| vanilla (Minecraft) | `vanilla.<domain>` (TCP 25565 via Velocity) · `vanilla-map.<domain>` | `itzg/minecraft-server` (Paper) | `vanilla-data` PVC (`openebs-hostpath`) + `mc-backups` (`nfs-client`, RWX) |
| minecraft-proxy | — (LoadBalancer `172.16.20.52:25565`) | `itzg/mc-proxy` (Velocity) | none |
| minecraft-valkey | — (ClusterIP `:6379`) | `valkey/valkey` | none |
| minecraft-events | — (no Service) | `ghcr.io/lucid-void/backup-tools` | none |
| media-config-backup | — (daily CronJob 04:30, no Service) | `ghcr.io/lucid-void/backup-tools` | The twelve `*-config` PVCs of bazarr, crosswatch, kavita, prowlarr, radarr, romm, sabnzbd, seerr, sonarr, suwayomi, tautulli and tdarr, read-only; restic → rclone-filen |

Image tags are pinned in each app's `helmrelease.yml` and are not repeated here; linuxserver
images always need the full tag (see `design/decisions/images.md`).

Sonarr, Radarr, Prowlarr and Bazarr run on CNPG Postgres; their HelmReleases hardcode the CNPG endpoint.
The completed one-shot `migrate-sonarr` and `migrate-radarr` Jobs are still in `media` and
are **not in git** — never re-apply them: they run `WITH data only, truncate`, which wipes
the live database and reloads it from a stale `sonarr.db`.

---

## OIDC Callback URIs (non-obvious)

Every client id below is the plain application name (`gitea`, `immich`, …), taken from
the `KeycloakOIDCClient`'s `metadata.name`.

| App | Callback URI | Notes |
|---|---|---|
| Immich | `https://immich.<domain>/auth/login`, `/user-settings`, `/api/oauth/mobile-redirect` | The mobile redirect proxies to `app.immich:///oauth-callback` |
| Paperless | `https://paperless.<domain>/accounts/oidc/keycloak/login/callback/` | django-allauth path; the `keycloak` segment is the `provider_id` in `PAPERLESS_SOCIALACCOUNT_PROVIDERS` and must match it exactly |
| FreshRSS | `https://rss.<domain>/i/oidc/` | Apache mod_auth_openidc; NOT `/i/?get=oidc` |
| Gitea | `https://gitea.<domain>/user/oauth2/Keycloak/callback` | The provider-name segment is case-sensitive and comes from the auth source's name in Gitea's DB, not from the client id |
| Kavita | `https://kavita.<domain>/signin-oidc` | ASP.NET OIDC middleware path; creds read from `/config/appsettings.json` (`OpenIdConnectSettings`), merged in by an initContainer |
| RomM | `https://romm.<domain>/api/oauth/openid` | `client_secret_basic`. All `OIDC_*` vars come from the sealed `media/romm-oidc-secret` — except `OIDC_ALLOW_REGISTRATION`, pinned to `true` in the HelmRelease, which must stay true for a Keycloak user's first login to create the RomM account, and the non-secret `OIDC_CLAIM_ROLES`/`OIDC_ROLE_*`, also in the HelmRelease |
| CrossWatch | `https://crosswatch.<domain>/api/app-auth/oidc/callback` | Keycloak OIDC, admin-only: gated on the `admin` client role. Path read from `api/authOidcAPI.py` in the running image (`_callback_url`); the app never shows it in its UI. Issuer is `https://sso.<domain>/realms/homelab` |
| Proxmox VE | `https://pve.<domain>:8006` (+ `:443`) | Bare-metal host (172.16.20.3), not in-cluster. Redirect = web UI base URL (no path); `client_secret_basic`. Creds in the sealed `keycloak/proxmox-client-secret`, copied into the Proxmox `keycloak` realm manually (`pveum`, username claim `username` → `<user>@keycloak`). Not the default realm, so a Keycloak outage cannot lock the hypervisor out. See `design/runbook/operations.md`. |
| Sonarr, Radarr, Prowlarr, Bazarr | `https://<app>.<domain>/oauth2/callback` | oauth2-proxy's path, not the app's; one client `servarr` for all four |
| changedetection, Suwayomi | `https://<app>.<domain>/oauth2/callback` | oauth2-proxy's path; one client per app |
| OpenBao | `https://openbao.<domain>/ui/vault/auth/oidc/oidc/callback` | The second `oidc` is the auth mount's name. `http://localhost:8250/oidc/callback` is for `bao login` on a workstation, the only one role `shell` accepts. The default role is `admin`, which accepts both |
| Reactive Resume | `https://cv.<domain>/api/auth/callback/custom` | `custom` is the app's fixed id for its generic OAuth provider, not the client id |
| Grafana | `https://grafana.<domain>/login/generic_oauth` | Role from `role_attribute_path` over `grafana_roles`. **`oauth_allow_insecure_email_lookup` defaults false**, so Grafana matches only on `sub` — a pre-existing user with the same email collides instead of linking |

Gatus is **not** in this table and never has been — it has no OIDC client or secret.
It is not on SSO.

