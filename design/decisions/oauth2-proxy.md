# oauth2-proxy — Keycloak login for apps without OIDC

**Contents:** Current state · Open without a login · Why this shape · Rules · Create or rotate the secrets · Add an app · Verify

**Read before editing:** `servarr-proxy/`, `suwayomi-proxy/` (both `kubernetes/apps/media/`),
`kubernetes/apps/changedetection/changedetection-proxy/`, and `route.yml`,
`networkpolicy.yml` or the login settings of any app in the table below.

## Current state

An app that cannot do OIDC gets an oauth2-proxy between the Gateway and itself. The app's
own login is off, so three things together replace it, and none may be removed alone:

1. The `HTTPRoute` points at the proxy, never at the app.
2. The proxy lets in only holders of the client's `admin` role. The paths under
   "Open without a login" are the exception: there the app checks its API key.
3. A `CiliumNetworkPolicy` on the app admits only the proxy, the app's real in-cluster
   clients, Gatus and the kubelet.

| Apps | Proxy release | Keycloak client | Group |
|---|---|---|---|
| Sonarr, Radarr, Prowlarr, Bazarr | `media/servarr-proxy` | `servarr` | `/servarr/admin` |
| changedetection | `changedetection/changedetection-proxy` | `changedetection` | `/changedetection/admin` |
| Suwayomi | `media/suwayomi-proxy` | `suwayomi` | `/suwayomi/admin` |

One proxy runs per hostname: oauth2-proxy picks its upstream by path, never by host. Apps
with the same people share a HelmRelease, one controller each. Settings live in the
`oauth2-proxy.cfg` of each release; the callback, the upstream and the open paths are
arguments per app.

**Failure is closed.** Proxy down: that app answers 503 through the Gateway, while
in-cluster clients carry on. Keycloak down: no new logins, and open sessions end at their
next refresh, so within about 15 minutes. A proxy that starts while Keycloak is down
restarts until it answers.

## Open without a login

API clients outside the cluster (phone apps, calendar subscriptions, scripts) cannot do a
Keycloak login, so these paths go straight to the app. Each one is a `--skip-auth-route`.

| App | Open path | For |
|---|---|---|
| Sonarr, Radarr | `/api/v3/…` | API clients |
| Sonarr | `GET /feed/v3/calendar/Sonarr.ics` | calendar subscriptions |
| Radarr | `GET /feed/v3/calendar/Radarr.ics` | calendar subscriptions |
| Prowlarr | `/api/v1/…` | API clients, and `indexer/<id>/newznab` and `/download` in it |
| Prowlarr | `GET /<id>/api`, `GET /<id>/download` | an outside app that uses Prowlarr as its indexer |
| changedetection | `/api/v1/` + `watch…`, `tag…`, `tags`, `search`, `import`, `systeminfo`, `changes`, `notifications…` | API clients, the browser extension |

**Suwayomi has no open path**: it checks no key anywhere, so OPDS readers and phone apps
cannot connect.

Sonarr, Radarr and Prowlarr reject a request without the right key on all of theirs, also
with their login set to `External`: these routes fall under the app's fallback policy, which accepts an API key and
nothing else. `External` only opens routes marked with the `UI` policy: `/initialize.json`
and the static files. **So the API key is the only lock on these paths, from anywhere that
reaches the Gateway.** A leaked key works until it is rotated.

changedetection answers `403` without its key (`x-api-key`). Its API resources
are listed one by one, because each carries its own check and one does not:
`/api/v1/full-spec` answers anyone. A new upstream API path is thus closed until it is added.

Behind the login on purpose:

- Everything on Bazarr — no outside client needs it, and `/` returns its API key in the page.
- `/MediaCover/…` — the app serves it without a key. Outside clients can use
  `/api/v3/MediaCover/…`, which checks one.
- `/signalr/…` — it checks a key, but only the web UI is known to use it.
- `/ping` — no key check, and Gatus asks the app directly.
- `/api` without a version, and any other spelling (`/API/…`) — no known client needs them.
- changedetection's feeds, `/rss…` — nobody reads them. They check a token (`?token=`), so they
  can be opened again (`design/decisions/changedetection.md`, Rules).
- changedetection's `/api/v1/full-spec` — no key check. `/mcp/v1` — switched off in this
  deployment.

## Why this shape

- **External auth at the Gateway** (the HTTPRoute `ExternalAuth` filter) — Cilium's code has
  it, its docs do not list it. It adds a filter to the listener every service shares, so a
  fault there reaches every app. Reconsider once Cilium documents it.
- **One proxy for all apps** — impossible for apps that each live at `/`, see above.
- **The app's own OIDC** — Radarr's admits one fixed user. Bazarr's is set in its web UI and
  admits a list of user ids, so neither follows the Keycloak role.
- **Keeping the app's own login on behind the proxy** — a second prompt. "Disabled for local
  addresses" trusts every pod, and only Sonarr accepts a login passed in by the proxy.

## Rules

- **Never add a skip-auth route for `/initialize.json`** (Sonarr, Radarr, Prowlarr) **or `/`**
  (Bazarr) — it returns the API key. Gatus asks for it every minute and expects the redirect to
  Keycloak.
