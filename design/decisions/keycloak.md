# Keycloak

**Read before editing:** `kubernetes/apps/keycloak/`

**Contents** — read this list, then only the section you need:

- Current state
- Client provisioning
- Per-service entitlement
- Generated client secrets
- Role claims — how `admin` reaches an app
- Account re-linking — the cost of changing IdP
- Realm mail
- Rules
- Other gotchas
- Verify

## Current state

Keycloak at `sso.<domain>` is the identity provider for every application on SSO.

Deployed by the **official Keycloak Operator**, installed from
`github.com/keycloak/keycloak-k8s-resources` at a pinned tag, filtered to
`/kubernetes` — the same GitRepository pattern as the Gateway API CRD bundle.

Considered and rejected: the Bitnami chart (images moved to `bitnamilegacy` and
the hardened Bitnami catalogue does not publish Keycloak, so it does not resolve); a community chart
such as codecentric keycloakx (a third-party dependency for the component that gates
all authentication — the same bet that just failed with Bitnami); `bjw-s/app-template`
with the upstream image (cheaper, but hands every Keycloak sharp edge to us by hand:
probes, hostname semantics, proxy headers, upgrade-time schema migration).

**Namespace is `keycloak`, not `auth`.** The upstream kustomization hardcodes
`namespace: keycloak` and runs a `NamespaceTransformer` with
`setRoleBindingSubjects: allServiceAccounts`. Installing there means nothing is
rewritten and the operator's RBAC subjects resolve. The operator's Flux Kustomization
must therefore **not** set `targetNamespace`.

