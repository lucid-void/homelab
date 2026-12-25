# Runbook: Bootstrap — New Cluster from Zero

One job: build a new cluster from nothing, phases 1–12 in order. Tools and conventions: [CONTEXT.md](CONTEXT.md).

## Contents

- [Phase 1 — Talos cluster secrets (once only)](#phase-1--talos-cluster-secrets-once-only)
- [Phase 2 — Review talconfig.yaml](#phase-2--review-talconfigyaml)
- [Phase 3 — Generate node configs](#phase-3--generate-node-configs)
- [Phase 4 — Build Talos Packer template](#phase-4--build-talos-packer-template)
- [Phase 5 — Provision VMs (Tofu)](#phase-5--provision-vms-tofu)
- [Phase 6 — Apply Talos machine configs](#phase-6--apply-talos-machine-configs)
- [Phase 7 — Bootstrap etcd (once, one node only)](#phase-7--bootstrap-etcd-once-one-node-only)
- [Phase 8 — kubeconfig](#phase-8--kubeconfig)
- [Phase 9 — Bootstrap Cilium + Sealed Secrets](#phase-9--bootstrap-cilium--sealed-secrets)
- [Phase 10 — Back up the Sealed Secrets key](#phase-10--back-up-the-sealed-secrets-key)
- [Phase 11 — Install Flux](#phase-11--install-flux)
- [Phase 12 — Infrastructure reconciles](#phase-12--infrastructure-reconciles)

Phases are ordered — each depends on the previous.

## Phase 1 — Talos cluster secrets (once only)

```bash
cd kubernetes/talos/
talhelper gensecret > talsecret.sops.yaml
sops -e -i talsecret.sops.yaml
git add talsecret.sops.yaml && git commit -m "feat(talos): cluster secrets"
```

If lost, the cluster must be rebuilt from scratch.

## Phase 2 — Review talconfig.yaml

`kubernetes/talos/talconfig.yaml` defines nodes, Talos/k8s versions, cluster settings, and Talos extensions. Verify `talosVersion` and `kubernetesVersion` before proceeding.

## Phase 3 — Generate node configs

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

## Phase 4 — Build Talos Packer template

```bash
just build-talos-template
# downloads Talos ISO to Proxmox local storage, creates template VM 9001
```

Run once per Talos version/schematic change.

## Phase 5 — Provision VMs (Tofu)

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

## Phase 6 — Apply Talos machine configs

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

## Phase 7 — Bootstrap etcd (once, one node only)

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

## Phase 8 — kubeconfig

```bash
talosctl kubeconfig \
  --nodes 172.16.20.11 \
  --endpoints 172.16.20.10 \
  --talosconfig kubernetes/talos/clusterconfig/talosconfig
# merges into ~/.kube/config; API server endpoint is the VIP

kubectl get nodes   # STATUS: NotReady — expected (no CNI yet)
```

## Phase 9 — Bootstrap Cilium + Sealed Secrets

**Restoring an existing cluster:** Restore the Sealed Secrets key **before** running helmfile so the controller can decrypt existing SealedSecrets in git:

```bash
sops -d /mnt/Homelab/_keys/sealed-secrets-key.sops.yaml | kubectl apply -f -
```

`/mnt/Homelab` is the workstation's mount of the Synology `Homelab` share, configured in the
`nixos-dotfiles` repo.

**New cluster (fresh install):** skip the above.

```bash
helmfile --file kubernetes/bootstrap/helmfile.yml apply --skip-diff-on-install --suppress-diff
```

This installs in order: prometheus-operator-crds → Cilium → Spegel → Sealed Secrets →
flux-operator (into `flux-system`, which it creates). flux-operator installs no Flux yet:
that happens when Phase 11 applies the `FluxInstance`. Flux adopts both the release and
the instance once it runs (`kubernetes/apps/flux-system/flux-operator/`).

Wait for nodes Ready:
```bash
until kubectl wait --for=condition=Ready nodes --all --timeout=600s; do sleep 10; done
kubectl get nodes
```

## Phase 10 — Back up the Sealed Secrets key

**Do this immediately after install.** Without this, the cluster is unrecoverable if rebuilt.

Run it in the repo checkout that holds `recovery.key`, in bash or zsh. It prints the number of
keys in the new file: expect 1 or more (details: `design/docs/secrets.md`, "Backing Up the
Controller Key").

```bash
(
  set -euo pipefail
  umask 077
  dir=/mnt/Homelab/_keys
  kubectl get secret -n kube-system \
    -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml |
    sops -e --filename-override sealed-secrets-key.sops.yaml /dev/stdin > $dir/new.sops.yaml
  sops -d $dir/new.sops.yaml | grep -c '^ *kind: Secret$'
  mv $dir/new.sops.yaml $dir/sealed-secrets-key.sops.yaml
)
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

> During a rebuild `git push` reaches GitHub, which the Gitea push mirror later
> overwrites. Push these commits to Gitea as soon as it exists, or the sealed files and
> the cert exist only on the workstation.

## Phase 11 — Install Flux

### Seal the Flux bootstrap secrets (fresh cluster only)

Skip this on a restore with the backed-up Sealed Secrets key: the sealed files already
in git still decrypt. On a fresh key, seal the two files the install below applies. The
plaintext templates (`github-deploy-key.secret.yml`, `cluster-secrets.yml`) are
gitignored: fill them in, seal, then delete the plaintext.

```bash
# Deploy key for the first fetch, which comes from GitHub (Gitea does not exist yet)
ssh-keygen -t ed25519 -C "flux@homelab-k8s" -f /tmp/flux-deploy-key -N ""
# Add /tmp/flux-deploy-key.pub as a read-only deploy key on the GitHub repo

sed "s|<paste private key here>|$(cat /tmp/flux-deploy-key)|" \
  kubernetes/bootstrap/flux/github-deploy-key.secret.yml \
  | kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml \
  > kubernetes/bootstrap/flux/github-deploy-key.sealed.yml

kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml \
  < kubernetes/flux/vars/cluster-secrets.yml \
  > kubernetes/flux/vars/cluster-secrets.sealed.yml

shred -u /tmp/flux-deploy-key
git add kubernetes/bootstrap/flux/github-deploy-key.sealed.yml \
        kubernetes/flux/vars/cluster-secrets.sealed.yml
git commit -m "feat(k8s): sealed bootstrap secrets"
git push
```

`gitea-deploy-key` (the key Flux uses once it fetches from Gitea) is sealed with the
old key too: once Gitea is up, re-seal it with
`kubernetes/flux/config/seal-gitea-deploy-key.sh` (see `design/decisions/gitea.md`).

### Install

```bash
# FluxInstance + GitHub deploy key; flux-system already exists (helmfile created it)
kubectl apply -k kubernetes/bootstrap/flux
# flux-operator installs the controllers and CRDs; wait before applying Flux objects
kubectl -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=10m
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

## Phase 12 — Infrastructure reconciles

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
