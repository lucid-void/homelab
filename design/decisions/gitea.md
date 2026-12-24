# Gitea

**Contents:** Current state · Rules · Verify

**Read before editing:** `kubernetes/apps/gitea/`

## Current state

Official `gitea-charts/gitea` chart from `https://dl.gitea.com/charts/`. The image tag
is pinned explicitly in the HelmRelease values (`image.tag`) — the chart defaults it to
its own appVersion and the chart line lags the image line — and Renovate tracks that pin
as `docker.gitea.com/gitea` (custom manager in `.github/renovate.json`) grouped with the
restore drill's pin, so production and the drill always move to the same version in one
PR: an older drill image cannot read the restored database, and a newer one does not
verify what production actually runs. External CNPG Postgres —
`postgresql.enabled: false`, `postgresql-ha.enabled: false`. The chart creates a
**Deployment**, not a StatefulSet. HTTP service name is `{release-name}-http` (`gitea-http`) on port `3000` —
HTTPRoute `backendRef` must use `gitea-http`.

**Database password.** One source: the `password` key of `gitea-role-secret`, which
Reflector copies from `postgres` into `gitea`. `gitea.additionalConfigFromEnvs` passes it
as `GITEA__DATABASE__PASSWD` (a `secretKeyRef`) to the `init-app-ini` init container
only, which writes it into `/data/gitea/conf/app.ini` at every pod start. The main
container has no password in its env; it reads `app.ini`. `gitea-backup` takes its
`PGPASSWORD` from the same Secret. When the Secret changes, Reloader restarts Gitea
(`secret.reloader.stakater.com/reload` on the Deployment, through
`deployment.annotations`). The annotation names that one Secret on purpose: `auto` would
also restart Gitea for the chart's own config Secrets, which Helm already rolls out.

**SSH.** `git@gitea.<domain>:...` works via a `TCPRoute` at
`kubernetes/apps/gitea/gitea/app/tcproute.yml`, attaching the shared Gateway's `ssh`
TCP:22 listener to the `gitea-ssh` Service (22 → pod `2222`). The chart's `gitea-ssh`
Service is headless ClusterIP by default. Relevant env: `START_SSH_SERVER`,
`SSH_DOMAIN`, `SSH_PORT`. This has to live on the Gateway rather than a pool-b
LoadBalancer: the hostname is an A record for the Gateway VIP, one name can't split
HTTPS to `.50` and SSH elsewhere, and sharing `.50` with a second Service is the
dual-ARP/RST trap. The Gateway Service is `externalTrafficPolicy: Cluster`, so Gitea
logs the cluster-internal source IP (`10.244.x.x`), not the real client IP. Gatus checks
`tcp://gitea.<domain>:22` as a separate check from the HTTPS one.

