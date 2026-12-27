# OpenBao and External Secrets Operator

**Contents:** Current state · Bootstrap · No circular dependency · Sealed files · First login · Recovery keys · Script logins · Adding an entry by hand · Break-glass copies · Service tokens · Adding an app · Rollback · Rules · Residual risks · Verify

**Read before editing:** `kubernetes/apps/openbao/`, `kubernetes/apps/external-secrets/`, `kubernetes/apps/*/*/secrets/`, `kubernetes/apps/keycloak/clients/app/openbao.yml`

Restoring a snapshot: `design/runbook/recovery.md`, "Restore OpenBao from a snapshot".

## Current state

OpenBao stores secrets, and External Secrets Operator (ESO) copies them into Kubernetes
Secrets. Homebox's API-key pepper and a few service tokens come from it ("Service tokens").
Scripts on a workstation have their own areas and logins ("Script logins"). Everything else is
in Sealed Secrets.

**Getting an OpenBao backup back is unproven.** The owner accepted that risk, so a secret may
move here before a restore has worked. Keep the sealed copy of every moved secret until one
has: `design/runbook/recovery.md`, "Restore OpenBao from a snapshot".

```
openbao-unseal (SealedSecret) ──unseals──> OpenBao ──ESO──> Secret <namespace>/<name>-openbao ──> app
```

- **OpenBao**: three replicas, Raft on `openebs-hostpath`, static seal, so a restarted pod
  unseals itself. One replica may be lost; with two lost, reads stop but every Secret ESO
  already wrote stays.
- **ESO** uses its HashiCorp Vault provider, which ESO documents for OpenBao. Its native
  OpenBao provider is still alpha. ESO also generates some apps' database passwords,
  which are in neither OpenBao nor Sealed Secrets: `cnpg.md`, "Generated passwords".
- **Why OpenBao**: the ESO store. Infisical was rejected because its
  SSO needs a paid licence.
- **Login**: Keycloak client `openbao`, admin only. The default role is `admin`, so a
  login without a role has all rights; the small `shell` policy needs `role=shell`.
  Break-glass is the local user `breakglass`, accepted only from inside an OpenBao pod.
- **Listeners**: 8200 with TLS from a private cert-manager CA (ESO, Raft, backup) and 8300
  plain HTTP for the Gateway only. Cilium checks a backend certificate only against a CA in
  a ConfigMap, and cert-manager writes Secrets. WireGuard encrypts that hop between nodes.
- **Network policy** (`openbao/app/networkpolicy.yml`): 8300 only from the Gateway's
  `ingress` identity; 8200 only from the replicas, ESO, `openbao-backup` and the node (probes);
  8201 only between replicas. Everything else inbound is dropped.
- **Backup**: `openbao-backup`, daily 00:30, a Raft snapshot over the API → restic → Filen.

## Bootstrap

OpenBao configures itself once, on empty storage, from the `initialize` blocks in
`openbao/app/bootstrap-configmap.yml`, then revokes the root token. Nobody ever holds one.

- **Editing `init.hcl` changes nothing on a running cluster.** Make the same change live
  from an admin session, and keep the file equal, because a rebuild starts from it.
- **Never put `initialize` blocks in the main config.** Raft joining runs in the background
  while self-initialization runs at once, so every replica with the blocks and an empty disk
  starts its own one-node cluster (reproduced here). `select.sh` gives them to
  `openbao-0` only, and only when `allow-init` is `"true"`, its disk is empty and no other
  replica is in DNS.
- **`allow-init` in the same file is `"true"` only for the first start and a deliberate wipe
  or rebuild.** It is `"false"`. Turn it off in git right
  after each use. Pods start in order, so after a full stop
  `openbao-0` never sees its peers; with the flag on and its disk gone, it would start an
  empty cluster next to the real data, and the nightly backup would report success for it.
- **With the flag off, that `openbao-0` waits in `Init:0/1`** and says why in
  `kubectl logs -n openbao openbao-0 -c bootstrap-select`. `openbao-1` and `-2` then don't
  start either. Their data is safe: `design/runbook/recovery.md`, "OpenBao: openbao-0 lost
  its disk". Losing that disk while another replica runs needs nothing, it rejoins.
- **Changing the flag restarts nothing.** It is read from a mounted ConfigMap, not from the
  pod template, and a waiting `openbao-0` picks it up within about two minutes.
- **That guard needs the chart's `podManagementPolicy: OrderedReady`.** With `Parallel` the
  first start would see its peers and nobody would initialize.
