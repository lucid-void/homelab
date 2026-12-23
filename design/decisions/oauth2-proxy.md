# oauth2-proxy — Keycloak login for apps without OIDC

**Read before editing:** any `kubernetes/apps/*/*-proxy/` holding an `oauth2-proxy.cfg`, and `route.yml`,
`networkpolicy.yml` or the login settings of any app in the table below.

## Current state

An app that cannot do OIDC gets an oauth2-proxy between the Gateway and itself. The app's
own login is off, so three things together replace it, and none may be removed alone:

1. The `HTTPRoute` points at the proxy, never at the app.
2. The proxy lets in only holders of the client's `admin` role.
3. A `CiliumNetworkPolicy` on the app admits only the proxy, the app's real in-cluster
   clients, Gatus and the kubelet.

| Apps | Proxy release | Keycloak client | Group |
|---|---|---|---|
| Sonarr, Radarr, Prowlarr | `media/servarr-proxy` | `servarr` | `/servarr/admin` |
| changedetection | `changedetection/changedetection-proxy` | `changedetection` | `/changedetection/admin` |
| Suwayomi | `media/suwayomi-proxy` | `suwayomi` | `/suwayomi/admin` |

One proxy runs per hostname: oauth2-proxy picks its upstream by path, never by host. The
three `servarr` ones share a HelmRelease. Settings live in the `oauth2-proxy.cfg` of each
release and are the same apart from the client's name.

**Failure is closed.** Proxy down: that app answers 503 through the Gateway, while
in-cluster clients carry on. Keycloak down: no new logins, and open sessions end at their
next refresh, so within about 15 minutes. A proxy that starts while Keycloak is down
restarts until it answers.

## Why this shape

- **External auth at the Gateway** (the HTTPRoute `ExternalAuth` filter) — Cilium's code has
  it, its docs do not list it. It adds a filter to the listener every service shares, so a
  fault there reaches every app. Reconsider once Cilium documents it.
- **One proxy for all apps** — impossible for apps that each live at `/`, see above.
- **The app's own OIDC** — of these, only Radarr has it, and it admits one fixed user.
- **Keeping the app's own login on behind the proxy** — a second prompt. "Disabled for local
  addresses" trusts every pod, and only Sonarr accepts a login passed in by the proxy.

## Rules

- **Never add a skip-auth route for `/initialize.json`** (Sonarr, Radarr, Prowlarr) — it
  returns the API key. Gatus asks for it every minute and expects the redirect to Keycloak.
- **Never share a client or cookie secret between apps with different groups** — a session
  cookie only records "has `admin`", so one minted for app A would open app B.
- **Do not open changedetection's `/rss` or `/api/`, or Suwayomi's OPDS or API, without a
  login** — Suwayomi checks nothing itself. changedetection checks a token there, but it is
  readable on its own settings page and was public before the proxy: rotate it first.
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
  `networkpolicy.yml`, and the in-cluster URL** — through the public hostname it gets the
  login redirect. Symptom of a missing line: a timeout, not a refusal.

## Create or rotate the secrets

For each client: makes a random client secret and cookie secret in memory and writes both
sealed files. Nothing is printed. Run from the repo root with one `client namespace folder`
line per client; drop the lines you do not need, since a run replaces that client's secrets:

```bash
bash -euo pipefail -s -- \
  servarr         media           kubernetes/apps/media/servarr-proxy/app \
  changedetection changedetection kubernetes/apps/changedetection/changedetection-proxy/app \
  suwayomi        media           kubernetes/apps/media/suwayomi-proxy/app <<'EOF'
seal() { local out; out=$(mise exec -- kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml); printf '%s\n' "$out" > "$1"; }
while [ $# -gt 0 ]; do
client=$1 ns=$2 dir=$3; shift 3
secret=$(openssl rand -hex 32)
cookie=$(openssl rand -base64 32 | tr '+/' '-_')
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
done
EOF
```

Rotating signs everyone out. Commit both files together: they hold the same client secret.

## Add an app

1. Same people as an existing row: add a controller and service to that release, and the
   hostname to that client's `redirectUris`. Otherwise: a new release, client, group and
   secrets.
2. Point the app's `HTTPRoute` at the proxy service, port 4180.
3. Add its `networkpolicy.yml`, with clients taken from manifests and
   `hubble observe --to-namespace <ns> --to-port <port>`. Hubble keeps about half a minute,
   so follow it for an hour before trusting an absence.
4. Turn the app's own login off last, in the same PR.
5. Two Gatus checks: the public URL expects `302`, the in-cluster URL expects the app.

## Verify

```bash
mise exec -- kubectl -n media get pods -l app.kubernetes.io/name=servarr-proxy
curl -s -o /dev/null -w '%{http_code}\n' https://sonarr.<domain>/initialize.json   # 302, never 200
mise exec -- kubectl -n media get ciliumnetworkpolicies
```