**Cache/session/queue run on one standalone valkey pod on `emptyDir`** (the chart's
`valkey` subchart, `architecture: standalone`, `primary.persistence.enabled: false`;
Gitea issue #216). Why standalone and why `emptyDir`:

- Gitea runs one pod, so valkey HA buys little: Gitea is down whenever its own pod is.
- Valkey on NFS is the fsync/locking trap that also keeps RomM's and Minecraft's valkey
  on `emptyDir`.
- A `valkey-cluster` keeps its replica-to-primary pairing (`CLUSTER REPLICATE`) in each
  node's `nodes.conf` — imperative runtime state that every rebuild loses.

**Accepted cost:** a valkey restart or reschedule drops every session (users log in
again) and whatever was queued at that moment. Valkey runs **without auth**: it is
reachable only in-cluster, and a password would be one more secret.
The gitea chart builds its connection string from `valkey.global.valkey.password`
(default `changeme`), so that is blanked alongside `valkey.auth.enabled: false`.

While valkey is enabled the chart unconditionally overwrites `cache.ADAPTER`/
`session.PROVIDER`/`queue.TYPE` and their connection strings (`_helpers.tpl`, "valkey
queue" block) — any `memory`/`channel` values in the HelmRelease are silently discarded.
The chart fails to render with both `valkey` and `valkey-cluster` enabled, and
`valkey-cluster` defaults to enabled, so keep it explicitly `false`.

**OIDC.** Callback URI: `https://gitea.<domain>/user/oauth2/Keycloak/callback` — the
provider name segment is case-sensitive and must match `gitea.oauth[].name` exactly.
The sealed `gitea-oidc-secret` carries a `values.yaml` key containing the full
`gitea.oauth` list (`key`, `secret`, `autoDiscoverUrl`, `groupClaimName`, `adminGroup`).
The HelmRelease reads it through `valuesFrom`. `groupClaimName: gitea_roles` and `adminGroup: admin` make an SSO
account's admin flag follow its Keycloak role at each login. The local admin account from
the chart is not an SSO account and keeps its flag.

**Gitea stores auth sources in its database and only ever adds or updates by name**, so
renaming the provider in `gitea.oauth[].name` creates a *second* source rather than
renaming the first — the login page then shows both buttons. Deleting the old source
unlinks every account that was linked through it, so delete it only after a successful
login through the new one. Flux's helm-controller also does **not** watch `valuesFrom`
Secrets: after changing one, `flux reconcile helmrelease gitea -n gitea --force`, or the
pod restarts with the old values. `DISABLE_REGISTRATION: false` +
`ALLOW_ONLY_EXTERNAL_REGISTRATION: true` allows OIDC self-register.

**Local admin account.** `void`, a break-glass login beside SSO; nothing in the repo
logs in with it. The chart reads the keys `username` and `password` from the sealed
`gitea-admin-secret` (`gitea.admin.existingSecret`), so the Deployment holds only a
reference. `passwordMode: keepUpdated` sets the password from that Secret at every pod
start: the sealed value always wins and a password changed in the web UI lasts until the
next restart. The `initialOnly*` modes never touch an existing account, so a re-sealed
password would do nothing. To rotate: run `kubernetes/apps/gitea/seal-admin-secret.sh`,
and in the same PR change a `gitea.podAnnotations` value, because a changed Secret alone
does not restart the pod.

To rotate the database password instead: `design/runbook/operations.md`, "Rotate the Gitea
database password" (`kubernetes/apps/gitea/seal-db-password.sh`).

**Primary repo for this homelab.** `lucid-void/homelab` on Gitea is where every branch,
PR and merge happens (the owner, agent sessions, Renovate). It is a regular repository,
not a mirror — Gitea's mirror-to-regular conversion is a Danger Zone action whose button
shows only to the repo owner or a site admin. GitHub `lucid-void/Homelab` is the public,
off-site copy, fed by a Gitea **push mirror**:

- remote `https://github.com/lucid-void/Homelab.git`, user `lucid-void`, password a
  fine-grained PAT scoped to that repo only with **Contents** and **Workflows**
  read-write (Metadata read is implied);
- **branch filter `main`**, sync on push. Without the filter a push mirror runs
  `git push --mirror` and publishes every branch, unreviewed ones included;
- the mirror force-pushes, so GitHub `main` always equals Gitea `main`.

**Flux fetches from Gitea** (`kubernetes/flux/config/cluster.yml`):
`ssh://git@gitea-ssh.gitea.svc.cluster.local:2222/...` with the read-only deploy key
`gitea-deploy-key` (Gitea: Settings → Deploy Keys; sealed by
`kubernetes/flux/config/seal-gitea-deploy-key.sh`, which also pins Gitea's host keys).
Gitea depends on CNPG, Keycloak, NFS and valkey, so its outage is Flux's outage, but a
failed fetch keeps the last artifact and Flux keeps applying it: updates stop, nothing
is pruned. Bootstrap starts from GitHub, and the runbook covers "Gitea down: point Flux
at GitHub" and "Gitea restored from backup". The `github-deploy-key` stays for both.
Renovate is self-hosted against Gitea, and the PR checks run on Gitea Actions
(`design/decisions/renovate.md`, `design/decisions/gitea-actions.md`).

**Bot accounts.** Two Gitea users act on `lucid-void/homelab`
besides the owner:

- **`orca`** — the Orca bots (Homelab-ops, Pull request review and dispatched workers)
  open PRs, comment and write issues through the gitea MCP as this user. It is a
  **Write** collaborator on `lucid-void/homelab`, not an admin, so branch protection
  stops it merging into `main`. Its token lives in Orca's MCP config on the workstation,
  never in this repo. It replaced the `renovate` user's token that the gitea MCP used
  before, so agent PRs no longer show as authored by `renovate`.
- **`renovate`** — kept for self-hosted Renovate only (`design/decisions/renovate.md`).

The pull request review bot triages PRs authored by `renovate` only; worker and owner
PRs are reviewed on request. Its trigger is an Orca automation outside this repo.

## Rules

- **Never set `gitea.admin.password` in values, sealed or not** — the chart renders it as
  a literal env value on the Deployment, readable by anyone who can list Deployments or
  ReplicaSets, which includes the Flux web viewer role.
- **Never raise `revisionHistoryLimit` back from `0` by dropping the `postRenderers`
  patch while a ReplicaSet with a literal password exists** — `0` is what deletes them.
  `kubectl rollout undo` has nothing to return to; roll back through git.
- **Flux dials port 2222, not 22** — `gitea-ssh` is headless, so there is no Service
  port mapping; the `known_hosts` entry is `[gitea-ssh.gitea.svc.cluster.local]:2222`.
  Rotating Gitea's SSH host key breaks the fetch until the seal script is re-run.
- **After any Gitea restore, push GitHub `main` into Gitea before the mirror syncs** —
  otherwise the mirror force-pushes the restored, older `main` over GitHub
  (`design/runbook/recovery.md` → "Gitea restored from backup").
- **Never remove the push mirror's `main` branch filter** — the repo is public and the
  domain private; an unfiltered mirror publishes every pushed branch the moment it lands.
- **Never re-enable the *Merge commit* or *Squash* merge styles on `homelab`** — both
  write a new commit message, which can carry a `Reviewed-on: https://gitea.<domain>/…`
  trailer, and the push mirror publishes it to GitHub within seconds. Only *Rebase then
  fast-forward* and *Fast-forward only* are allowed; they keep each commit's own message.
- **Pull requests must stay enabled on `homelab`** — the repo came out of the pull-mirror
  conversion with the PR unit off, and Renovate reports such a repo as `blocked` and
  skips it (`design/decisions/renovate.md`).
- **Never give `orca` admin or a branch-protection bypass** — it is how agents write to
  the repo; Write without merge rights keeps the owner the only one who lands on `main`.
  Its token never goes in the repo.
- **Never merge on GitHub or let anything open PRs there** — the next mirror sync
  force-pushes Gitea `main` over it.
- **Never give a workload or agent a GitHub token for this repo** — the GitHub copy is
  public and the domain is private, so one pushed commit containing it is public at
  once. Anything that can write to Gitea `main` has the same reach. Re-adding a GitHub
  identity needs a machine account, a `main` ruleset and a domain tripwire together, not
  a PAT alone.
- **The push mirror PAT needs `Workflows: read and write`, not just Contents** — GitHub
  rejects any push touching `.github/workflows/` from a token without it, and the mirror
  stops at that merge.
- **An expired mirror PAT fails silently** — the cluster keeps deploying the last GitHub
  `main`. If a Gitea merge never deploys, check the mirror row's *Last update* in
  Settings → Repository before suspecting Flux.

- **Never pass config to this chart through `extraEnvFrom`** — the chart has no such
  value and ignores it without an error. `app.ini` lives on the volume and keeps every
  key the chart does not set, so Gitea keeps working on the old value and the mistake
  stays hidden until that value changes. Use `gitea.additionalConfigFromEnvs`, and check
  that the `init-app-ini` log lists the variable under "Reloading preset envs".
- **Gitea's data is on `gitea-shared-storage`, the chart's default claim** — never set
  `persistence.claimName` to another claim: that starts Gitea on an empty volume
  (an `existingClaim` value the chart does not read is a silent no-op, so the pod comes up
  empty rather than failing). `gitea-backup` mounts `gitea-shared-storage`.
- **Never declare `cache.ADAPTER`, `session.PROVIDER` or `queue.TYPE` while valkey is
  enabled** — the chart overwrites all three unconditionally, so a `memory`/`channel`
  value in git is not what the pod runs.
- **Never roll the Gateway API bundle below `1.6.x`, and after bumping it run `kubectl -n kube-system rollout restart deploy/cilium-operator`**
  — this SSH TCPRoute needs the v1 TCPRoute CRD, which only ships at bundle 1.6; Cilium
  also discovers optional GW API CRDs once at startup with a version-exact check, so a
  running operator ignores a newly installed v1 TCPRoute. Symptom: an empty
  `TCPRoute.status` with every Gateway listener `Programmed` and the port refusing
  connections; `GatewayClass.status.supportedFeatures` lists TCPRoute the whole time
  regardless and is not evidence it works.
- **Check `kubectl get endpointslice -n gateway` for SSH routing, not the
  `CiliumEnvoyConfig`** — Cilium serves TCPRoute without Envoy: it generates an
  `EndpointSlice` on the Gateway's own Service (annotated
  `gateway.cilium.io/backend-service`/`-port`) pointing straight at the pod's `:2222`, so
  a working TCPRoute leaves no trace in the CEC. `enable-gateway-api-proxy-protocol`
  cannot recover the client IP here because this path never reaches Envoy.
- **Scaling the StatefulSet to 0 makes Helm's `--wait` succeed trivially** (0/0 reads as
  Ready) — a stuck `pending-upgrade` release can flip to `deployed` while the live
  StatefulSet is empty. Check `spec.replicas` against the chart, not just HR `Ready`.

## Verify

```bash
mise exec -- kubectl get deployments -n gitea
mise exec -- kubectl get endpointslice -n gateway
# lists GITEA__DATABASE__PASSWD (names only, no values)
mise exec -- kubectl logs -n gitea deploy/gitea -c init-app-ini | grep -A3 'Reloading preset envs'
mise exec -- kubectl get sts -n gitea -o jsonpath='{.items[*].spec.replicas}'
# push mirror in sync: both lines show the same SHA
git ls-remote gitea refs/heads/main; git ls-remote origin refs/heads/main
```
