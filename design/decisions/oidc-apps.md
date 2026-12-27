# FreshRSS, Paperless and Reactive Resume OIDC

**Read before editing:** `kubernetes/apps/freshrss/`, `kubernetes/apps/paperless/paperless/`, `kubernetes/apps/reactive-resume/`

## Current state

**FreshRSS** uses Apache mod_auth_openidc (`OIDC_ENABLED=1`). Redirect URI is
`https://rss.<domain>/i/oidc/` — not `/i/?get=oidc`, which is the old PHP lib path.
Required env vars: `OIDC_CLIENT_CRYPTO_KEY` (session passphrase),
`OIDC_REMOTE_USER_CLAIM`, `OIDC_X_FORWARDED_HEADERS` (real header names, not PHP var
names, and only `X-Forwarded-Proto`: the Gateway sends no `X-Forwarded-Host` or `-Port`,
and each listed header a request lacks logs a warning). The probes use `/api/`, which
answers 200 without a login; `/` redirects to Keycloak. The client secret is generated
(`keycloak.md`); client ID and crypto key come from the sealed `freshrss-oidc-secret` via
`envFrom` — never inline them in the HelmRelease: the GitHub copy of this repo is public.

**FreshRSS reads its database password only from `data/config.php` on the volume**; the image
ignores a `DB_PASS` variable. So the init container `db-password` writes the password from
the Secret into that file at every start, with FreshRSS's own `cli/reconfigure.php`. It runs
as `www-data` (uid 33), like the web server, so FreshRSS can still save its settings. On an
empty volume it changes nothing and the web installer starts. The tool saves the whole file,
as the settings page does, so every setting in it stays at its current value when an upgrade
changes a default. `config.php.bak.php` beside it can hold the previous password.

**Paperless** goes via django-allauth 65.x: `PAPERLESS_SOCIALACCOUNT_PROVIDERS` JSON env
var with `openid_connect.APPS[].provider_id = "keycloak"`. Callback URI:
`https://paperless.<domain>/accounts/oidc/keycloak/login/callback/` — allauth 65.x's
path shape is `/accounts/oidc/<provider_id>/`, not `/accounts/<provider_id>/`. Must also
set `PAPERLESS_APPS: "allauth.socialaccount.providers.openid_connect"`, or the provider
is never registered in `INSTALLED_APPS` and the login button never appears. Also needs
`PAPERLESS_ACCOUNT_DEFAULT_HTTP_PROTOCOL=https` and
`PAPERLESS_ACCOUNT_EMAIL_VERIFICATION=none`. The JSON is a template in
`kubernetes/apps/keycloak/client-secrets/app/externalsecrets.yml`.

**`provider_id` is part of the callback URI**, so changing it changes the URI that must
be registered on the IdP side, and it also keys the `socialaccount_socialaccount` rows
already in the database — existing links do not follow a rename.

**Paperless superuser follows the `paperless_roles` claim on every login**, through
`PAPERLESS_SOCIAL_ACCOUNT_SYNC_GROUPS_CLAIM` and `..._SYNC_SUPERUSER_GROUP: admin`. Group
sync itself stays off: Paperless is admin-only here, and its login gate requires the `admin`
role, so `/paperless/admin` is the only group that can log in. A login whose token lacks the
claim loses superuser, so the mapper must exist first. The local admin account has no social link and is not touched.

**FreshRSS cannot read a role.** `is_admin` lives in `data/users/<name>/config.php` and is
set in the FreshRSS UI.

**Reactive Resume** uses the app's generic OAuth provider, configured with `OAUTH_*`. The
callback is `https://cv.<domain>/api/auth/callback/custom`. `OAUTH_CLIENT_ID`
and `AUTH_SECRET` come from the sealed `reactive-resume-secret`; `OAUTH_CLIENT_SECRET` is
generated (`keycloak.md`). The app
cannot read a role, so the login gate decides who gets in. AI is off because
`ENCRYPTION_SECRET`, `AI_*` and web search are unset: without them no provider can be
configured. The app migrates its own schema at startup, hence `strategy: Recreate`.

`settings.token_auth_method` is pinned to `client_secret_post`. Left unset, allauth
infers it from the discovery document — and that inference rule changed in allauth
`65.16` (shipped in paperless v3.0): the prior version returned `client_secret_basic`
whenever it was advertised; `65.16` instead returns
`"client_secret_post" not in methods and "client_secret_basic" in methods`. Keycloak,
like Zitadel before it, advertises both, so the inferred value differs across that
version boundary — which is why it is pinned rather than left to inference.

## Rules

- **Pin `token_auth_method` to whatever the client is actually registered as, never to
  what a migration guide recommends** — allauth's generic upgrade advice is to pin
  `client_secret_basic`, which would break this setup. The `65.16` inference-rule change
  is exactly what makes this non-obvious: an unset value can silently flip which method
  gets used on an otherwise-unrelated paperless upgrade.
- **Always set `PAPERLESS_APPS` alongside `PAPERLESS_SOCIALACCOUNT_PROVIDERS`** — without
  it the OIDC provider class is never registered in `INSTALLED_APPS`, and the failure
  mode is silent: no error, just no login button.
- **Keep `Host: localhost` on the Paperless probes.** Since 3.5.0, setting `PAPERLESS_URL`
  limits `ALLOWED_HOSTS` to that hostname plus `localhost`, so a probe that sends the pod IP
  gets a 400. A minor upgrade that migrates the database and then fails its probes cannot
  be rolled back: the old release crash-loops on the migrated schema
  (`documents_tag.tn_ancestors_pks does not exist`). A Paperless rollback cannot undo
  migrations, so the fix is to roll forward, never to roll back.
- **Before a planned Paperless restart, wait until File Tasks is empty.** Waiting web uploads and
  mail attachments sit in the container's `/tmp`, so a restart loses them. A lost mail
  attachment is marked as failed and not fetched again. Files in `/consume` are safe.
- **Never set `FLAG_DISABLE_SIGNUPS` on Reactive Resume** — it also blocks the account a
  first SSO login creates. `FLAG_DISABLE_EMAIL_AUTH` removes the password form and the
  Keycloak gate limits who can log in.
- **Keep Reactive Resume's liveness probe on TCP** — `/api/health` fails while Postgres is
  down, so using it for liveness would restart a healthy app during a database outage.
- **Never remove FreshRSS's `db-password` init container to roll something back** — the file
  keeps the last password it was given, so after the next change FreshRSS cannot log in. The
  pod can still say Ready, because `/api/` does not touch the database.
- **Use FreshRSS's `/i/oidc/` redirect path, never `/i/?get=oidc`** — the latter does not
  exist; it belonged to a removed OIDC library.

## Verify

```bash
kubectl get secret freshrss-oidc-secret -n freshrss -o jsonpath='{.data}' | tr ',' '\n'
kubectl get secret paperless-oidc-secret -n paperless -o jsonpath='{.data}' | tr ',' '\n'
```
