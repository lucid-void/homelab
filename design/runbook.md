# Runbook

Operational procedures for the `homelab-k8s` Kubernetes cluster.

**This file is large. Jump to the one `##`/`###` section you need — it is written to be
read a section at a time, never front to back.**

## Contents

- [Prerequisites (one-time, workstation)](#prerequisites-one-time-workstation)
- [Bootstrap — New Cluster from Zero](#bootstrap--new-cluster-from-zero) — Phases 1-12,
  in order: Talos secrets, talconfig, node configs, Packer template, Tofu VMs, apply
  configs, etcd bootstrap, kubeconfig, Cilium + Sealed Secrets, key backup, Flux
- [Ongoing Operations](#ongoing-operations) — patch machine config, grow node disks,
  upgrade Talos / Kubernetes / Flux, add a Secret, add an application, force
  reconciliation, re-run `gotify-bootstrap`, Proxmox SSO, Proton Mail Bridge, Obsidian
  LiveSync onboarding, defragment etcd
- [Planned Maintenance Shutdown](#planned-maintenance-shutdown) — shut down, start back up
- [Recovery Procedures](#recovery-procedures) — **Gitea down: point Flux at GitHub**,
  **Gitea restored from backup**, rebuild a CNPG replica, recreate one or
  all control planes, **restore etcd from a snapshot**, **restore an application backup
  from a given date**, the restore drill failed, rebuild the paperless search index, etcd force-new-cluster
- [Troubleshooting](#troubleshooting) — node not joining, Flux reconciliation failures,
  SealedSecret not decrypting, Cilium connectivity, CNPG pod stuck, stale
  VolumeAttachment, PVC stuck Terminating, `gotify-bootstrap` immutable field error

## Prerequisites (one-time, workstation)

Every tool below is managed by mise (`mise.toml`) and is **not** on `PATH` — there is
nothing to install and no `brew` on this workstation. Nothing is pinned yet: every entry
in `mise.toml` currently floats on `latest`, so check versions before relying on them —
`talosctl` in particular should match `talosVersion` in `kubernetes/talos/talconfig.yaml`.
Invoke each one through mise:

```bash
mise install                      # once, to materialise the tools
mise exec -- talosctl version
mise exec -- kubectl|flux|kubeseal|talhelper|helm|helmfile|kubeconform|sops|age
```

Commands in this runbook are mostly written bare for readability (`talosctl`, `kubectl`,
`helmfile`, `talhelper`, `sops`, `kubeseal`, `flux`, …); each must be prefixed with
`mise exec --` (or run inside `mise exec -- $SHELL`).

---

## Bootstrap — New Cluster from Zero

Phases are ordered — each depends on the previous.

### Phase 1 — Talos cluster secrets (once only)

```bash
cd kubernetes/talos/
talhelper gensecret > talsecret.sops.yaml
sops -e -i talsecret.sops.yaml
git add talsecret.sops.yaml && git commit -m "feat(talos): cluster secrets"
```

If lost, the cluster must be rebuilt from scratch.

### Phase 2 — Review talconfig.yaml

`kubernetes/talos/talconfig.yaml` defines nodes, Talos/k8s versions, cluster settings, and Talos extensions. Verify `talosVersion` and `kubernetesVersion` before proceeding.

### Phase 3 — Generate node configs

```bash
cd kubernetes/talos/
talhelper genconfig
# outputs to clusterconfig/ (gitignored — always regenerated from talsecret.sops.yaml)
```

After generation, get the schematic ID for Packer:
```bash
grep "metal-installer" clusterconfig/homelab-k8s-cp-1.yaml
# → factory.talos.dev/metal-installer/<schematic-id>:v1.x.y
```
Update `talos_schematic_id` in `infra/packer/Talos/talos-base.pkr.hcl` to match.

### Phase 4 — Build Talos Packer template

```bash
just build-talos-template
# downloads Talos ISO to Proxmox local storage, creates template VM 9001
```

Run once per Talos version/schematic change.

### Phase 5 — Provision VMs (Tofu)

Add static DHCP leases on UDM SE for these MACs before running:

| Node | MAC | IP |
|---|---|---|
| cp-1 | `BC:24:11:01:20:00` | 172.16.20.11 |
| cp-2 | `BC:24:11:01:21:00` | 172.16.20.12 |
| cp-3 | `BC:24:11:01:22:00` | 172.16.20.13 |
| llm-1 | `BC:24:11:01:23:00` | 172.16.20.14 |

```bash
just plan && just apply
```

VMs boot into maintenance mode. Talos API reachable on port 50000 (unauthenticated).

### Phase 6 — Apply Talos machine configs

Apply each node's config at its own address — the static DHCP leases from Phase 5 mean
the nodes already hold these IPs on first boot:

```bash
talosctl apply-config \
  --nodes 172.16.20.11 --endpoints 172.16.20.11 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-1.yaml

talosctl apply-config \
  --nodes 172.16.20.12 --endpoints 172.16.20.12 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml

talosctl apply-config \
  --nodes 172.16.20.13 --endpoints 172.16.20.13 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-3.yaml

talosctl apply-config \
  --nodes 172.16.20.14 --endpoints 172.16.20.14 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-llm-1.yaml
```

First apply requires `--insecure` (no PKI yet — talhelper adds this automatically on first run). Each node reboots with its config; static IP becomes permanent after reboot.

### Phase 7 — Bootstrap etcd (once, one node only)

```bash
talosctl bootstrap \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

**Run exactly once.** Re-running corrupts etcd. The other two CPs join automatically.

```bash
talosctl health \
  --nodes 172.16.20.11,172.16.20.12,172.16.20.13 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

### Phase 8 — kubeconfig

```bash
talosctl kubeconfig \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.10 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
# merges into ~/.kube/config; API server endpoint is the VIP

kubectl get nodes   # STATUS: NotReady — expected (no CNI yet)
```

### Phase 9 — Bootstrap Cilium + Sealed Secrets

**Restoring an existing cluster:** Restore the Sealed Secrets key **before** running helmfile so the controller can decrypt existing SealedSecrets in git:

```bash
sops -d /mnt/backups/keys/sealed-secrets-key.sops.yaml | kubectl apply -f -
```

`/mnt/backups` is the workstation's mount of the Synology `backups` share
(`/volume2/backups` on the NAS); how that mount is set up is not documented yet (tracked
in `design/TODO.md`).

**New cluster (fresh install):** skip the above.

```bash
helmfile --file kubernetes/bootstrap/helmfile.yml apply --skip-diff-on-install --suppress-diff
```

This installs in order: prometheus-operator-crds → Cilium → Spegel → Sealed Secrets.

Wait for nodes Ready:
```bash
until kubectl wait --for=condition=Ready nodes --all --timeout=600s; do sleep 10; done
kubectl get nodes
```

### Phase 10 — Back up the Sealed Secrets key

**Do this immediately after install.** Without this, the cluster is unrecoverable if rebuilt.

```bash
kubectl get secret -n kube-system \
  -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o yaml > /tmp/ss-key.yaml

sops -e /tmp/ss-key.yaml > /mnt/backups/keys/sealed-secrets-key.sops.yaml
shred -u /tmp/ss-key.yaml
```

Cache the public cert:
```bash
kubeseal --fetch-cert \
  --controller-name=sealed-secrets-controller \
  --controller-namespace=kube-system \
  > kubernetes/flux/pub-cert.pem

git add kubernetes/flux/pub-cert.pem
git commit -m "feat(k8s): sealed-secrets public cert"
git push
```

### Phase 11 — Install Flux

```bash
kubectl create namespace flux-system
kubectl apply -f kubernetes/bootstrap/flux/github-deploy-key.sealed.yml
kubectl apply -k kubernetes/bootstrap/flux
kubectl apply -f kubernetes/flux/vars/cluster-secrets.sealed.yml
kubectl apply -f kubernetes/flux/vars/cluster-settings.yml
kubectl apply -k kubernetes/flux/config
# Gitea does not exist yet: fetch the first revision from GitHub instead
kubectl -n flux-system patch gitrepository home-kubernetes --type merge \
  -p '{"spec":{"url":"ssh://git@github.com/lucid-void/Homelab.git","secretRef":{"name":"github-deploy-key"}}}'
```

The first `cluster` reconcile re-applies `cluster.yml`, which points the source back at
Gitea. That is expected: the fetch fails while Gitea is missing, and Flux keeps
applying the GitHub revision it already has, Gitea included. Restore Gitea's data
(`### Restore an application backup from a given date`), then follow
`### Gitea restored from backup` before Flux fetches from it.

Watch Flux come up:
```bash
flux get kustomizations --watch
```

### Phase 12 — Infrastructure reconciles

FluxCD applies resources in `dependsOn` order. All operators, StorageClasses, and apps deploy automatically.

Wait for Sealed Secrets controller (needed before apps can start):
```bash
kubectl wait deployment sealed-secrets-controller \
  -n kube-system --for=condition=Available --timeout=3m
```

Watch full reconciliation:
```bash
flux get kustomizations --watch
kubectl get pods -A --watch
```

---

## Ongoing Operations

### Patch Talos machine config

```bash
# edit talconfig.yaml as needed
talhelper genconfig

# apply to all nodes (reboots only if required)
talhelper apply

# or target a single node
talosctl apply-config \
  --nodes 172.16.20.12 \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --mode=auto
```

### Grow the node disks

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

3. **Roll the nodes one at a time**, waiting for `Ready` + etcd 3/3 between each:
   ```bash
   export TALOSCONFIG=$PWD/kubernetes/talos/clusterconfig/talosconfig
   for n in 172.16.20.11 172.16.20.12 172.16.20.13; do
     talosctl -n $n reboot
     # wait for the node to come back Ready before continuing
     kubectl wait --for=condition=Ready node/<name> --timeout=10m
     talosctl -n 172.16.20.11 etcd members     # expect 3
   done
   ```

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

### Upgrade Talos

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

### Upgrade Kubernetes

Run after all nodes are on the new Talos version:

```bash
talosctl upgrade-k8s \
  --nodes 172.16.20.11 \
  --to <new-k8s-version> \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

Update `kubernetesVersion` in `talconfig.yaml` after upgrading.

### Upgrade Flux

Flux upgrades itself. Both pinned versions must be bumped **together**, or the
bootstrap path drifts from the running cluster:

| File | What it drives |
|---|---|
| `kubernetes/flux/config/flux.yml` | `OCIRepository` tag — the running cluster |
| `kubernetes/bootstrap/flux/kustomization.yml` | `?ref=` — only used when bootstrapping from zero |

The `flux` Kustomization then applies the new manifests over the live controllers.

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

### Add a New Secret

```bash
# Write plaintext, seal, delete plaintext, commit
kubeseal --cert kubernetes/flux/pub-cert.pem \
  --format yaml < /tmp/new-secret.yaml \
  > kubernetes/apps/<namespace>/<app>/app/<name>-sealed.yml

shred -u /tmp/new-secret.yaml
git add kubernetes/apps/<namespace>/<app>/app/<name>-sealed.yml
git push
```

### Add a New Application

See `design/docs/gitops.md` — Adding a New Application section.

### Force Flux Reconciliation

```bash
flux reconcile kustomization cluster --with-source
flux reconcile kustomization <app-name>
```

### Re-run gotify-bootstrap (after Gotify DB reset)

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

### Configure Proxmox SSO via Keycloak OIDC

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

Until 2026-09-21 this was a separate three-key `proxmox-oidc-secret` bundle in the
`auth` namespace; it was dropped with Zitadel because it duplicated a credential that
already lives beside every other Keycloak client.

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

### Bootstrap Proton Mail Bridge (one-time, and after a vault loss)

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

### Onboard a device to Obsidian LiveSync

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

### Defragment etcd (`etcdDatabaseHighFragmentationRatio`)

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

---

## Planned Maintenance Shutdown

Full power-down for hardware work (cabling, NAS fans, Proxmox host maintenance).
etcd lives on each node's **local Talos disk** (the Proxmox VM disk), not the NAS — so a
clean Talos shutdown is all that's needed to protect cluster state. etcd data is only ever
at risk if a node's `EPHEMERAL`/`STATE` partition is wiped. **Do not `talosctl reset` or
`tofu destroy` these nodes — only shut them down.**

### Shut down

Bring the **cluster down before the NAS**. CNPG Postgres data is on `nfs-client` (the
Synology `kubernetes.nfs` share), so this order lets Postgres checkpoint cleanly while NFS
is still mounted.

```bash
# Halts all four nodes concurrently: stops pods (SIGTERM + grace),
# unmounts volumes, flushes + stops etcd, powers off the VM.
mise exec -- talosctl shutdown \
  --nodes 172.16.20.11,172.16.20.12,172.16.20.13,172.16.20.14 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

A *shutdown* does **not** call etcd `MemberRemove` — the 3-member list is preserved on
disk, so the nodes simply re-form quorum on next boot. No bootstrap or `force-new-cluster`
needed afterward.

- **No cordon/drain** — pointless for a full shutdown, and the CNPG PodDisruptionBudget
  blocks eviction anyway.
- If `clusterconfig/` isn't present, run `mise exec -- talhelper genconfig` in
  `kubernetes/talos/` first.

Then power off the Synology and do the hardware work.

**On a power cut this is meant to happen by itself, but the current UPS can't carry the load, so
for now expect a hard crash (see `design/decisions/ups.md`):** after 2 min on battery the NUT Pi (172.16.20.7)
shuts down the cluster, then the Synology and Proxmox, then itself and the UPS output. See
`design/decisions/ups.md`. For planned work that pulls the UPS's own mains plug, expect that
sequence to run. For planned work on the Pi itself, the UPS is unmonitored: nothing shuts down
cleanly if mains fails meanwhile.

### Start back up

Startup is automatic — the bootstrap phases above are only for a from-zero rebuild.

The VM resource (`infra/terraform/kubernetes.tf`) does not set `on_boot`, and the
`bpg/proxmox` provider defaults it to `true`. So:

| What you powered off | Restart |
|---|---|
| VMs only (Proxmox host stayed up) | Stay off — start manually: `qm start 2020 2021 2022 2014`, or Proxmox UI |
| The whole Proxmox host | VMs autostart with the host → Talos boots → etcd quorum recovers → kubelet → Flux reconciles |

**Bring the NAS up before the cluster.** Proxmox can't sequence its VM startup against the
external Synology, so if the cluster boots first, CNPG and NFS-backed apps crashloop until
NFS is serving, then self-heal (etcd/Talos itself is on local disk and unaffected). Either
power the NAS on first, or add a blind `startup { up_delay = N }` block in `kubernetes.tf`
to delay the VMs after host boot.

Verify after boot:

```bash
mise exec -- talosctl health \
  --nodes 172.16.20.11,172.16.20.12,172.16.20.13 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
mise exec -- kubectl get nodes
mise exec -- flux get kustomizations
```

---

## Recovery Procedures

### Gitea down: point Flux at GitHub

Flux fetches from the in-cluster Gitea. While Gitea is down it keeps applying the last
revision it fetched, so this is only needed to deploy a fix (often the fix for Gitea),
or when source-controller restarted and lost its artifact.

```bash
flux suspend kustomization cluster   # or it re-applies cluster.yml and flips back
kubectl -n flux-system patch gitrepository home-kubernetes --type merge \
  -p '{"spec":{"url":"ssh://git@github.com/lucid-void/Homelab.git","secretRef":{"name":"github-deploy-key"}}}'
flux reconcile source git home-kubernetes
```

Push the fix straight to GitHub `main` (the one exception to "never push to GitHub").
Once Gitea is healthy, bring it level first: `git push gitea origin/main:main`, which
must fast-forward. Then `flux resume kustomization cluster`, which restores the Gitea
URL from git.

### Gitea restored from backup

A restored Gitea holds `main` as of the backup, older than GitHub. Two things then go
wrong unless GitHub's `main` is pushed into it first: Flux rolls the cluster back to the
old revision, and the push mirror force-pushes the old `main` over GitHub, deleting
every newer commit there.

1. Before Gitea takes traffic, open `lucid-void/homelab` → Settings → Repository →
   Push Mirror and delete the mirror (re-add it at step 3).
2. `git fetch origin main && git push gitea origin/main:main` (a fast-forward).
3. Re-add the push mirror (`design/decisions/gitea.md`), press Synchronize now, and
   check both `git ls-remote` SHAs match.

### Rebuild a CNPG replica that cannot rejoin (pg_rewind deadlock)

Symptom: one instance never goes Ready, the `Cluster` sits on
`Instance Status Extraction Error: HTTP communication issue`, and the replica logs

```
pg_rewind: error: could not find common ancestor of the source and target cluster's timelines
```

Its data directory is unrecoverable — repeated crash/promote cycles advanced the
primary's timeline past any shared ancestor. **This deadlocks image rollouts:** CNPG
will not roll pods while it cannot read every instance's status, so a bad-image fix
committed to git applies to `status.image` and then goes nowhere. Check with
`kubectl get cluster postgres -n postgres -o jsonpath='{.status.image}'` — if that
already shows the good tag but the pods do not, this is why.

Confirm which copy is authoritative first (higher timeline + higher NextXID wins, and it
should be `currentPrimary`):

```bash
mise exec -- kubectl get cluster postgres -n postgres \
  -o jsonpath='{.status.instancesReportedState}{"\n"}'
```

Then rebuild the replica. **Order matters, and both steps are required:**

```bash
# 1. Move PGDATA aside from INSIDE the pod. Renaming, not deleting, keeps a fallback.
#    Safe because the replica's postmaster is already down (no socket in /controller/run).
mise exec -- kubectl exec -n postgres postgres-2 -c postgres -- \
  mv /var/lib/postgresql/data/pgdata /var/lib/postgresql/data/pgdata.broken

# 2. Delete BOTH the pod and the PVC. The PVC is what matters: CNPG only runs
#    pg_basebackup from a `<cluster>-<n>-join` Job, and it only creates that Job when
#    the instance's PVC is ABSENT. Emptying PGDATA alone does NOT trigger it — the
#    instance manager just dies on `stat .../pgdata: no such file or directory`.
mise exec -- kubectl delete pod postgres-2 -n postgres --wait=false
mise exec -- kubectl delete pvc postgres-2 -n postgres --wait=false

# 3. Watch the join Job, then the primary roll
mise exec -- kubectl get jobs -n postgres -w    # postgres-2-join → Complete
mise exec -- kubectl get cluster postgres -n postgres -w
```

Step 1 is load-bearing and is the non-obvious part. `nfs-client` derives its share path
from `<namespace>-<pvcname>` (`idTemplate` in the democratic-csi values) and the class is
`Retain`, so the **recreated PVC re-adopts the exact same directory**. Skip the
rename and `pg_basebackup` finds a populated PGDATA and you are back where you started.
Same trap as the Gitea valkey rebuild; see `design/docs/storage.md`.

The first join attempt may `Error` if the primary crashes mid-basebackup — the Job
retries on its own. At ~500 MB the basebackup takes seconds, so it completes even
between crashes of a sick primary. Once the replica is Ready the cluster reaches
`Cluster in healthy state` and CNPG immediately performs the deferred primary update —
with `primaryUpdateMethod: switchover` that is a switchover to the fresh replica, so the
primary may now be the other pod.

Verify before cleaning up, then reclaim the space:

```bash
mise exec -- kubectl exec -n postgres postgres-1 -c postgres -- psql -U postgres -xtAc \
  "select application_name, state, replay_lag, sent_lsn, replay_lsn from pg_stat_replication;"
# want: state=streaming, sent_lsn == replay_lsn, sub-second replay_lag

mise exec -- kubectl exec -n postgres postgres-2 -c postgres -- \
  rm -rf /var/lib/postgresql/data/pgdata.broken
```

The old PV is left `Released` (reclaim policy `Retain`) and holds no unique data once
the directory is re-adopted; deleting that PV object is optional housekeeping.

### Recreate one control plane (cluster has quorum)

With 3 CPs, losing one keeps etcd quorum. Cluster continues running throughout.

```bash
# 1. Reprovision via Tofu (review the plan before applying)
just plan && just apply

# 2. Apply Talos config to rebuilt node (--insecure: no PKI on fresh VM)
talosctl apply-config \
  --nodes 172.16.20.12 --insecure \
  --file kubernetes/talos/clusterconfig/homelab-k8s-cp-2.yaml

# 3. Node contacts existing etcd and rejoins automatically
kubectl get nodes --watch   # NotReady → Ready
```

### Recreate all control planes (full cluster wipe)

Only if all three CPs are lost simultaneously. The `llm-1` worker is reprovisioned and
configured by the same `just plan && just apply` / `talhelper apply` steps, and rejoins as
a worker once the control plane is up.

```bash
# 1. Reprovision all four VMs — cp-1/2/3 and llm-1 (review the plan before applying)
just plan && just apply

# 2. Apply configs to all nodes (the three CPs and llm-1)
talhelper apply

# 3. Re-bootstrap etcd (ONE node only)
talosctl bootstrap \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig

# 4. Get fresh kubeconfig
talosctl kubeconfig \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.10 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig

# 5. Restore Sealed Secrets key (before Flux reconciles SealedSecrets)
sops -d /mnt/backups/keys/sealed-secrets-key.sops.yaml | kubectl apply -f -

# 6. Bootstrap Cilium + Sealed Secrets (Phase 9)
helmfile --file kubernetes/bootstrap/helmfile.yml apply --skip-diff-on-install --suppress-diff

# 7. Install Flux (Phase 11)
kubectl create namespace flux-system
kubectl apply -f kubernetes/bootstrap/flux/github-deploy-key.sealed.yml
kubectl apply -k kubernetes/bootstrap/flux
kubectl apply -f kubernetes/flux/vars/cluster-secrets.sealed.yml
kubectl apply -f kubernetes/flux/vars/cluster-settings.yml
kubectl apply -k kubernetes/flux/config

# Flux reconciles everything; controller uses restored Sealed Secrets key
```

This rebuilds the cluster **from git**, which is the primary recovery path — every
manifest is in this repo, so Flux reconstructs the workloads. It does *not* restore
etcd itself. Use the snapshot path below only when you need in-cluster state that
git does not hold.

### Restore etcd from a snapshot

The `kube-system/etcd-snapshot` CronJob uploads a daily `talosctl etcd snapshot` to
`rclone:filen:backups/restic/etcd-snapshot` (30-day retention). Restoring it replaces
cluster state wholesale, so prefer the rebuild-from-git path above unless you
specifically need resources that were never in git.

```bash
# 1. Pull the snapshot out of restic (run anywhere with the restic + rclone creds;
#    RESTIC_PASSWORD / RESTIC_REPOSITORY match kube-system/restic-secret)
export RESTIC_REPOSITORY=rclone:filen:backups/restic/etcd-snapshot
restic snapshots                       # pick the one you want
restic restore <snapshot-id> --target /tmp/etcd-restore
# → /tmp/etcd-restore/tmp/etcd.snap

# 2. Reprovision the VMs and apply Talos configs, but DO NOT run talosctl bootstrap
#    (review the plan before applying)
just plan && just apply
talhelper apply

# 3. Bootstrap the single node directly from the snapshot instead
talosctl bootstrap \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.11 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --recover-from /tmp/etcd-restore/tmp/etcd.snap

# 4. Continue from step 4 of the full-wipe procedure (kubeconfig onwards)
```

`--recover-from` replaces the plain `talosctl bootstrap` in step 3 of the full wipe —
running both re-initialises etcd and discards the snapshot.

> **Untested.** No etcd snapshot has been restore-tested end-to-end (TODO.md →
> Planned, "No backup has ever been restore-tested end-to-end"). Treat the steps above
> as the intended procedure, not a verified one.

### Restore an application backup from a given date

Every nightly run writes an independent point-in-time restic snapshot, so any retained
day can be restored on its own. Retention per repo is **30 dailies, then one per month
for 12 months** — so "3 days ago" and "5 days ago" are distinct restore points, but
beyond 30 days you land on whatever day of that month the monthly happened to keep.

Restore reads the repo directly and touches nothing in the cluster, so it is safe to
run against a live system as long as you restore to a scratch `--target`.

```bash
# Find the backup-tools tag the backup CronJobs currently use, and substitute it
# for <tag> below (use the one in the manifest of the app you are restoring).
grep -rho 'backup-tools:[^" ]*' kubernetes/apps | sort -u

# Run inside a throwaway pod that already has the repo credentials mounted.
# Swap the namespace/secret names for the app you want (repo = one per job).
mise exec -- kubectl run restic-restore -n paperless --rm -it --restart=Never \
  --image=ghcr.io/lucid-void/backup-tools:<tag> \
  --overrides='{"spec":{"securityContext":{"runAsUser":65534,"fsGroup":65534},
    "containers":[{"name":"r","image":"ghcr.io/lucid-void/backup-tools:<tag>",
    "stdin":true,"tty":true,"command":["/bin/bash"],
    "envFrom":[{"secretRef":{"name":"restic-secret"}}],
    "env":[{"name":"RCLONE_CONFIG","value":"/rclone-config/rclone.conf"},
           {"name":"HOME","value":"/tmp"}],
    "volumeMounts":[{"name":"rc","mountPath":"/rclone-config","readOnly":true}]}],
    "volumes":[{"name":"rc","secret":{"secretName":"rclone-secret","defaultMode":288}}]}}'

# then, inside the pod:
restic snapshots                          # list every restore point with its date
restic restore <snapshot-id> --target /tmp/r     # whole snapshot
restic restore <snapshot-id> --target /tmp/r --include /db/paperless.pgdump  # just the DB
```

`restic restore latest --time "2026-07-15 04:00:00"` picks the newest snapshot at or
before a timestamp, which is easier than copying an ID. `restic dump <id> <path>` streams
a single file to stdout — handy for piping a `.pgdump` straight into `pg_restore`.

> **`HOME=/tmp` is required.** The image runs as uid 65534 with a non-writable `/`, and
> restic aborts its cache setup otherwise, with
> `unable to open cache: mkdir /.cache: permission denied`.
> Note also that `backup-tools` has **no `python3`** (`jq` is present
> from image v1.1.0 onward; older tags lack it), and its `find` is busybox (no
> `-printf`, no `-readable`).

> **Untested in place.** The weekly restore drill restores Keycloak, Gitea and Immich
> to scratch and boots them ("The restore drill failed" below); no application has
> been restored **into production**, and no other app has been restore-tested at all
> (TODO.md → Planned, "Restore-test one backup end to end").

> **Obsidian/CouchDB restores have two extra constraints.** The snapshot holds CouchDB
> *shard files*, not markdown — restoring produces a database, and the vault only comes
> back once a client re-syncs from it. And the shards are keyed by erlang node name, so
> the restored CouchDB must run with the **same `NODENAME` (`127.0.0.1`)** as the one
> that wrote them; a different value reads as an empty database. Restore into
> `/opt/couchdb/data` with couchdb scaled to 0, then scale back up.

### The restore drill failed

The weekly drill (`design/decisions/backups.md`, "Restore drill") reports to Gotify.
Start from the title of the message; the body carries the last ten log lines.

| Gotify title | Meaning | First step |
|---|---|---|
| `Restore drill: restore ✗` | Stage 1 could not pull from Filen, or the newest snapshot is over 48 h old | Check last night's backup of the app the log names; a stale snapshot means the **backup** is failing |
| `Restore drill: sso ✗` | Keycloak or Gitea did not boot on the restored data, or the login / repository check failed | Read the body: `login stopped at:` names the page it got stuck on |
| `Restore drill: immich ✗` | Immich did not boot, or a sampled photo does not match the database | Read the body: `checksum mismatch:` names the file |
| `ISOLATION BROKEN` in an `sso ✗` / `immich ✗` body | A boot pod could reach the internet, the Kubernetes API or cluster DNS; it stopped before any login | Check `networkpolicy.yml` and `kubectl get cnp -n restore-drill`; do not re-run until the policy is fixed |
| `… stale — bump the image` | The drill's pinned image is older than production; nothing was tested | Raise the tag and the matching `*_IMAGE_VERSION` env in `cronjob-sso.yml` / `cronjob-immich.yml` |
| alert `RestoreDrillNotPassing` / `RestoreDrillNeverPassed` | No ✓ for 9 days | `kubectl get cronjob,job -n restore-drill` — is it suspended, or failing before it can report? |

Re-run by hand, in order — the boot jobs refuse to start unless `drill-restore` finished
the same day, and `drill-immich` wipes the scratch volume when it ends:

```bash
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-restore drill-restore-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-restore-manual        # wait for "READY written"
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-sso drill-sso-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-sso-manual -c driver
mise exec -- kubectl -n restore-drill create job --from=cronjob/drill-immich drill-immich-manual
mise exec -- kubectl -n restore-drill logs -f job/drill-immich-manual -c driver
```

Each app runs as its own container in the boot pod, so its log is one `-c` away:
`-c keycloak`, `-c gitea`, `-c load-sso`, `-c fsck`, `-c immich-server`, `-c load-immich`,
`-c postgres`. A boot pod that fails in an init container (`load-sso`, `load-immich`)
never starts its driver; the loader reports to Gotify itself. A failed run's pod and logs
stay for a week (until the next scheduled run).

Common causes that are **not** a broken backup:

- **`login stopped at:` a Keycloak page** — the `restore-drill` user's password was
  rotated, a required action was added to it, or it was removed from the Gitea `user`
  group. The fix is in Keycloak, and the drill passes once a backup taken after the fix
  is restored.
- **`the drill-user Secret is missing`** — `drill-user-sealed.yml` is not in the
  kustomization.
- **`no restore from today`** — a boot job ran without `drill-restore` that day.
- **Mirrored `restic-*` Secrets are empty** — Reflector's hourly resync has not run
  since the namespace was created; wait for it.

### Rebuild the paperless search index

`paperless-backup` deliberately excludes `/data/index` — it is the derived full-text
search index, not source data. After restoring a paperless snapshot, rebuild it:

```bash
mise exec -- kubectl exec -n paperless deploy/paperless-app -c app -- \
  document_index reindex
```

Until that runs, documents are present and readable but full-text search returns
nothing. The classification model (`/data/classification_model.pickle`) *is* in the
snapshot, but also regenerates on its own schedule, so a stale one is harmless.

### etcd force-new-cluster (quorum already broken)

If etcd has lost quorum, pick the node with the most recent data. Add a temporary patch in `talconfig.yaml` for that node:

```yaml
patches:
  - |-
    cluster:
      etcd:
        extraArgs:
          force-new-cluster: "true"
```

Apply, wait for it to be healthy, then wipe EPHEMERAL on the other nodes so they rejoin:

```bash
talosctl reset --system-labels-to-wipe EPHEMERAL \
  --nodes 172.16.20.12,172.16.20.13 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig \
  --reboot
```

After they rejoin, remove the `force-new-cluster` patch, regenerate, and apply.

---

## Troubleshooting

### Node not joining

```bash
talosctl dmesg --nodes <ip> --talosconfig kubernetes/talos/clusterconfig/talosconfig | tail -20
talosctl service ext-netbird --nodes <ip> --talosconfig kubernetes/talos/clusterconfig/talosconfig
```

### Flux reconciliation failures

```bash
flux get all -A
flux logs --level=error
flux get kustomizations   # look for False/Unknown ready state
```

### SealedSecret not decrypting

```bash
kubectl describe sealedsecret <name> -n <namespace>
kubectl logs -n kube-system -l app.kubernetes.io/name=sealed-secrets
```

Common causes: wrong namespace in the template, cluster rebuilt without restoring the key.

### Cilium connectivity

```bash
cilium status
cilium connectivity test
kubectl get ciliumnodes -o wide   # all INTERNALIP must be 172.16.20.x (not 100.80.x.x)
kubectl get endpointslices -n default   # all endpoints must be 172.16.20.x
```

### CNPG pod stuck

```bash
kubectl get cluster -n postgres
kubectl describe cluster postgres -n postgres
kubectl logs -n postgres -l cnpg.io/cluster=postgres -c postgres
```

### Stale VolumeAttachment blocking pod scheduling

```bash
kubectl get volumeattachments
kubectl delete volumeattachment <name>
```

Occurs after failed Job pods that mounted PVCs.

### PVC stuck in Terminating

```bash
kubectl patch pvc <name> -n <namespace> -p '{"metadata":{"finalizers":null}}'
```

### Gotify-bootstrap Job immutable field error

Should no longer happen — the Kustomization sets `force: true`, so Flux deletes
and recreates the Job when its spec changes. If a Job in another namespace hits
`field is immutable`, the manual escape is the same shape:
```bash
kubectl delete job <name> -n <namespace>
flux reconcile kustomization <name>
```