- **A failed init request is permanent.** OpenBao marks the storage failed and refuses to
  unseal. With nothing stored yet and
  `allow-init` on: scale to 0, delete all three PVCs, scale back to 3.
- **Two requests may fail.** The Keycloak config, because writing it contacts Keycloak: "First
  login" step 3 repeats it. The fake `tools/test/demo`, because a new KV mount refuses writes
  for a moment: `access.sh apply` repeats it.

## No circular dependency

Never store in OpenBao anything that is needed to start or restore it. These stay in Sealed
Secrets: the unseal key, the break-glass password, the OIDC client secret, the shared restic
and rclone credentials, Flux's deploy keys and `cluster-secrets`. `telegram-secret` stays there
too: it is the way alerts reach the phone, and that must work while OpenBao is down or empty.

- OpenBao waits only for sealed-secrets, cert-manager and openebs. Its CA is private, so it
  needs no ACME, DNS or internet.
- Keycloak down: only the Keycloak login fails. Unsealing, ESO and break-glass still work.
- OpenBao or ESO down, or ESO removed: the Secrets already written stay (`creationPolicy:
  Orphan` and `deletionPolicy: Retain`).
- OpenBao or its value missing: the app's `*-secrets` Kustomization is not ready, and Flux holds
  back every change to that app until the ExternalSecret syncs. A running app stays as it is; a
  new one is not deployed. `telegram-bot` does not wait: only its news login comes from here, and
  it falls back to the sealed copy.
- Cluster rebuild: git has `allow-init` off, so `openbao-0` waits in `Init:0/1` until it is
  turned on. OpenBao then comes up configured but empty. Homebox and the apps under "Service
  tokens", except the bot, are not deployed until the snapshot is restored or the values are
  copied in again: "First login" step 4.

## Sealed files

Four files. Three Secrets live in `openbao`, one in `keycloak`.

| File | Secret | Key |
|---|---|---|
| `openbao/openbao/app/unseal-sealed.yml` | `openbao-unseal` | `unseal-1.key`: 64 hex characters (32 bytes) |
| `openbao/openbao/app/breakglass-sealed.yml` | `openbao-breakglass` | `password`: at most 72 bytes (bcrypt) |
| `openbao/openbao/app/oidc-sealed.yml` | `openbao-oidc` | `client-secret` |
| `keycloak/clients/app/openbao-client-sealed.yml` | `openbao-client-secret` | `secret`: the same value as `client-secret` |

No value may end in a newline. From the repo root, in bash:

```bash
d=$(mktemp -d /dev/shm/bao.XXXXXX)      # memory only
for f in unseal-1.key password client-secret; do openssl rand -hex 32 | tr -d '\n' > "$d/$f"; done
wc -c "$d"/*                            # 64 each

seal() { kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml; }
k() { kubectl create secret generic "$@" --dry-run=client -o yaml; }
app=kubernetes/apps/openbao/openbao/app
clients=kubernetes/apps/keycloak/clients/app

k openbao-unseal        -n openbao  --from-file="$d/unseal-1.key"         | seal > $app/unseal-sealed.yml
k openbao-breakglass    -n openbao  --from-file="$d/password"             | seal > $app/breakglass-sealed.yml
k openbao-oidc          -n openbao  --from-file="$d/client-secret"        | seal > $app/oidc-sealed.yml
k openbao-client-secret -n keycloak --from-file=secret="$d/client-secret" \
  | kubectl label --local -f - operator.keycloak.org/kind=KeycloakOIDCClient --dry-run=client -o yaml \
  | seal > $clients/openbao-client-sealed.yml
```

Copy `unseal-1.key` and `password` from `$d` into the off-rack password manager, then
`shred -u "$d"/* && rmdir "$d"`.

Changing `openbao-breakglass` or `openbao-oidc` later does not change OpenBao, which read
them once. Change the value in OpenBao as well.

## First login

The image has no shell. The CLI in the pod keeps its token in the pod until it restarts or
the token is revoked.

```bash
bao() { kubectl exec -i -n openbao openbao-0 -c openbao -- bao "$@"; }
kubectl exec -it -n openbao openbao-0 -c openbao -- \
  bao login -no-print -method=userpass username=breakglass
```

1. `bao operator raft list-peers`: three voters, one leader.
2. Create the recovery keys, next section.
3. `bao read auth/oidc/config`. "No value found" means Keycloak did not know the client yet
   during self-initialization. Repeat the request:
   ```bash
   bao write auth/oidc/config oidc_discovery_url="https://sso.<domain>/realms/homelab" \
     oidc_client_id=openbao oidc_client_secret=@/openbao/oidc/client-secret default_role=admin
   ```