**Database** is a `keycloak` `Database` CR on the shared CNPG cluster, owned by a
`keycloak` managed role, and in the `postgres-backup-databases` list. The role's password is
generated in the cluster as `keycloak-role-password` (`design/decisions/cnpg.md`, "Generated
passwords"), and Reflector mirrors it into `keycloak`. Keycloak crash-loops with
`FATAL: password authentication failed` if the managed role loses its race with the
`Database` CR; see `design/decisions/cnpg.md`.

**The operator restarts Keycloak when that Secret's content changes.** It checks every Secret
the pod reads about once a minute, so Keycloak needs no Reloader annotation. Logins, refreshes
and the admin console are off for about 35 seconds per restart. In the minute before it, the
database already refuses new connections, so logins can fail when Keycloak is busy. Sessions
are in the database and survive: people stay logged in, and refresh tokens keep working.

**Hostname `sso.<domain>` is product-neutral on purpose.** It lands in the callback
URI of every application, so a product-named host would have to be rewritten again the
next time the IdP changes.

**Realm** `homelab` comes from a `KeycloakRealmImport` CR. Pure GitOps, no Job and no
second OpenTofu provider lockfile to keep in sync.

**Clients** are `KeycloakOIDCClient` CRs under `kubernetes/apps/keycloak/clients/`, one
per application, each paired with a sealed client secret that git owns. OpenTofu was
considered and rejected: it would have meant a second Terraform apply-by-hand loop for
something the operator already models.

## Client provisioning

**It depends on an EXPERIMENTAL server feature.** `KeycloakOIDCClient` cannot reconcile
unless `client-admin-api:v2` is in `Keycloak.spec.features.enabled`, and Keycloak's own
feature registry types `CLIENT_ADMIN_API_V2` as EXPERIMENTAL — a tier *below* PREVIEW,
changeable or removable with no deprecation cycle. Since a Renovate bump of
`keycloak-k8s-resources` is a Keycloak upgrade here, treat every such bump as able to
break client reconciliation. Logins would survive a break: clients live in the realm
database as ordinary rows, and the CRs only converge them.

**The operator authenticates to itself.** Client reconciliation needs a
`<cr-name>-admin` Secret (so `keycloak-admin`) holding `client-id` and `client-secret`,
used for a client-credentials grant against the **master** realm. Ours is a
`keycloak-operator` service account client scoped to `manage-clients`, `view-clients`,
`query-clients` and `view-realm` on the `homelab-realm` client — not a realm admin.

**That client needs the `kc-admin-api` client scope as a Default scope** (master realm →
Clients → `keycloak-operator` → Client scopes → Add client scope), granted by hand, once.
Since Keycloak 26.8.2 (CVE-2026-19688) the Admin REST API rejects any token that lacks
both this scope and the admin-API audience it adds. The upgrade assigns it only to
`admin-cli` and `security-admin-console`. Without it, every admin call returns **401**
even with a fresh token, the entitlements Job crashes before it can report to Gotify,
and operator client reconciliation stops; logins are unaffected. A master-realm token
carrying this scope still works against `/admin/realms/homelab`. The scope must be
Default, not Optional: neither the operator nor the Job requests scopes.

**There is no `clientId` field on the CRD.** It defines none and sets no
`x-kubernetes-preserve-unknown-fields`, so the apiserver silently prunes one if you
write it: the manifest looks like it names the client and does nothing. The client id
is `metadata.name`.

`KeycloakOIDCClient` is `v2alpha1` and exposes no protocol mappers and no client
attributes. `client.roles` takes bare strings only — no descriptions, no composites.

**Post-logout redirects ride on `redirectUris`.** With no attributes there is no
"Valid post logout redirect URIs" field, so it stays at Keycloak's default `+`, which
copies `redirectUris`. An app whose sign-out sends `post_logout_redirect_uri` somewhere
other than its callback (Gitea sends its root `/`) fails with **Invalid redirect uri**
until that exact URL is listed in `redirectUris` too.

**The `keycloak-entitlements` Job owns everything the CRD cannot express**
(`kubernetes/apps/keycloak/entitlements/`): role mappers, groups, group→role mappings and
browser-flow gates, all from `entitlements.conf`. It re-runs about hourly, repairs drift
and reports every change to Gotify. OpenTofu's Keycloak provider was rejected for the same
reason as for clients: a second apply-by-hand loop would not repair drift on its own.

**Group membership is deliberately not in git.** The Keycloak group is where a person's
access is set. The Job only adds `initialMembers` to a group it has just created, so
removing someone in the console sticks, and a realm rebuild restores the structure but not
who belonged where.

**The Job needs two roles granted by hand, once** (on top of the `kc-admin-api` scope
above). It authenticates as the
`keycloak-operator` service account, whose `manage-clients` covers mappers. Groups need
`manage-users` and gates need `manage-realm`, both on the `homelab-realm` client: master
realm → Clients → `keycloak-operator` → Service accounts roles → Assign role → filter by
clients. Until then those parts log `blocked` and are skipped without failing the Job, and
a new gate is never bound if its groups could not be created first. Nothing in-cluster can
make this grant: `keycloak-initial-admin` holds `temp-admin`, which does not exist.

## Per-service entitlement

A realm user can otherwise log in to every client. Access is gated per service by a
**base role** that grants login, plus optional roles that grant privilege. Every group
for a client carries the base role, admin groups included — `KeycloakOIDCClient.roles`
takes bare strings, so composite roles are not expressible and the group carries both.

| Client | Base role (the gate) | Additional |
|---|---|---|
| gitea, immich, freshrss, kavita, romm, proxmox, flux | `user` | `admin` |
| grafana | `viewer` | `editor`, `admin` |
| reactive-resume | `user` | — |
| changedetection, crosswatch, openbao, paperless, servarr, suwayomi (admin-only) | `admin` | — |
| litellm (admin-only) | `proxy_admin` | — |

Groups mirror it: `/<service>/user`, `/<service>/admin` (and `/grafana/editor`), except
that CrossWatch, LiteLLM, OpenBao and `servarr` (Sonarr, Radarr, Prowlarr and Bazarr, one client
for all four) only have `/crosswatch/admin`, `/litellm/admin`, `/openbao/admin` and
`/servarr/admin`, changedetection and Suwayomi only `/changedetection/admin` and
`/suwayomi/admin`, and
Reactive Resume only has `/reactive-resume/user`. `/paperless/user` still exists, but its members
are refused at login. Parent groups hold no roles, with one leftover: `/jellyfin` carries
`user`. Children inherit from parents, not siblings.

**Keycloak has no "only users with a role may use this client" setting.** Enforcement is
a per-client browser-flow override, `browser-<service>`, ending in a CONDITIONAL
sub-flow of *Condition - user role* (`<client>.<base role>`, **negate on**) followed by
*Deny access*.

**The flow cannot be a plain copy of `browser` with the gate appended.** Keycloak
ignores every ALTERNATIVE execution that shares a level with a REQUIRED one — the gate
counts as REQUIRED, so appending it silently disables `auth-cookie`,
`identity-provider-redirector` and `forms`, and **nobody can authenticate at all**. The
server says so in the log and the user only sees "Invalid username or password":

```
REQUIRED and ALTERNATIVE elements at same level! Those alternative
executions will be ignored: [auth-cookie, identity-provider-redirector, ...]
```

So each flow nests the realm browser flow's executions inside a REQUIRED
`<service>-authenticate` sub-flow, leaving the gate as its only sibling:

```
browser-<svc>
├── <svc>-authenticate            REQUIRED
│   ├── auth-cookie                   ALTERNATIVE
│   ├── identity-provider-redirector  ALTERNATIVE
│   ├── <svc>-organization            ALTERNATIVE  → conditional org sub-flow
│   └── <svc>-forms                   ALTERNATIVE  → username-password + conditional 2FA
└── <svc>-gate                    CONDITIONAL
    ├── conditional-user-role         REQUIRED   (condUserRole=<svc>.<base>, negate=true)
    └── deny-access-authenticator     REQUIRED
```

**The gate belongs at the top level, not inside `forms`.** A user holding an SSO cookie
from another client never reaches `forms`, so a gate placed there is bypassed by exactly
the case it exists to stop. Verified: with a live session and the role removed, the
gated client still answers *Access denied*.

**The gate must sort after authentication, so every level gets an explicit priority.** A
PUT that omits `priority` resets it to 0, and raising or lowering a step does not separate
a tie. Nine of the ten hand-built flows ended with every priority at 0 and were ordered by
whatever row order Postgres returned; one flow's gate row sat before its
authenticate row. A gate that runs first has no user to check, so expect it to be skipped
rather than to deny. The Job sets 10, 20, 30… and assigns them from the last sibling back,
so the order is right at every intermediate state. Ordering within a CONDITIONAL sub-flow
is cosmetic: Keycloak evaluates its conditions before its actions regardless of position.

`kcadm.sh` cannot be used for any of this from inside the pod: the image has no
`curl`, `awk`, `jq` or `python3`, and `kcadm get --fields` silently omits nested objects
such as `authenticationFlowBindingOverrides`, which reads as "the change did not apply".
Drive the admin REST API over `https://sso.<domain>` instead, and re-read with a
full GET. Clearing a flow override needs a full client PUT with the field set to
`{"browser": "", "direct_grant": ""}` — sending `{}` is treated as no change.

## Generated client secrets

A client secret is either sealed in git, as `keycloak/<app>-client-secret` with a second sealed
copy for the app, or generated in the cluster. The client's `secretRef` shows which:
`<app>-client-secret` is sealed, `<app>-oidc-client` is generated. The operator hands it to
Keycloak.

`kubernetes/apps/keycloak/client-secrets/` (Kustomization `keycloak-client-secrets`) holds one
`Password` generator, `oidc-client`, and one ExternalSecret per client. The settings and what
makes a new value are the same as for database passwords: `cnpg.md`, "Generated passwords".

```
ExternalSecret ──> Secret keycloak/<app>-oidc-client ──> Keycloak operator writes it into the client
                                                    └──> Reflector copy in the app's namespace ──> Reloader restarts the app
```

**Rotate:** change the client's `homelab/rotated` annotation in `externalsecrets.yml` and merge.
The app has the new value within seconds. The operator only looks every 60 seconds, so logins
fail for up to a minute, on the callback page. An open session that refreshes in that minute fails
the same way, and works again after it. A changed `secretRef` is taken at once.
`KeycloakClientHasErrors` fires when the operator cannot write a client for 10 minutes.

- **`keycloak-clients` does not wait for `keycloak-client-secrets`.** Without the Secret, only
  that client reports `HasErrors` and keeps its old value in Keycloak; the operator tries again
  by itself. The app does wait, so both sides stay on the old value while ESO is down.
- **After restoring an older Keycloak database, rotate every generated secret.** The database
  holds an old value, and the operator only writes when the hash in the client's status changes.
- **A deleted Secret does not come back.** Rotate to repair it.
- **Paperless and Immich read the secret inside a JSON block**, so their whole block is a template
  in `externalsecrets.yml`. Any change to that block, or to the domain, also makes a new secret.
- **A generated value replaces only the client secret.** The app's sealed Secret still gives the
  client ID, cookie secret or crypto key. In a pod, `env` wins over the same name from `envFrom`.

**Move another client here:**

1. Copy the ExternalSecret. Change the names, the annotation date and the Reflector namespaces.
   Keep the `operator.keycloak.org/kind` label. An app that needs the value inside a JSON or YAML
   block, or under another name, gets an extra key under `template.data`.
2. Point the client's `secretRef` at `<app>-oidc-client`.
3. In the app's `ks.yml`, add `dependsOn: keycloak-client-secrets` and point the app at the copy
   with `patches`, as Suwayomi's does. Only the client secret moves: a cookie secret, crypto key
   or `AUTH_SECRET` in the same sealed file stays where it is.
4. Check that Reloader restarts the app on the new Secret, and that the app takes the value at
   every start. An app that keeps it in its own settings cannot move.
5. Keep both sealed copies until the app has run on the new Secret for a while, then delete
   them. From then on the move can only be reverted together with that deletion.

**The old sealed copies are deleted**, on Keycloak's side for every generated client. On the
app's side an unused copy is still in the sealed Secret of LiteLLM, Kavita, RomM, Paperless,
Reactive Resume and the oauth2-proxies (servarr, suwayomi, changedetection): Reloader restarts
those apps on any change to it. It is no way back, because Keycloak has another value. Delete the
line when the file changes for another reason. Paperless' `paperless-oidc-secret` holds nothing
else, so there the `envFrom` entry and the file go together.

**These stay sealed:** `openbao` (it keeps its own copy, see `openbao.md`), `keycloak-admin` (made
by hand in the master realm, and without it the operator can write no client at all), and
`proxmox`, `jellyfin` and `crosswatch` (typed in by hand on the other side). `flux` is still
sealed: Flux does not see a change in the mirrored copy (`flux.md`, "Rules").

## Role claims — how `admin` reaches an app

Keycloak's default `client roles` mapper only writes `resource_access` to the access
token, which these apps do not read for roles. So each app that applies a role gets a flat,
multivalued `<client>_roles` claim in the ID token, access token and userinfo.
`usermodel.clientRoleMapping.clientId` must be set on the mapper: unset, it emits every
client's roles into one list, and `admin` on one app reads as `admin` on all of them.

| App | Reads the claim through | Without the claim at login |
|---|---|---|
| Gitea | `groupClaimName`, `adminGroup` in `gitea/ks.yml` | Not checked |
| Grafana | `role_attribute_path`, strict | Login refused |
| Immich | `roleClaim` in the `immich-oidc-client` template | Role left as it is |
| Jellyfin | SSO plugin `RoleClaim`, `AdminRoles` | See `jellyfin.md` |
| Kavita | `syncUserSettings`, `rolesClaim` (`design/decisions/media-stack.md`) | New account refused; existing account loses its roles |
| Paperless | `PAPERLESS_SOCIAL_ACCOUNT_SYNC_GROUPS_CLAIM`, `..._SYNC_SUPERUSER_GROUP` | **Superuser removed** |
| LiteLLM | `GENERIC_USER_ROLE_ATTRIBUTE` (value must be a LiteLLM role name) | Created as `internal_user_viewer` |
| RomM | `OIDC_CLAIM_ROLES`, `OIDC_ROLE_ADMIN`, `OIDC_ROLE_VIEWER` | Role left as it is |
| Sonarr, Radarr, Prowlarr, Bazarr | `oidc_groups_claim`, `allowed_groups` in `oauth2-proxy.cfg` (`oauth2-proxy.md`) | Login refused |
| changedetection, Suwayomi | same, one client each | Login refused |
| Proxmox | `--groups-claim` on the realm, set by hand (`design/runbook/operations.md`) | Not checked |
| Flux Web UI | impersonation CEL on `flux_roles` (`design/decisions/flux.md`) | Login refused |

**Roles apply at the next login, not immediately.** Removing someone from a group does not
end a session they already hold in an app.

**FreshRSS has no way to read a role.** `is_admin` is per-user in
`data/users/<name>/config.php`, and neither its OIDC support nor its CLI sets it, so it is
changed in the FreshRSS UI. CrossWatch and Reactive Resume have no role of their own: the
gate is the whole model.

**`sso-audit` checks that all this still holds**
(`kubernetes/apps/postgres/sso-audit/`). Daily, read-only and from the replica, it reports
to Gotify any client with no gate, a gate that does not sort after authentication or checks
the wrong role, a missing mapper, and any SSO account whose admin status differs from
Keycloak in Gitea, Immich, Paperless or RomM. It reads Keycloak's tables as the
`postgres` superuser because that needs no Keycloak admin credential; those tables are not
a stable interface, so a query failing after an upgrade is reported as a failed audit.
Grafana, Jellyfin, Proxmox and FreshRSS accounts are not compared.

## Account re-linking — the cost of changing IdP

**Every application keys its SSO link on the `sub` claim, and `sub` changes when the
IdP changes.** Brokering another IdP in front of Keycloak does not avoid this, since
applications see Keycloak's own `sub`.

The symptom differs per app and none of them say "the subject changed":

| App | Where the subject is stored | Symptom when stale |
|---|---|---|
| Gitea | `external_login_user.external_id` (+ `user.login_name`) | offers to link a new account |
| Immich | `user.oauthId` | "OAuth authentication failed" |
| Paperless | `socialaccount_socialaccount.uid`, with `provider` = the allauth `provider_id` | offers to link |
| Kavita | `AspNetUsers.OidcId` (SQLite on the config PVC) | "Email already in use" |
| Grafana | `user_auth.auth_id` (SQLite) | "user sync failed … user not found" |
| RomM | `users.oidc_issuer` + `oidc_sub`, which start empty and link on the `email` claim | none while unlinked |

Rewriting that one value per app is the whole fix. Two traps:

- **Gitea and Kavita cannot be relinked through their UIs.** A Gitea user created by
  OAuth has `login_type=6` and no password, so the link page has nothing to
  authenticate against; Kavita refuses edits on OIDC-managed users outright ("Users
  managed by OIDC cannot be edited"). Both need the row rewritten directly. Kavita's
  `kavita.db` is in rollback-journal mode, not WAL, so scale the deployment to 0 first.
- **Grafana will not fall back to email.** `oauth_allow_insecure_email_lookup` defaults
  false, so a pre-existing user with the same email collides rather than linking.

RomM is the one app that links cleanly, because an account with no stored subject links on
its email. Its `users.role` follows `romm_roles`; `permission_group_id` is still managed in
RomM.

## Realm mail

Realm mail goes through the Proton Bridge over a socat sidecar on `127.0.0.1:1025`,
because the bridge certificate's only SAN is `IP:127.0.0.1`
(`design/decisions/protonmail-bridge.md`). SMTP credentials reach the realm through
`KeycloakRealmImport.spec.placeholders`, which resolve `${SMTP_USERNAME}` /
`${SMTP_PASSWORD}` from a Secret.

**The `from:` address must be one Proton owns.** Proton rejects anything else at DATA,
not at MAIL FROM, with `554 5.0.0 Error: The sender or recipient address is not valid`
— so an SMTP connection test can pass while every real mail silently fails. Adding
`<domain>` as a Proton custom domain would allow a service address here.

Keycloak trusts the bridge certificate through a truststore backed by
`keycloak/protonmail-bridge-cert`, which Reflector mirrors from
`paperless/protonmail-bridge-cert`. **The four Reflector annotations live in that
SealedSecret's `spec.template.metadata.annotations`, never applied by hand.** The
source Secret is owned by a SealedSecret, so every re-unseal re-templates it from that
block: an annotation added with `kubectl annotate` survives only until the
sealed-secrets controller next restarts. When it goes, Reflector logs *"Source ... no
longer permits the auto reflection"*, deletes the mirror, and the next `keycloak-0`
hangs at `Init:0/1` on `MountVolume.SetUp failed ... secret "protonmail-bridge-cert"
not found` — forever, with no logs and no crash loop, because a missing volume never
starts a container. The running pod does not notice; the breakage only surfaces at the
next restart, which can be days later.

## Rules

- **Never generate a client secret with `openssl rand -base64`** — use
  `openssl rand -hex 32`. Base64 emits `+`, which decodes as a SPACE in the
  form-encoded client-credentials body, and Keycloak answers `401
  invalid_client_credentials` while the stored secret matches byte-for-byte.
- **Label every client Secret `operator.keycloak.org/kind: KeycloakOIDCClient`**, in the
  SealedSecret's `spec.template.metadata.labels` or the ExternalSecret's
  `target.template.metadata.labels`. Since operator 26.8 an unlabelled Secret
  fails reconciliation with `Secret ... not found with ... label`. Logins keep working and
  `keycloak-clients` runs `wait: false`, so nothing reports it: all eleven clients failed
  for 11 days after the bump in #263, and role and secret changes silently did nothing.
- **Never write `spec.client.clientId`** — the field does not exist and is pruned in
  silence. `metadata.name` is the client id.
- **Never trust `validate-manifests.sh` on a `KeycloakOIDCClient`** — kubeconform has no
  schema for it and exits 0 for any content, including fields that will be pruned.
  Check the live object instead.
- **Never add an ordinary container to `Keycloak.spec.unsupported.podTemplate`** — the
  operator applies that template to the realm-import Job too, where a sidecar that never
  exits wedges the Job at 1/2 forever. Use a native sidecar (`initContainers` with
  `restartPolicy: Always`).
- **Never set `hostname.hostname` to a bare host** — it takes the full URL. TLS
  terminates at the Gateway, so without the scheme Keycloak advertises `http://` in its
  discovery document and every `redirect_uri` breaks.
- **After a fix for a Keycloak that cannot start, delete `keycloak-0` once** — a StatefulSet
  waits for a broken pod to become Ready before it replaces it, so a good commit or a revert
  is applied and nothing changes: `kubectl delete pod keycloak-0 -n keycloak`.
- **Do not restart Keycloak while `keycloak-entitlements` runs** — its retries are used up
  within a minute and it fails without a Gotify message of its own. The next run, after the
  failed Job's one-hour TTL, repairs it.
- **Treat a `keycloak-k8s-resources` bump as a server upgrade** — the `Keycloak` CR
  carries no image field, so the operator deploys the server version it ships with and
  the rollout migrates the database schema. A `packageRules` entry labels these for
  manual review at every update type.
- **Do not record the deployed Keycloak version anywhere in `design/`.**

## Other gotchas

- **The realm import is one-shot.** The CRD has no `strategy` field: it creates the
  realm when absent and does not correct drift on an existing one. Realm-level settings
  are effectively frozen once a user exists, because rebuilding the realm means deleting
  it.
- **Health probes are on management port 9000**, not 8080. Matters when hand-debugging.
- **`db-url-properties: "?sslmode=disable"`** matches the cluster convention of
  cleartext Postgres on the internal VLAN. Without it the JDBC driver defaults to
  `sslmode=prefer` and negotiates TLS it does not verify.
- **The Service is `keycloak-service`** (`<cr-name>-service`) — that is what the
  HTTPRoute targets.
- **The initial admin is generated** into `keycloak-initial-admin` on first boot against
  an empty database; it is not in git. That account (`temp-admin`) has since been replaced
  by `admin`, so the Secret no longer logs in to anything. `spec.bootstrapAdmin` could
  point at a SealedSecret if a known-in-advance recovery credential is wanted.
- **Locked out of the master realm?** `design/runbook/recovery.md`, "Keycloak break-glass":
  stop Keycloak, run `kc.sh bootstrap-admin user` against the same database for a
  temporary admin, repair `admin`, then delete the temporary one.
- The operator's default requests/limits (1700Mi/2Gi per instance) are overridden. Note
  that there is no metrics-server; size from cAdvisor history in VictoriaMetrics.

## Verify

```bash
kubectl get keycloaks,keycloakrealmimports,keycloakoidcclients -n keycloak
kubectl get keycloakoidcclient -n keycloak \
  -o custom-columns='NAME:.metadata.name,ERRORS:.status.conditions[?(@.type=="HasErrors")].status'
kubectl get keycloak keycloak -n keycloak -o jsonpath='{.spec.features.enabled}'
curl -s https://sso.<domain>/realms/homelab/.well-known/openid-configuration | head -c 200
```
