# RomM

**Read before editing:** `kubernetes/apps/media/romm/`

## Current state

Game/ROM manager in `media` at `romm.<domain>` (`rommapp/romm`, port `8080`).
Single `app-template` controller `app` → Deployment/Service `romm`.

External CNPG Postgres via `ROMM_DB_DRIVER=postgresql` (password from
`romm-role-password`, generated in the cluster: `cnpg.md`, "Generated passwords");
embedded Valkey persists to an `emptyDir` at `/redis-data` — kept off NFS because of AOF/fsync locking. ROM library is `media-nfs` subPath `Games`
mounted at `/romm/library`, organised as `Games/roms/<platform>/…`.

`ROMM_AUTH_SECRET_KEY` (session signing, ≥32 bytes, must stay stable) comes from the
`romm-secret` SealedSecret. The IGDB keys come from OpenBao (`openbao.md`, "Service tokens").
`HASHEOUS_API_ENABLED=true` gives keyless metadata; IGDB
(Twitch dev app) is optional.

OIDC via Keycloak: `client_secret_basic`, redirect `…/api/oauth/openid`. `OIDC_CLIENT_SECRET`
is generated (`keycloak.md`); the other `OIDC_*` vars (including `OIDC_ENABLED`) live in the
sealed `media/romm-oidc-secret` and are
consumed via **optional** `envFrom` — absent means OIDC off (local admin via the
first-run wizard), present means OIDC on (Reloader restarts on rotation). No bootstrap
Job needed.

**An account with no stored subject links on the `email` claim**, which makes RomM the one
app that survived the Zitadel→Keycloak cutover without re-linking. Once linked it holds
`oidc_issuer` and `oidc_sub`.

**`users.role` follows the `romm_roles` claim on every login:** `admin` gives admin and
`user` gives user. RomM has one non-admin kind, so `OIDC_ROLE_VIEWER` and
`OIDC_ROLE_EDITOR` mean the same thing, and it refuses a token that carries the claim with
no matching role. `permission_group_id` is still managed in RomM.

## Rules

- **The image runs as root and ignores PUID/PGID** — no securityContext override
  ([rommapp/romm#1302](https://github.com/rommapp/romm/issues/1302)); forcing non-root
  breaks its s6 init.
- **Pin `OIDC_ALLOW_REGISTRATION=true` explicitly in the HelmRelease `env`** (v5+) —
  this gates whether an OIDC login may create an account, and it is set in the
  HelmRelease `env` rather than the secret, so it never shadows `romm-oidc-secret`. It
  must stay `true` because Keycloak is the only user store: an account only exists after
  its first sign-in.
- **Pin `FORWARDED_ALLOW_IPS="*"` in the HelmRelease `env`** (5.4+) — upstream narrowed the default to loopback, which no longer trusts the Cilium Gateway's `X-Forwarded-*` headers (http:// redirects behind the https hostname, proxy IP in the audit log). Safe because the pod is reachable only through the Gateway. `ROMM_CORS_ALLOWED_ORIGINS` now defaults to deny; the web UI is same-origin, so leave it unset.
- **Never assume a squashed-migration DB can be upgraded across the boundary** — v5
  squashed migrations 0002–0008 into `0001_initial_models`, so a DB whose
  `alembic_version` sits in that squashed range cannot be upgraded from there.

## Switch title ids and Tinfoil

Tinfoil, and the `titledb` block of `/api/feeds/tinfoil`, identify a Switch file only by a
`[0100XXXXXXXXXXXX]` title id in its filename; a No-Intro or scene name without one shows
up unrecognised. RomM fills the id in itself: `ROM_CONVERTO_ENABLED=true` makes the scan
read it out of the file with rom-converto, and `filesystem.embed_switch_title_ids: true`
in `config.yml` (the `romm-configfile` ConfigMap) renames the file to add
` [TITLEID][vVERSION]` before the extension, **on the media share**.

- **Encrypted NSP/XCI need the owner's `prod.keys` in the switch firmware folder**
  (`Games/bios/switch/prod.keys` on the Media share). RomM runs rom-converto from that
  folder. Never commit or print key material; without the file nothing is read.
- **Only a scan that rebuilds a ROM's files embeds the id:** a new file, a Complete scan,
  or a rescan of selected ROMs. A Quick scan skips ROMs that already exist. There is no
  dry-run.
- **`config.yml` is read-only** (ConfigMap). RomM's UI cannot save exclusions or
  platform bindings; put them in the ConfigMap.
- **Keep the Switch titledb import off** (`ENABLE_SCHEDULED_UPDATE_SWITCH_TITLEDB: "false"`,
  no manual "Update Switch TitleDB" task). While its store
  (`/romm/resources/metadata/switch_titledb.*.sqlite` on the romm-config PVC, since 5.5.0)
  exists, the feed's `titledb` block is filled, and CyberFoil turns each entry into its
  own row with no download URL: every game shows twice, once unselectable. Disabling the
  schedule does not delete the store; remove the file by hand. Trade-off: Switch matching
  loses the titledb name lookup from a title id; IGDB still matches by name, and existing
  matches stay.
