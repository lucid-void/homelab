# Runbook: Ongoing Operations

One job: routine changes to a running cluster. Tools and conventions: [CONTEXT.md](CONTEXT.md).

## Contents

- [Patch Talos machine config](#patch-talos-machine-config)
- [Reboot a node safely](#reboot-a-node-safely)
- [Grow the node disks](#grow-the-node-disks)
- [Before resizing or adding a VM: check host memory](#before-resizing-or-adding-a-vm-check-host-memory)
- [Upgrade Talos](#upgrade-talos)
- [Upgrade Kubernetes](#upgrade-kubernetes)
- [Upgrade Flux](#upgrade-flux)
- [Upgrade Postgres to a new major version (CNPG)](#upgrade-postgres-to-a-new-major-version-cnpg)
- [Add a New Secret](#add-a-new-secret)
- [Rotate the Gitea database password](#rotate-the-gitea-database-password)
- [Rotate the Kavita OIDC client secret](#rotate-the-kavita-oidc-client-secret)
- [Add a New Application](#add-a-new-application)
- [Force Flux Reconciliation](#force-flux-reconciliation)
- [Re-run gotify-bootstrap (after Gotify DB reset)](#re-run-gotify-bootstrap-after-gotify-db-reset)
- [Configure Proxmox SSO via Keycloak OIDC](#configure-proxmox-sso-via-keycloak-oidc)
- [Bootstrap Proton Mail Bridge (one-time, and after a vault loss)](#bootstrap-proton-mail-bridge-one-time-and-after-a-vault-loss)
- [Onboard a device to Obsidian LiveSync](#onboard-a-device-to-obsidian-livesync)
- [Defragment etcd (`etcdDatabaseHighFragmentationRatio`)](#defragment-etcd-etcddatabasehighfragmentationratio)

## Patch Talos machine config

The owner runs this; it is not driven by Flux. One node at a time, dry run first:

```bash
# 1. edit kubernetes/talos/talconfig.yaml, then regenerate
talhelper genconfig
export TALOSCONFIG=$PWD/kubernetes/talos/clusterconfig/talosconfig

# 2. per node: preview, then apply (reboots only if the change needs it)
talosctl apply-config --nodes 172.16.20.12 \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml --dry-run
talosctl apply-config --nodes 172.16.20.12 \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml --mode=auto
# check the node is Ready before the next one

# 3. a change to DNS settings (hostDNS, nameservers): restart CoreDNS afterwards
kubectl -n kube-system rollout restart deploy/coredns
```

The dry run prints the config diff and whether the change applies live or needs a
reboot. If it needs a reboot, use "Reboot a node safely" below rather than letting
`--mode=auto` reboot an undrained node.

## Reboot a node safely

Drain first. Without it the scheduler keeps placing pods on the node while it shuts
down: they land on a node that is going away and end up failed in `NodeShutdown` by the
hundred.

```bash
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=5m
talosctl reboot -n <ip>
kubectl wait --for=condition=Ready node/<node> --timeout=10m
kubectl uncordon <node>
```

The drain stalls on a pod behind a 0-disruption PDB (`postgres-primary`,
`blocky-logs-primary`) when that pod is on the node; after the timeout, check only
those remain (`kubectl get pods -A --field-selector spec.nodeName=<node>`) and reboot
anyway. The node is cordoned, so nothing new lands on it. Between control planes, also
wait for `talosctl -n 172.16.20.11 etcd members` to show 3.

## Grow the node disks

Needed when `EPHEMERAL` fills — usually from container images or `openebs-hostpath`
PVCs, which have no quota (see `design/docs/storage.md`).

**The trap:** growing the Proxmox virtual disk is *not enough*. Talos expands the
`EPHEMERAL` partition to fill the disk **only at boot**, and there is no online-grow
command. Until each node reboots, `talosctl get discoveredvolumes` shows a larger
`sda` but an unchanged `sda4`, and workloads see the old filesystem size.

1. **Check the hypervisor has room.** `local-lvm` is a thin pool; growing 3 nodes by
   40 GB costs 120 GB. Query it rather than guess:
   ```bash
   # via the in-cluster metrics (proxmox-monitoring scrapes the host)
   kubectl run q --rm -i --restart=Never -n monitoring --image=curlimages/curl -- \
     curl -s -G "http://vmsingle-vm-stack-victoria-metrics-k8s-stack.monitoring.svc.cluster.local:8428/api/v1/query" \
     --data-urlencode 'query=node_lvm_thinpool_data_percent'
   ```
   Keep the result comfortably under the 85% `LvmThinPoolDataHigh` alert.

2. **Bump the size in OpenTofu** — three `disk_gb` entries in
   `infra/terraform/kubernetes.tf` (one per node), then `tofu apply`. Proxmox grows
   the virtual disks online; nothing in the guest changes yet.

3. **Reboot the nodes one at a time** with "Reboot a node safely" above, waiting for
   `Ready` + etcd 3/3 between each.

4. **Verify the partition actually grew** — this is the step that proves it worked:
   ```bash
   talosctl -n 172.16.20.12 get discoveredvolumes | grep sda4   # EPHEMERAL
   ```

**Note:** workloads on `openebs-hostpath` are node-pinned and cannot reschedule, so
they are down for the duration of their own node's reboot (~3–5 min). Check nobody is
mid-session first — e.g. `rcon-cli list` for the Minecraft servers. Obsidian LiveSync
(`obsidian/couchdb`) is on this class too; clients retry on their own, so the visible
effect is sync stalling rather than data loss, but an edit made on two devices during
the window will need conflict resolution afterwards.

## Before resizing or adding a VM: check host memory

`pve-msa2` holds every VM, and its memory is mostly committed (about 81% from steady
VM allocation in 2026-11), so a bigger `llm-1` or one new VM can push the host into
swapping its guests. Read the current figure first. This goes through the API server's
service proxy, so it starts no pod:

```bash
mise exec -- kubectl get --raw "/api/v1/namespaces/monitoring/services/vmsingle-vm-stack-victoria-metrics-k8s-stack:8428/proxy/api/v1/query?query=$(python3 -c 'import urllib.parse; print(urllib.parse.quote("1 - node_memory_MemAvailable_bytes{job=\"proxmox-node\"} / node_memory_MemTotal_bytes{job=\"proxmox-node\"}"))')"
```

Add the VM's new `memory` (MiB, in `infra/terraform/kubernetes.tf` or `nixos.tf`) minus its old one. The result
should stay well under the 90% `ProxmoxHostMemoryHigh` alert.

## Upgrade Talos

Roll one node at a time. etcd quorum is maintained throughout.

```bash
# 1. Update talosVersion in talconfig.yaml
talhelper genconfig

# 2. Get installer image URL
grep "metal-installer" kubernetes/talos/clusterconfig/homelab-k8s-cp-1.yaml
# use "installer" not "metal-installer" in the upgrade command

# 3. Upgrade one node at a time
talosctl upgrade \
  --nodes 172.16.20.11 \
  --image factory.talos.dev/installer/<schematic-id>:<version> \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --drain=false   # --drain=false required: CNPG PodDisruptionBudget blocks eviction

# Wait for node to rejoin, then repeat for .12 and .13

# 4. Apply config to deliver ExtensionServiceConfig documents
talosctl apply-config \
  --nodes 172.16.20.11 \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-1.yaml \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig

# 5. Update talosctl on the NUT Pi (172.16.20.7) to the same version — it force-shuts
#    the nodes on a power cut. Steps in design/decisions/ups.md.
```

Roll llm-1 (`.14`) the same way. `talosctl upgrade --wait` can exit non-zero after a
transient "staticPods not ready" even though the node comes up fine, so check
`kubectl get nodes` and `talosctl etcd status` instead of trusting the exit code.

**Before any upgrade:** run kubent to check for deprecated APIs:
```bash
kubectl create job --from=cronjob/kubent kubent-precheck -n security
# findings are echoed by the notify container (the scan runs as an initContainer)
kubectl logs -n security -l job-name=kubent-precheck -c notify -f
```
A clean kubent result does not cover Helm releases or Flux-applied objects. Also run this
in Grafana (VictoriaMetrics); any row whose `removed_release` is at or below the target
version must be fixed first:
```
apiserver_requested_deprecated_apis{removed_release!=""}
```

## Upgrade Kubernetes

Run after all nodes are on the new Talos version:

```bash
talosctl upgrade-k8s \
  --nodes 172.16.20.11 \
  --to <new-k8s-version> \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

Update `kubernetesVersion` in `talconfig.yaml` after upgrading.

## Upgrade Flux

flux-operator upgrades Flux. The version is one exact pin, `spec.distribution.version`
in `kubernetes/apps/flux-system/flux-operator/instance/fluxinstance.yml`; bootstrap
applies the same file, so there is no second pin. Renovate raises the bump. The
operator chart itself is pinned twice, in `kubernetes/flux/repositories/oci/flux-operator.yml`
and `kubernetes/bootstrap/helmfile.yml` (Renovate groups them).

**Before bumping across a minor version, check for removed APIs.** Flux v2.9.0
removed `image.toolkit.fluxcd.io/v1beta2` and `notification.toolkit.fluxcd.io/v1beta2`.
Having no *objects* on the dead version is not sufficient — the CRD also has to
have stopped *storing* it:

```bash
kubectl get crd -o json | jq -r '.items[]
  | select(.spec.group|test("toolkit.fluxcd.io"))
  | select(.status.storedVersions[]?=="v1beta2")
  | "\(.metadata.name) stored=\(.status.storedVersions|join(","))"'
```

Any CRD listed here blocks the upgrade, and the failure is a dry-run error on the
`flux` Kustomization rather than anything visibly broken:

```
CustomResourceDefinition/imagepolicies.image.toolkit.fluxcd.io dry-run failed (Invalid):
  status.storedVersions[0]: Invalid value: "v1beta2": missing from spec.versions;
  v1beta2 was previously a storage version, and must remain in spec.versions until a
  storage migration ensures no data remains persisted in v1beta2
```

Kubernetes refuses to drop a version that is still in `status.storedVersions`, even
with zero objects of that kind. Confirm there is genuinely no data, then clear the
stale marker:

```bash
# 1. must print "No resources found" for every affected kind
kubectl get imagepolicies,imagerepositories,imageupdateautomations -A

# 2. drop the dead version from the stored list
for c in imagepolicies imagerepositories imageupdateautomations; do
  kubectl patch crd $c.image.toolkit.fluxcd.io --subresource=status \
    --type=merge -p '{"status":{"storedVersions":["v1"]}}'
done

# 3. retry
flux reconcile kustomization flux
```

If objects *do* exist on the dead version, rewrite them first
(`kubectl get <kind> -A -o yaml | kubectl apply -f -`) so they are re-persisted at
the current storage version, then patch.

Verify:

```bash
flux version          # distribution should match the new tag
kubectl get pods -n flux-system
```

## Upgrade Postgres to a new major version (CNPG)

> **Run on the cluster.** Written from CloudNativePG's "Postgres major
> version upgrades" page, rehearsed locally in Docker, and run once here on
> `blocky-logs` (17 → 19 in place): CNPG's major-upgrade Job completed and the cluster
> came back healthy.

The shared `postgres` cluster serves every app database at once (the `Database` CRs
under `kubernetes/apps/*/database/`), so a major upgrade moves all of them together.
CNPG does it **offline and in place**. Changing the major shuts down every instance, so
every app on Postgres is down, and Keycloak with it: no SSO logins anywhere. A
`<primary-pod>-major-upgrade` Job then runs `pg_upgrade --link`, the primary restarts on
the new major, and the replica is re-cloned from it.

**Before** (days ahead):

1. **Check every app supports the new major.** Release notes for each database's app,
   above all Immich: its `vector` and `vchord` extensions must exist for the new major
   in the new image.
2. **Build the new image.** `kubernetes/images/postgres-cnpg-immich/Dockerfile` with
   `PG_MAJOR` raised, `PG_MINOR` set to the new major's current minor (the base tag is
   `<major>.<minor>-<PG_BASE_TAG>`, so a stale minor 404s or pins an old build), and the
   **same Debian release** in `PG_BASE_TAG` — set all three in the workflow env too, and
   bump `IMAGE_VERSION`. CNPG only upgrades between images on the same OS distribution
   (`bookworm` → `bookworm`). The flavour may change: the legacy `17.6-bookworm` tags stop
   at 18, so 19 uses `standard-bookworm`. VectorChord comes from `pgsty/vchord`; the
   old `supervc-stack` repo has no 19 build. Keep pgvector's `OPTFLAGS` as the
   Dockerfile has it (`design/decisions/immich.md`; a `-march=native` build SIGILLs here).
3. **Rehearse on a copy, never first on production.** The restore drill already boots
   the production image on restored dumps. Run the new image there by hand once, or
   build a throwaway `Cluster` in a scratch namespace from the newest dumps, then raise
   its major. Unknown which of the two is less work; neither exists yet.
4. On 17.0–17.5, `max_slot_wal_keep_size` must be `-1` (the default) or `pg_upgrade` fails.
   Move to 17.6+ first if the cluster sets it.
   Data checksums need no action: PostgreSQL 18+ `initdb` enables them by default and
   `pg_upgrade` needs old and new to match, but CNPG (1.31, `tryAddDataChecksums` in
   the upgrade command) reads the old setting from `pg_controldata` and passes the
   matching `initdb` flag.
5. **Move every `pg_dump`/`pg_restore` client in the same PR.** `pg_dump` refuses to
   dump a newer server, so the backup CronJobs (`postgres-backup`, `immich-backup`,
   `paperless-backup`, `gitea-backup`), `postgres-sso-audit` and the restore drills
   need a `backup-tools` tag whose `postgresqlNN-client` is the new major, and the
   `immich-db-extensions` Job's psql image moves too. Build that `backup-tools` tag
   ahead, like the Postgres image.

**Upgrade** (a quiet evening; expect tens of minutes down, unmeasured):

6. Run `postgres-backup`, `immich-backup`, `paperless-backup` and `gitea-backup` by hand
   (`kubectl create job --from=cronjob/<name> …`) and read each log. There is no PITR,
   and a pre-upgrade dump is the only way back once the upgrade has succeeded.
7. In git, add the new major to
   `kubernetes/apps/postgres/cluster/app/imagecatalog.yml` (keep the old entry):
   ```yaml
   - major: 18
     image: ghcr.io/lucid-void/postgres-cnpg-immich:<new tag>
   ```
   and set `imageCatalogRef.major: 18` in `cluster.yml`. Merge it and let Flux apply.
8. Watch it:
   ```bash
   kubectl get cluster postgres -n postgres -w
   kubectl get jobs -n postgres | grep major-upgrade
   kubectl logs -n postgres job/<primary-pod>-major-upgrade
   ```

**If the Job fails:** revert `imageCatalogRef.major` in git. CNPG deletes the failed Job
and starts the old major again. Nothing has been modified, so no restore is needed.
**After it succeeds** there is no in-place way back. A rollback means a fresh cluster on
the old major, re-seeded from the step-6 dumps (step 4 of "Disaster recovery: rebuild
application data from Filen" in [recovery.md](recovery.md)).

**After:**

9. `pg_upgrade` to 18+ carries most optimizer statistics, not all (extended statistics
   are dropped). Fill the gaps from the primary:
   `kubectl exec -n postgres <primary-pod> -c postgres -- vacuumdb -U postgres --all --analyze-in-stages --missing-stats-only`.
10. Extensions. The `immich-db-extensions` Job runs `ALTER EXTENSION ... UPDATE` for
   `vector` and `vchord` on every Flux run, and REINDEXes `clip_index` and `face_index`
   once when the `vchord` version changes; check its log. Other databases use only
   contrib extensions. If the upgrade Job's log mentions `update_extensions.sql` for
   anything else, run it on the primary:
   `psql -U postgres -f /var/lib/postgresql/data/pgdata/update_extensions.sql`.
11. Log in to each app; let the nightly backups and the weekly restore drill run. Move
    the restore drill's Postgres image to the new tag too (it pins the same image,
    `design/decisions/backups.md`).

## Add a New Secret

```bash
# Write plaintext, seal, delete plaintext, commit
kubeseal --cert kubernetes/flux/pub-cert.pem \
  --format yaml < /tmp/new-secret.yaml \
  > kubernetes/apps/<namespace>/<app>/app/<name>-sealed.yml

shred -u /tmp/new-secret.yaml
git add kubernetes/apps/<namespace>/<app>/app/<name>-sealed.yml
git push
```

## Rotate the Gitea database password

> **Untested on the cluster.** The seal script is tested with a throwaway certificate;
> the rollout is written from the manifests and the CNPG and Reloader sources.

Gitea hosts the repo Flux reads, so do this with time to watch it. Not between 04:30 and
06:00: `gitea-backup` scales Gitea to 0 at 05:00.

The value lives in one sealed file, `kubernetes/apps/gitea/database/app/role-sealed.yml`.
After the merge everything else follows by itself:

| Copy | Picked up by |
|---|---|
| `postgres/gitea-role-secret` | Sealed Secrets controller |
| the `gitea` role in Postgres | CNPG, at once because of the `cnpg.io/reload` label |
| `gitea/gitea-role-secret` | Reflector |
| `app.ini` on Gitea's volume | rewritten when Reloader restarts Gitea |
| `gitea-backup` | read from `gitea/gitea-role-secret` at each run |

The restore drill sets its own dummy password. Old restic snapshots hold an `app.ini`
with the old password; a restored Gitea overwrites it at start.

1. Check that the running Gitea already reads the Secret. This must list
   `GITEA__DATABASE__PASSWD`; if it does not, stop:
   ```bash
   kubectl logs -n gitea deploy/gitea -c init-app-ini | grep -A3 'Reloading preset envs'
   ```
2. On a new branch from current `main`, run
   `kubernetes/apps/gitea/seal-db-password.sh`. It never shows the value. `git diff` must
   show one changed line, `password:`.
3. Commit, push, open the PR on Gitea and merge it. Wait for Flux, or run
   `flux reconcile kustomization gitea-database --with-source`.
4. Watch the restart: `kubectl get pods -n gitea -w`. The old pod keeps running until the
   new one is Ready, but it cannot open new database connections, so expect some errors
   for a minute or two. One or two restarts of the new pod's `configure-gitea` are normal:
   Reloader can be faster than CNPG.
5. Verify. The three versions printed must be equal, and different from before the merge:
   ```bash
   kubectl get secret gitea-role-secret -n postgres -o jsonpath='{.metadata.resourceVersion}{"\n"}'
   kubectl get cluster postgres -n postgres -o jsonpath='{.status.managedRolesStatus.passwordStatus.gitea.resourceVersion}{"\n"}'
   kubectl get secret gitea-role-secret -n gitea -o jsonpath='{.metadata.annotations.reflector\.v1\.k8s\.emberstack\.com/reflected-version}{"\n"}'
   ```
   Then log in to Gitea, open a repository, and run `git fetch gitea` and
   `flux reconcile source git home-kubernetes`. The next `gitea-backup` must complete.

**If the new Gitea pod does not become Ready**, read
`kubectl logs -n gitea <new-pod> -c configure-gitea`. The rotation is one commit that Flux
has already fetched, and Flux keeps applying it while Gitea is down, so these fixes need
no working Gitea:

- The Secret in `postgres` kept its old version: check
  `kubectl get sealedsecret gitea-role-secret -n postgres`. Not Synced means nothing
  changed and Gitea still runs on the old password. Fix the sealed file.
- The CNPG version is behind: nudge it with
  `kubectl annotate cluster postgres -n postgres reconcile-nudge="$(date +%s)" --overwrite`,
  then remove the annotation.
- The Reflector version is behind:
  `kubectl rollout restart deploy/reflector -n kube-system`.
- All three match and the pod is only in back-off: delete that one pod, not the old one.

**To go back**, revert the rotation commit: the old sealed value still decrypts, and the
same chain runs in reverse. Do this only to get Gitea running, then rotate again to a new
value. If Gitea is down, the revert cannot be merged there: follow
[Gitea down: point Flux at GitHub](recovery.md#gitea-down-point-flux-at-github) and push
the revert to GitHub `main`. Never revert the change that made Gitea read the Secret.

## Rotate the Kavita OIDC client secret

> **Untested on the cluster**, same as above.

Two sealed files hold the same value and must change in one commit:
`kubernetes/apps/keycloak/clients/app/kavita-client-sealed.yml` (Keycloak's side) and
`kubernetes/apps/media/kavita/app/oidc-sealed.yml` (Kavita's side).

**The two sides do not switch at the same moment.** Kavita restarts as soon as its Secret
changes (Reloader), and its init container rewrites `appsettings.json` on the
`kavita-config` volume. The Keycloak operator does not watch the client Secret; it polls
it every 60 seconds. SSO login to Kavita can fail for a few minutes. Nothing else uses
this secret, and the local admin account still works.

1. Note the client's current state:
   `kubectl get keycloakoidcclient kavita -n keycloak -o jsonpath='{.status.hash}{"\n"}'`
2. On a new branch from current `main`, run
   `kubernetes/apps/media/kavita/seal-oidc-secret.sh`. It never shows the value. `git diff`
   must show one changed line in each of the two files.
3. Commit both together, push, open the PR on Gitea and merge it. Not between 04:30 and
   05:00: `media-config-backup` scales Kavita to 0. To speed Flux up, run
   `flux reconcile kustomization keycloak-clients --with-source` and
   `flux reconcile kustomization kavita`.
4. Verify Keycloak: the hash from step 1 has changed and `HasErrors` is `False`:
   ```bash
   kubectl get keycloakoidcclient kavita -n keycloak -o jsonpath='{.status.hash}{"  "}{.status.conditions[?(@.type=="HasErrors")].status}{"\n"}'
   ```
5. Verify Kavita: the pod is new, and its init container merged the value:
   ```bash
   kubectl get pods -n media -l app.kubernetes.io/name=kavita
   kubectl logs -n media deploy/kavita -c oidc-config
   ```
   Then log in to Kavita through SSO in a private window.

**If login still fails after five minutes** and step 4 is good, restart Kavita once:
`kubectl rollout restart deploy/kavita -n media`. A `kavita-bootstrap` Job that started
just before the change can write the old value back into `appsettings.json`; the init
container corrects it at the next start. If the hash did not change, check
`kubectl get sealedsecret kavita-client-secret -n keycloak` and
`kubectl logs -n keycloak deploy/keycloak-operator --since=10m`.

**To go back**, revert the commit (both files together), then rotate again to a new value.

**After restoring an older Keycloak database**, Kavita's login fails: the database holds
the old client secret, and the operator only writes to Keycloak when the hash in the
client's status changes. Run this rotation again.

## Add a New Application

See `design/docs/gitops.md` — Adding a New Application section.

## Force Flux Reconciliation

```bash
flux reconcile kustomization cluster --with-source
flux reconcile kustomization <app-name>
```

## Re-run gotify-bootstrap (after Gotify DB reset)

**Usually nothing to do.** The Job carries `ttlSecondsAfterFinished: 3600` and the
Kustomization reconciles every 30m, so a finished Job is deleted and recreated
roughly hourly — a Gotify DB reset repairs itself within the hour and reports
itself (see the drift report below). Editing `bootstrap.sh` also re-runs it at
once: the script is a `configMapGenerator`, so a change moves the ConfigMap's name
hash, which changes the Job's pod spec, and `force: true` on the Kustomization
recreates the immutable Job rather than failing on it.

To force a run right now:

```bash
kubectl delete job gotify-bootstrap -n monitoring
flux reconcile kustomization gotify-bootstrap   # Flux recreates it
```

The Job logs one line per token showing which path it took:

```
  immich-backup: reused (app 4)     # app exists and the Secret still holds its token
  falco: rotated (app 8)            # app exists but the Secret was gone → new token
  gatus: created                    # app did not exist → new token
  admin client: reused (client 1)
```

A run that repairs anything on an **unchanged** script ends with a
`DRIFT DETECTED` block and posts a Gotify message at priority 8, because that means
something removed state on its own and the affected workloads had been posting
with a dead token until that moment. The same repairs on a run whose script hash
changed (an entry was added below) are printed as *expected*, not drift — the
last-seen hash lives in the `gotify-bootstrap-state` ConfigMap in `monitoring`:

```bash
kubectl get configmap gotify-bootstrap-state -n monitoring -o jsonpath='{.data}'
```

The pod's logs are deleted with the Job an hour after it finishes, so the Gotify
message is the durable record, not `kubectl logs`.

After a Gotify **DB reset** every line reads `created` and every token changes.
Long-running consumers that hold a token in their environment need a restart —
`gotify-telegram` carries `reloader.stakater.com/auto`, but `falcosidekick` does
not, so restart it manually:

```bash
kubectl rollout restart deployment/falco-falcosidekick -n security
```

Backup CronJobs need nothing: they read the Secret at job start.

## Configure Proxmox SSO via Keycloak OIDC

The `proxmox` `KeycloakOIDCClient` CR registers the client; the sealed
`proxmox-client-secret` in the `keycloak` namespace carries its secret, the same one
every other client uses (Proxmox is bare metal, outside the cluster, so nothing
in-cluster consumes it). The client id is `proxmox` — the CRD takes it from
`metadata.name` — and the issuer is `https://sso.<domain>/realms/homelab`. Read the
secret out:

```bash
mise exec -- kubectl get secret proxmox-client-secret -n keycloak \
  -o jsonpath='{.data.secret}' | base64 -d; echo
```

On the Proxmox host, create the OpenID Connect realm (or use Datacenter → Realms → Add):

```bash
pveum realm add keycloak --type openid \
  --issuer-url https://sso.<domain>/realms/homelab \
  --client-id <OIDC_CLIENT_ID> \
  --client-key <OIDC_CLIENT_SECRET> \
  --username-claim username \
  --autocreate 1 \
  --default 0
```

`--username-claim username` maps `preferred_username`, so accounts are `void@keycloak`.
`email` would name them `maxim.claeys@pm.me@keycloak` and break on an address change.

`--default 0` is deliberate: it keeps `pam`/`pve` as the default realm in the login
dropdown, so a Keycloak outage cannot lock you out of the hypervisor. That matters more
here than for any in-cluster app — the Gateway that serves `sso.<domain>` runs on
VMs this host hypervises.

Then make permissions follow the Keycloak role. The account is created on first login with
no permissions at all, so grant the groups rather than each user:

```bash
pveum realm modify keycloak --groups-claim proxmox_roles --groups-autocreate 1 --groups-overwrite 1
# Log in once through Keycloak, which creates the groups, then read their exact names.
pveum group list
pveum acl modify / --groups admin-keycloak --roles Administrator
pveum acl modify / --groups user-keycloak --roles PVEAuditor
```

`--groups-overwrite` replaces only an SSO user's group membership, so a permission granted
directly to `<user>@keycloak` keeps working alongside this.

**A pre-existing `zitadel` realm does not migrate.** Proxmox keys autocreated accounts
on `<user>@<realm>`, so accounts under the old realm keep their ACLs and the new ones
start with none. Re-grant, then `pveum realm delete zitadel`.

**Login is gated in Keycloak, not in Proxmox.** The account needs the `proxmox.user`
client role — via `/proxmox/user` or `/proxmox/admin` — or the `browser-proxmox` flow
denies it before Proxmox ever sees the user. See `design/decisions/keycloak.md`.

**Redirect URI:** Proxmox sends the web UI base URL (no path) as the OIDC redirect. The
client registers both `https://pve.<domain>:8006` and `https://pve.<domain>`,
so login works on the default port or on 443.

**Serving Proxmox on 443 (optional):** Proxmox's `pveproxy` only listens on 8006 and
the port is not configurable through supported means. To reach it at `https://pve.<domain>`
add a host-level redirect on the Proxmox node (persist via `/etc/network/interfaces`
`post-up` or an nftables ruleset):

```bash
nft add rule ip nat prerouting tcp dport 443 redirect to :8006
```

Do **not** front Proxmox behind the cluster Gateway (172.16.20.50) — that creates a
circular dependency, since the Gateway runs on the VMs this host hypervises.

## Bootstrap Proton Mail Bridge (one-time, and after a vault loss)

Login needs an account password and a 2FA code typed by a human, so unlike the
Gotify/Kavita bootstraps **there is no Job for this**. Re-run it only if
the `protonmail-bridge-config` volume is lost.

Requires a **paid** Proton plan — bridge refuses to log in on free accounts.

**1. Free the vault.** Only one instance may hold it, and the container
entrypoint starts one automatically.

```bash
flux suspend helmrelease protonmail-bridge -n paperless
kubectl scale deploy/protonmail-bridge -n paperless --replicas=0
kubectl wait --for=delete pod -l app.kubernetes.io/name=protonmail-bridge -n paperless --timeout=2m
```

> **Do not log in inside the live pod.** `pkill bridge` there ends the entrypoint
> pipeline and the container dies out from under your exec session. Suspend
> before scaling — Flux would undo a bare `kubectl scale` at its next reconcile.

**2. Start a throwaway pod on the same volume**, with the command overridden to
`sleep` so no bridge starts on its own and the vault stays free.

```bash
kubectl run protonmail-bridge-init -n paperless --restart=Never \
  --image=ghcr.io/videocurio/proton-mail-bridge:v3.24.2 \
  --overrides='{"spec":{"containers":[{"name":"init","image":"ghcr.io/videocurio/proton-mail-bridge:v3.24.2","command":["sleep","infinity"],"volumeMounts":[{"name":"config","mountPath":"/root"}]}],"volumes":[{"name":"config","persistentVolumeClaim":{"claimName":"protonmail-bridge-config"}}]}}'

kubectl wait --for=condition=Ready pod/protonmail-bridge-init -n paperless --timeout=2m
kubectl exec -it protonmail-bridge-init -n paperless -- /bin/bash
```

> **Detached on purpose — no `-it --rm`.** With `--rm` the pod is deleted the
> moment you leave the attached session, destroying the `/tmp/cert.pem` that
> step 4 has to read back out.

**3. Log in and export the certificate.** Inside that shell:

```bash
# Bridge seals its vault key with gpg/pass, so the keyring must exist first.
# This is what the image entrypoint does on a first run — done directly here so
# that no bridge, socat or faketty is started and the vault stays free.
[ -d /root/.password-store ] || {
  gpg --generate-key --batch /app/GPGparams.txt && pass init ProtonMailBridge
}

/usr/bin/bridge --cli
```

At the `>>>` prompt:

```
login                       # username, password, 2FA — then wait for the sync
info                        # copy the generated IMAP password (NOT your Proton password)
cert export                 # answer: /tmp
exit
```

`info` prints a **generated** password unique to bridge — that, not your Proton
password, is what Paperless uses. Ignore the address/port it echoes; step 5 has
the values to enter.

> **Never run `/app/entrypoint.sh` here.** It starts a bridge of its own, and
> racing two instances against one vault is the thing this procedure exists to
> avoid.

> **`cert export` wants an existing directory, not a filename** — it validates
> with `os.Stat()` + `IsDir()`, so `/root/cert.pem` is silently re-prompted. It
> writes **two** files, `cert.pem` and `key.pem` (the private key), both 0600.
> Answer `/tmp`, never `/root`: `/root` is the PVC, so exporting there strands the
> private key in plaintext beside the vault that exists to encrypt it. Only
> `cert.pem` is needed downstream.

**4. Seal and commit the certificate.** Bridge keeps its TLS certificate inside
the encrypted vault, so this export is the only way to get it.

```bash
kubectl exec protonmail-bridge-init -n paperless -- cat /tmp/cert.pem \
  > /tmp/bridge-cert.pem

D=kubernetes/apps/paperless/protonmail-bridge/app

kubectl create secret generic protonmail-bridge-cert -n paperless \
  --from-file=cert.pem=/tmp/bridge-cert.pem \
  --dry-run=client -o yaml > $D/app-secret.yml

kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml \
  < $D/app-secret.yml > $D/app-sealed.yml

git status --short $D       # app-sealed.yml must appear, app-secret.yml must not
```

Clean up, bring the bridge back, then commit and push `app-sealed.yml`:

```bash
kubectl delete pod protonmail-bridge-init -n paperless
flux resume helmrelease protonmail-bridge -n paperless
kubectl scale deploy/protonmail-bridge -n paperless --replicas=1
```

Paperless mounts the Secret `optional: true`, and the `reloader.stakater.com/auto`
annotation on its controller restarts it when the cert changes — which it must
(see below).

> **Paperless caches the resolved cert path at startup — it needs a restart.**
> `PAPERLESS_EMAIL_CERTIFICATE_LOCATION` is read through
> `Path(os.environ[key]).resolve()` (`paperless/settings/parsers.py`), which
> dereferences the kubelet atomic-writer symlinks and freezes the *timestamped*
> target (`/etc/ssl/protonmail/..2026_08_29_20_20_47.../cert.pem`) for the life of
> the process. Updating the Secret writes a **new** timestamped directory, repoints
> `..data`, and **deletes the old one** — so the running process is left pointing at
> a path that no longer exists and every fetch dies with
> `FileNotFoundError: [Errno 2]`, surfacing in the UI as a failed mail-account test. The
> `reloader.stakater.com/auto: "true"` annotation on the **controller** in
> `paperless/app/helmrelease.yml` exists for exactly this. Note `manage.py check`
> and an ad-hoc `python -c` both **pass** while the server is broken — they are new
> processes that re-resolve — so verify with the mail test, not the system check.

> **Commit `app-sealed.yml`, never `app-secret.yml`.** `**/*secret.yml` is
> gitignored (`kubernetes/.gitignore`) to keep plaintext off the remote — but it
> fails *silently* in this direction too: misname the sealed output and `git add`
> accepts it, Flux never sees a Secret, and mail just quietly stops fetching.
> Hence the `git status` check above.

> **`PAPERLESS_EMAIL_CERTIFICATE_LOCATION` is coupled to this SealedSecret.**
> Set the variable without the file and Paperless's Django check raises an
> **Error** (`Email cert <path> is not a file`), which aborts startup with
> `SystemCheckError` — a crash loop, not a deferred mail failure: pod never Ready,
> Helm times out, Flux rolls back. `optional: true` governs the kubelet only, not
> the check. **Remove the SealedSecret and the variable in the same commit.**

> **Do not verify before pushing.** The Secret does not exist until the commit
> lands, so the mount is an empty directory and `manage.py check` fails — that is
> correct, not a fault. Verification is step 6. The check is only a *pre-commit*
> gate in the reverse direction: removing the SealedSecret, keeping the variable.

A certificate is public and needs no sealing on its own merits; it is sealed
anyway so every credential-shaped file follows one convention.

**5. Add the mail account in the Paperless UI** (Settings → Mail — runtime app
state, not GitOps):

| Field | Value |
|---|---|
| IMAP server | `127.0.0.1` |
| IMAP port | `1143` |
| IMAP security | **STARTTLS** |
| Username | your Proton address |
| Password | the generated password from `info` |

> **`127.0.0.1` is not a typo.** Bridge's certificate carries a single SAN,
> `IP:127.0.0.1`, and Paperless verifies hostnames unconditionally — the Service
> name fails the handshake even with the cert trusted. The `bridge` socat sidecar
> in the Paperless pod listens on `127.0.0.1:1143` and forwards to the Service.

**6. Verify**, after the push has landed and a new Paperless pod is Running. The
volume source changes `configMap` → `secret` in that commit, so the rollout
creates a fresh pod with the certificate mounted from the start.

```bash
kubectl get secret protonmail-bridge-cert -n paperless      # must exist first
kubectl exec deploy/paperless-app -n paperless -c app -- \
  ls -l /etc/ssl/protonmail/cert.pem                        # must be a file
kubectl exec deploy/paperless-app -n paperless -c app -- python manage.py check
```

`System check identified no issues` means the variable and the Secret agree.
Then end to end:

```bash
kubectl exec deploy/paperless-app -n paperless -c app -- \
  python -c "import ssl,imaplib; c=ssl.create_default_context(cafile='/etc/ssl/protonmail/cert.pem'); \
m=imaplib.IMAP4('127.0.0.1',1143); m.starttls(c); print(m.noop())"
```

| Result | Meaning |
|---|---|
| `('OK', [b'...'])` | trust, hostname and reachability are all correct |
| `CERTIFICATE_VERIFY_FAILED` | the SealedSecret is missing or stale |
| `IP address mismatch` | something is dialling a name instead of `127.0.0.1` |

## Onboard a device to Obsidian LiveSync

The server side is fully declarative, but the vault database, the E2EE passphrase and
the per-device configuration are all **client-side state that this repo does not hold**
(see `design/decisions/obsidian-livesync.md`). This is the procedure for both the first
device and every later one.

Plugin is **Self-hosted LiveSync** (vrtmrz), from Obsidian's Community Plugins.

Credentials:

```bash
mise exec -- kubectl get secret couchdb-admin-secret -n obsidian \
  -o jsonpath='{.data.COUCHDB_USER}' | base64 -d; echo
mise exec -- kubectl get secret couchdb-admin-secret -n obsidian \
  -o jsonpath='{.data.COUCHDB_PASSWORD}' | base64 -d; echo
```

URL is `https://obsidian.<domain>`. The vault currently lives in the database
`notes`. **Off-LAN this needs Netbird up first** — the hostname resolves to
`172.16.20.50`, which is internal with no port forwarding. On mobile a dropped VPN
shows up as sync stalling rather than a clear error.

**First device** (manual path — the wizard leads with a Setup URI you do not have yet):

1. `Welcome to Self-hosted LiveSync` notice → `I am setting this up for the first time`.
2. `Connection Method` → `Configure a remote manually` → `Proceed with manual configuration`.
3. `End-to-End Encryption` → enable it, set a strong vault passphrase, and **store it with
   the other recovery keys**. It is unrecoverable, it is not the Setup URI passphrase, and
   it is what stops the shared admin credential from being equivalent to the vault.
4. `Choose a synchronisation remote` → `CouchDB` → `Continue to CouchDB setup`.
5. Enter URL, username, password, database name.
6. `Create or connect to database and continue` — the credential is a server admin, so it
   may create the database.
7. `Restart and Initialise Server` → `I Understand, Overwrite Server`.
8. `No Synchronisation Settings Found` → `Use this device's settings` (expected for a new DB).
9. Acknowledge `All optional features are disabled`, leave Obsidian open until initialisation
   clears, then sync a test note.

**Every later device** — do not retype credentials, as a mismatched E2EE passphrase fails
confusingly. On a working device, command palette →
`Self-hosted LiveSync: Copy settings as a new Setup URI`, set a passphrase, copy it. Then on
the new device: install the plugin → welcome notice →
`I am adding a device to an existing synchronisation setup` → `Use a Setup URI (Recommended)`
→ paste URI + passphrase → `Test Settings and Continue` → `Restart and Fetch Data` →
`Overwrite all with remote files` for an empty vault.

> **Do not accept server changes offered by `Check server requirements`.** Everything it
> checks (`require_valid_user`, CORS origins, `max_document_size`, `max_http_request_size`)
> is already set declaratively by `couchdb/app/config-configmap.yml`, so the check should
> pass clean. Accepting a change writes it to `local.d/docker.ini`, which lives in the
> container filesystem and **not** on the PVC — it would vanish on the next pod restart and
> break sync later with no obvious cause. Anything genuinely missing belongs in the
> ConfigMap and a git push.

## Defragment etcd (`etcdDatabaseHighFragmentationRatio`)

etcd is copy-on-write (MVCC): auto-compaction reclaims old revisions *logically*
but never shrinks the on-disk file, so it grows to ~2× live data over time. All
three members replicate the same writes via Raft, so they fragment in lockstep
(the alert names one node, but all three are affected). This is **cosmetic** until
the file approaches etcd's ~2 GiB quota (default; not overridden in
`talconfig.yaml`) — at which point etcd goes read-only until defragged. Only
`defrag` returns free pages to the OS.

The `etcdDatabaseHighFragmentationRatio` alert is tuned to fire only when it
matters: the upstream rule guards on in-use bytes > 100 MiB (which flaps at our
scale), so it's disabled in the vm-stack HelmRelease and replaced by the
`etcd-custom` VMRule (`kubernetes/apps/monitoring/vm-stack/app/vmrules.yml`), which
fires only when the **allocated file** exceeds **1.5 GiB (75% of the 2 GiB quota)**
*and* is still < 50% in use. If you ever raise `quota-backend-bytes`, bump that
guard to match.

```bash
export TALOSCONFIG=kubernetes/talos/clusterconfig/talosconfig

# 1. Check IN USE % and find the LEADER
mise exec -- talosctl -n 172.16.20.11,172.16.20.12,172.16.20.13 etcd status

# 2. Confirm there is no NOSPACE alarm (empty output = clean)
mise exec -- talosctl -n 172.16.20.11,172.16.20.12,172.16.20.13 etcd alarm list

# 3. Defrag ONE node at a time — followers first, LEADER LAST (keeps quorum 2/3).
#    Each defrag briefly blocks that member's reads/writes (sub-second at our size).
mise exec -- talosctl -n <follower-1> etcd defrag
mise exec -- talosctl -n <follower-2> etcd defrag
mise exec -- talosctl -n <leader>     etcd defrag

# 4. If a NOSPACE alarm was set (DB hit the quota), clear it AFTER defragging:
mise exec -- talosctl -n 172.16.20.11,172.16.20.12,172.16.20.13 etcd alarm disarm
```

Each member should drop back to ~100% in-use after its defrag. This is an
operational action — nothing to commit.