- **Open a path only after finding its key check in the app's source**, for the version we
  run, and testing it without a key: `401`, not `200`. An app without a key check of its own
  gets no open path at all.
- **Never switch off "API access token security check enabled" in changedetection** — its API
  is open without a login, so that one box hands it to everyone. `Changedetection API` in
  Gatus goes red on it.
- **Anchor every `--skip-auth-route` at both ends, and allow no `%`, `\` or segment that
  starts with a dot.** The proxy matches the path after decoding it once and refuses `..`
  and `//` itself; the pattern must hold without that help.
- **Keep `reverse_proxy = false`** — with it on, the proxy matches open paths on the
  client's own `X-Forwarded-Uri` header, and `/initialize.json` sent with
  `X-Forwarded-Uri: /api/v3/system/status` returns the key.
- **Keep `request_logging = false`** — the request log writes the full URL, and calendar and
  Newznab clients send the API key as `?apikey=`. It would end up in VictoriaLogs. Logins
  are still logged.
- **Never share a client or cookie secret between apps with different groups** — a session
  cookie only records "has `admin`", so one minted for app A would open app B.
- **Put settings in `oauth2-proxy.cfg`, not in `OAUTH2_PROXY_*` variables** — an unknown key
  in the file stops the start; an unknown variable is ignored in silence.
- **Always set `cookie_refresh`, below Keycloak's SSO idle timeout** — with none, a session is
  never checked again until its cookie expires, whatever happens to the role. Above the idle
  timeout (30m unless changed on the realm), each refresh fails and forces a login.
- **Always set `scope`** — with `allowed_groups` set, the default also asks for a `groups`
  scope, which this realm does not have.
- **Keep `ping_path` and `ready_path` under `/oauth2/`** — the defaults hide the app's `/ping`.
- **Keep `pass_basic_auth` and `pass_user_headers` off** — the *arr apps read an API key from
  the `Authorization` header.
- **A new in-cluster client of a proxied app needs a line in that app's
  `networkpolicy.yml`, and the in-cluster URL** — through the public hostname only the open
  paths work. Symptom of a missing line: a timeout, not a refusal.
- **One client, group and cookie secret for the four apps means one audience.** Whoever
  manages one manages all four; they already hold each other's API keys.
- **The release retries its install forever** — the pods cannot start until Keycloak answers,
  which on a cluster rebuild takes longer than a fixed number of retries.

## Create or rotate the secrets

**Suwayomi's client secret is generated**: rotate it as in `keycloak.md`, "Generated client
secrets". Open sessions survive that. The script below does not change it for `suwayomi`; it only
makes a new cookie secret there, which signs everyone out.

Makes a random client secret and cookie secret in memory and writes both sealed files.
Nothing is printed. From the repo root, for `servarr`; for another client change the three
arguments on the first line (client, namespace, folder of the proxy):

```bash
bash -euo pipefail -s -- servarr media kubernetes/apps/media/servarr-proxy/app <<'EOF'
client=$1 ns=$2 dir=$3
secret=$(openssl rand -hex 32)
cookie=$(openssl rand -base64 32 | tr '+/' '-_')
seal() { local out; out=$(kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml); printf '%s\n' "$out" > "$1"; }
seal "kubernetes/apps/keycloak/clients/app/$client-client-sealed.yml" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: $client-client-secret
  namespace: keycloak
  labels:
    operator.keycloak.org/kind: KeycloakOIDCClient
stringData:
  secret: $secret
YAML
seal "$dir/proxy-sealed.yml" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: $client-proxy-secret
  namespace: $ns
stringData:
  client-secret: $secret
  cookie-secret: $cookie
YAML
EOF
```

Rotating with this script signs everyone out. Commit both files together: they hold the same client secret.

## Add an app

1. Same people as an existing row: add a controller and service to that release, and the
   hostname to that client's `redirectUris`. Otherwise: a new release, client, group and
   secrets.
2. Point the app's `HTTPRoute` at the proxy service, port 4180.
3. Add its `networkpolicy.yml`, with clients taken from manifests and
   `hubble observe --to-namespace <ns> --to-port <port>`. Hubble keeps about half a minute,
   so follow it for an hour before trusting an absence.
4. Turn the app's own login off last, in the same PR.
5. Gatus checks: the public URL expects `302`, the in-cluster URL expects the app, and an
   open API path without a key expects `401` (changedetection: `403`). There a `200` means the app stopped checking
   its key, and a `302` means the open path is gone.

## Verify

```bash
kubectl -n media get pods -l app.kubernetes.io/name=servarr-proxy
curl -s -o /dev/null -w '%{http_code}\n' https://sonarr.<domain>/initialize.json   # 302, never 200
curl -s -o /dev/null -w '%{http_code}\n' https://sonarr.<domain>/api/v3/system/status   # 401: the app asks for its key
curl -s -o /dev/null -w '%{http_code}\n' https://changedetection.<domain>/settings   # 302, never 200: the page holds the API key
curl -s -o /dev/null -w '%{http_code}\n' https://changedetection.<domain>/api/v1/systeminfo   # 403
curl -s -o /dev/null -w '%{http_code}\n' https://suwayomi.<domain>/api/opds/v1.2   # 302
kubectl -n media get ciliumnetworkpolicies
```