4. Copy Homebox's pepper in without showing it. It must be the same value: a new one
   invalidates every Homebox API key.
   ```bash
   kubectl get secret -n homebox homebox-secret -o jsonpath='{.data.HBOX_AUTH_API_KEY_PEPPER}' \
     | base64 -d | bao kv put -mount=kv homebox/app HBOX_AUTH_API_KEY_PEPPER=-
   ```
   The service tokens go in with `access.sh app-secrets` ("Service tokens"), once the Keycloak
   login works.
5. `bao token revoke -self`.
   Then set `allow-init` to `"false"` in `bootstrap-configmap.yml` and merge that.
6. Log in at `https://openbao.<domain>` with method OIDC and the role left empty. "Missing
   auth_url" means the role in use does not allow the web page's redirect URI: `shell`, typed
   in the box or set as `default_role`, allows only `bao login` on a workstation.

Without the CLI, break-glass also works in a browser:
`kubectl port-forward -n openbao pod/openbao-0 8300`, then `http://localhost:8300/ui`,
method Username.

## Recovery keys

Self-initialization creates none. They are needed to make a new root token when both the
Keycloak login and break-glass are lost. They do not unseal anything; the static key does.

```bash
bao operator rotate-keys -init -target=recovery -key-shares=1 -key-threshold=1
```

It prints the key once. Store it off the rack, next to the unseal key.

## Script logins

| Path | Keys | Who reads it |
|---|---|---|
| `tools/shell/<service>` | any | login `shell`, which also writes it |
| `tools/bots/gitea` | `token` | login `bots`, read only |
| `tools/bots/keycloak` | `username`, `password` | login `bots`, read only |
| `tools/bots/litellm` | `api-key` | login `bots`, read only |
| `tools/bots/proxmox-ro` | `token-id`, `token-secret` | login `bots`, read only |
| `tools/test/demo` | `value`, a fake one | both, and both write it |
| `breakglass/<service>` | any | `admin` only |

- **`shell`**: OIDC role for the owner's shell, 1 hour, at most 8. Always name it:
  `bao login -method=oidc role=shell`.
- **A plain `bao login -method=oidc` gives admin rights**, and saves that token in
  `~/.vault-token`. That is the price of an empty role box on the login page, so every script
  and alias names its role.
- **`bots`**: AppRole for scripts, 15 minutes, at most 1 hour. Its secret ID is valid 90 days.
- Neither can list or delete, or reach `kv` or `breakglass`. Both also carry the built-in
  `default` policy, which fnox needs to revoke its token and look up the mount.
- `tools/bots/*` is written only with the admin login, in the browser.

`kubernetes/apps/openbao/openbao/access.sh` makes this part of `init.hcl` live. It reads the two
policies from that file; the mounts, roles and lifetimes are repeated in the script, so change
both. It logs in as `admin`, writes only what differs, and revokes its token at the end.

A machine without a browser needs the login port forwarded. Run this where the browser is, and
the script in that session:

```bash
ssh -L 8250:localhost:8250 <machine>
```

```bash
export BAO_ADDR=https://openbao.<domain>
kubernetes/apps/openbao/openbao/access.sh apply        # after a change to init.hcl
kubernetes/apps/openbao/openbao/access.sh bots-login   # new secret ID on this machine
```

- **`bots-login`** writes `role-id` and `secret-id` to `~/.config/openbao/bots`, tests them, then
  revokes every other secret ID of the role. So only one machine holds this login at a time.
- **Run `bots-login` again before the 90 days end**, and after a restore or rebuild. Nothing
  warns; the scripts then fail with `invalid role or secret ID`.
- **A write to `auth/oidc/config` replaces the whole config**, and the client secret cannot be
  read back. Send every field again. The script pipes the secret from `openbao-oidc`.
- **The auth mount's `max_lease_ttl` caps `secret_id_ttl`.** It is 32 days unless tuned, and
  the role still shows 90 days. Check `expiration_time` of the secret ID instead.
- **`shell` cannot use `fnox set` on one field of a deleted entry.** fnox then reads
  `tools/metadata/...`, which is refused. `bao kv put` works and needs no extra right.

## Adding an entry by hand

The value must not reach the shell history, the process list or the screen.

- **Browser**, for `tools/bots/*` and `breakglass/*`: log in with the role left empty, open the
  engine, "Create secret". The value field stays masked unless you press the eye.
- **Shell**, for `tools/shell/*`, in bash or zsh:
  ```bash
  export BAO_ADDR=https://openbao.<domain>
  export BAO_TOKEN=$(bao login -method=oidc -token-only role=shell)
  read -rs v                              # paste the value, press Enter; nothing shows
  printf %s "$v" | bao kv put -mount=tools shell/<service> <key>=-
  unset v
  bao token revoke -self; unset BAO_TOKEN
  ```
  `kv put` replaces all keys of the entry. Use `kv patch` to add or change one.

## Break-glass copies

An entry in `breakglass` is a second copy. The main copy is offline, because these accounts are
needed exactly when OpenBao or Keycloak is down. Change the offline copy first.

OpenBao's own unseal key, break-glass password and recovery key never go only into OpenBao:
nobody could open it to read them.

## Service tokens

| Entry in `kv` | Secret ESO writes | Sealed copy | A new value reaches the app |
|---|---|---|---|
| `ai/litellm` | `ai/litellm-providers-openbao` | `litellm-providers` | Reloader restarts LiteLLM |
| `degoog/degoog` | `degoog/degoog-openbao` | `degoog-secret` | Reloader restarts Degoog; everyone logs in to its settings again |
| `renovate/renovate` | `renovate/renovate-openbao` | `renovate-secret` | at its next hourly run |
| `media/minecraft` | `media/minecraft-openbao` | `minecraft-secret` | Reloader restarts the servers that run |
| `media/minecraft-proxy` | `media/velocity-openbao` | `velocity-secret`, one value under two keys | Reloader restarts the proxy and the servers that run; players drop |
| `media/romm` | `media/romm-igdb-openbao` | `romm-igdb-secret` | Reloader restarts RomM |
| `media/tdarr` | `media/tdarr-api-openbao`, `monitoring/tdarr-exporter-openbao` | `tdarr-api`, `tdarr-exporter-api` | Reloader restarts the node and the exporter; the node's running encode starts over |
| `monitoring/telegram-bot` | `monitoring/freshrss-api-openbao` | `freshrss-api-secret` | Reloader restarts the bot |
| `monitoring/unpoller` | `monitoring/unpoller-openbao` | `unpoller-credentials` | Reloader restarts UnPoller |

**Change a token:**

1. Issue the new one at its source.
2. In the browser: `kv`, the entry, "Create new version". Keep the other keys.
3. ESO copies it within an hour, and the app follows as in the table. Revoke the old one after that.
4. Seal the new value into the sealed copy too. A rebuild without a snapshot starts from it.

**`access.sh app-secrets`** copies every sealed copy in the table into OpenBao and makes the
`external-secrets` policy live. It prints `copied`, `same` or `DIFFERENT` per key, never a value.
An entry with a value that differs is left alone and the script fails. After a token change that
means step 4 is still open.

**Not moved, on purpose:**

- `telegram-secret`: see "No circular dependency".
- `gitea-runner-secret` and `gitea-runner-nix-secret`: a registration token is used once per
  runner, which then keeps its own credential on its PVC. The pods mount the Secret at every
  start, so moving it would only add a way for the PR checks to stop.
- `keycloak-smtp` and everything else Keycloak and its realm need: people log in to OpenBao
  through Keycloak, so Keycloak must not wait for OpenBao.
- `gotify-secret` of the backup jobs: they report failures, like `telegram-secret`. Most copies
  are not sealed at all: the `gotify-bootstrap` Job creates them.
- Keys that encrypt data or sign sessions (LiteLLM's `litellm-secret`, the `SECRET_KEY` kind):
  until an OpenBao restore has worked. Losing such a key loses the data.
- `kavita-admin-secret`: it creates the first admin. Kavita keeps its own copy after that, so a
  new value in OpenBao would not change the password and would break the bootstrap Job's login.
- OIDC client secrets: Keycloak must not wait for OpenBao. They are generated in the cluster or
  stay sealed: `keycloak.md`, "Generated client secrets".

## Adding an app

Only for a secret that is not in the list under "No circular dependency".

1. Add a line to `app_secrets` in `access.sh`, with the path `<namespace>/<app>` and the same keys.
   Two Secrets with one value share one entry.
2. Allow the namespace: `conditions` in `external-secrets/store/clustersecretstore.yml`.
3. Add an `ExternalSecret` with a **new** target name, in its own Kustomization with
   `wait: true` and `healthCheckExprs` that the app depends on. Copy RomM's, with
   `creationPolicy: Orphan`. Without the expression the app does not wait (`flux.md`, "Rules").
4. Point the app at the new Secret with `patches` in its `ks.yml`, not in the app's own files.
   At a merge Flux may apply the new files before the new `dependsOn`; a patch arrives together
   with it. In a list, put a `test` in front of the `replace`, as RomM does.
5. Check that the app restarts on a change: `reloader.stakater.com/auto: "true"`, unless it is a
   CronJob.
6. **Put the value in OpenBao before the merge:** run `access.sh app-secrets` from the pull
   request's branch.
7. Keep the SealedSecret until an OpenBao restore has worked.

**The `external-secrets` policy reads all of `kv/data/*`.** Paths per app would protect nothing:
every namespace shares the one store and its login, and ESO can already read each Secret in the
cluster. They would only add a live policy change to every move. So `kv` holds only
values meant for a Kubernetes Secret. Script tokens and break-glass accounts have their own mounts,
which ESO cannot read.

## Rollback

One app: revert its commit. It returns to the sealed copy, so check first that the copy still
holds the current value. The `*-openbao` Secret stays; delete it by hand.

All of it:

1. Do that for every app under "Service tokens". Homebox: in `kubernetes/apps/homebox/homebox/ks.yml`, remove the `patches` block and the
   `homebox-secrets` line under `dependsOn`. It returns to `homebox-secret`, which the
   SealedSecret still maintains with the same value.
2. Once Homebox runs on that, remove the `homebox-secrets` Kustomization. Its ExternalSecret
   has to go while ESO still runs, because ESO clears its finalizer. The Secret
   `homebox-openbao` stays; nothing in git manages it any more, so delete it by hand.
3. Then remove `kubernetes/apps/external-secrets/external-secrets/store/` with its
   Kustomization and `kubernetes/apps/openbao/`, the
   Keycloak client and its `entitlements.conf` block, and the monitoring entries. Keep ESO
   itself: `postgres-cluster` depends on it.
4. The `openbao` namespace and its PVCs stay on purpose (`prune: disabled`). Delete them by
   hand when nothing in them is needed; deleting the PVCs deletes the data.

## Rules

- **Name ExternalSecret files `externalsecrets.yml`.** `externalsecret.yml` matches the
  `*secret.yml` gitignore pattern and is left out of the commit without a warning.
- **Two controllers never own one Secret.** An ExternalSecret gets its own target name; it
  must not write to a name a SealedSecret manages.
- **Always `creationPolicy: Orphan`, never `Owner` (the default).** `Owner` ties the Secret to
  the ExternalSecret: a revert, a prune or an ESO uninstall deletes the Secret the app runs
  on, and `deletionPolicy: Retain` does not stop that. The price: a
  Secret deleted by hand returns at the next refresh, not at once (with `refreshPolicy:
  OnChange` not at all), and an unused one has to be cleaned up by hand.
- **A new client of OpenBao needs a rule in `networkpolicy.yml`**, or it times out. That
  includes a renamed ESO release or backup job: both are matched by `app.kubernetes.io/name`.
- **Use the `-distroless` image.** The Alpine and UBI variants carried Critical CVEs, which
  fail the image-scan gate. It has no shell, so the HelmRelease replaces the chart's
  `/bin/sh` start command.
- **Scan ESO's image by hand when bumping its chart.** The CI image gate reads images from
  the diff, and ESO's is a chart default that never appears there.
- **Change the unseal key with `previous_key_id`/`previous_key`, never by replacing it.** Add
  `unseal-2`, keep `unseal-1` as the previous key until every pod has restarted. Untested here. Keep every old key as long
  as snapshots made with it exist (12 months), or those cannot be restored.
- **Snapshots need `/tmp` writable.** With a read-only root and no `tmp` volume a restore
  fails halfway through the procedure, not at deploy time.

## Residual risks

- **Anyone with the Sealed Secrets key and OpenBao's data can read everything.** The unseal
  key is in public git, encrypted only with that key; the data is in the Raft volumes and in
  the Filen snapshots. The gain over Sealed Secrets is access control, an audit log and
  rotation without a commit, not protection from the loss of that key.
- **ESO can read and write every Secret in the cluster** (the chart's ClusterRole). Limiting
  it to namespaces means one ESO per namespace.
- **The shared restic and rclone credentials are now in one more namespace**, `openbao`.
- **The bots' login is a file on a workstation.** Whoever reads it can read `tools/bots/*` until
  the secret ID ends or is replaced.
- **`admin` is all-powerful**, and both the Keycloak login and break-glass get it.
- **Node-level access bypasses the network policy**: Cilium always admits a pod's own node, so
  a host-network pod there can reach 8300.
- **Cluster admins can read any value** through the Secrets ESO writes or `kubectl exec`.

## Verify

```bash
kubectl get pods -n openbao -o wide
kubectl get clustersecretstore openbao
kubectl get externalsecret -A
curl -s https://openbao.<domain>/v1/sys/health
```
