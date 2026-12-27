# Secrets

**Contents:** Overview · Sealed Secrets · CNPG Database Passwords · OIDC Client Secrets · Backup CronJob Secrets · Talos Secrets (SOPS)

## Overview

Two secret systems coexist, plus one substitution mechanism built on the first, and a third for one app and for scripts:

| System | Scope | Stored in git? | Use case |
|---|---|---|---|
| **Sealed Secrets** | Kubernetes app secrets | Yes (encrypted) | All application secrets in `kubernetes/apps/` |
| **SOPS + age** | Talos, OpenTofu and Packer secrets | Yes (encrypted) | `kubernetes/talos/talsecret.sops.yaml`, `kubernetes/talos/talenv.sops.yaml`, `infra/terraform/secrets.sops.tfvars`, `infra/packer/credentials.sops.pkr.hcl` |
| **OpenBao** | Homebox's API-key pepper through ESO; the areas `tools` (scripts) and `breakglass` | No, only the `ExternalSecret` that points at it | `kubernetes/apps/homebox/homebox/secrets/`; see `design/decisions/openbao.md` |
| **Flux `substituteFrom`** | The Cloudflare API token | Placeholder only | Two raw `Secret` manifests filled from the sealed `cluster-secrets` — see below |

SOPS is **not** used for Kubernetes application secrets — only for Talos, OpenTofu and
Packer (rules in `.sops.yaml`, wired up in the `justfile`). All k8s app secrets are
SealedSecrets, except Homebox's pepper in OpenBao. **Seal a new app secret as usual.** An app
may move to OpenBao, but getting an OpenBao backup back is unproven, a risk the owner accepted:
keep the sealed copy of a moved secret until a restore has worked. OpenBao's own unseal key,
break-glass password and OIDC secret stay sealed for good.

One more exception: the database passwords of Bazarr and RomM are in git in no form and not in
OpenBao. External Secrets generates them in the cluster (`design/decisions/cnpg.md`, "Generated passwords").

---

## Sealed Secrets

### Controller

- **Namespace:** `kube-system`
- **Name:** `sealed-secrets-controller` (set via `fullnameOverride` in HelmRelease)
- **Key rotation:** Disabled (`keyrenewperiod: "0"`) — single stable key, backed up to Synology
- **Public cert:** `kubernetes/flux/pub-cert.pem` (committed; safe to share)

The controller holds the private key. Only it can decrypt SealedSecret resources. FluxCD applies SealedSecrets like any other manifest — it has no role in decryption.

### Sealing a Secret

```bash
# Write plaintext secret (NEVER commit this file)
cat > /tmp/secret.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: myapp-credentials
  namespace: myapp
type: Opaque
stringData:
  API_KEY: "my-secret-value"
EOF

# Seal it using the committed public cert (no cluster access needed)
kubeseal --cert kubernetes/flux/pub-cert.pem \
  --format yaml < /tmp/secret.yaml \
  > kubernetes/apps/myapp/myapp/app/credentials-sealed.yml

# Destroy plaintext
shred -u /tmp/secret.yaml

# Commit only the SealedSecret
git add kubernetes/apps/myapp/myapp/app/credentials-sealed.yml
git commit -m "feat(myapp): add credentials secret"
git push
```

FluxCD picks up the commit → Sealed Secrets controller decrypts → `Secret` is created in the cluster.

### File Naming Convention

- Sealed files: `*-sealed.yml` (e.g. `app-sealed.yml`, `rclone-sealed.yml`, `masterkey-sealed.yml`)
- Two bootstrap files use `.sealed.yml` instead:
  `kubernetes/bootstrap/flux/github-deploy-key.sealed.yml` and
  `kubernetes/flux/vars/cluster-secrets.sealed.yml`
- Plaintext templates: `*-secret.yml` — these are gitignored templates, never committed
  (the two `cloudflare-secret.yml` files below are the deliberate exception)

**The plaintext files are not a backup.** The gitignored `*-secret.yml` files exist only
on the workstation, nothing in this repo backs them up, and they are the only source for
re-sealing if the controller key is lost. Many sealed files have no plaintext sibling at
all — check before assuming one exists:

```bash
for f in $(git ls-files | grep '\-sealed\.yml$'); do
  s="${f%-sealed.yml}-secret.yml"; [ -f "$s" ] || echo "no plaintext: $f"
done
```

Those values exist only as ciphertext in git and as live Secrets in the cluster.

### Flux Variable Substitution (`cluster-secrets`)

The third mechanism. `kubernetes/flux/vars/cluster-secrets.sealed.yml` is a SealedSecret
that unseals to the `cluster-secrets` Secret in `flux-system`. Flux Kustomizations list
it under `postBuild.substituteFrom`, so `${SECRET_...}` placeholders in their manifests
are filled at apply time.

Two tracked raw `kind: Secret` manifests rely on it, and they are the only sanctioned
raw Secrets in the repo:

- `kubernetes/apps/cert-manager/cert-manager/config/cloudflare-secret.yml`
- `kubernetes/apps/network/external-dns/app/cloudflare-secret.yml`

Their only value is the `${SECRET_CLOUDFLARE_API_TOKEN}` placeholder — no secret
material is in the file. Both names match the `*-secret.yml` gitignore pattern but are
tracked deliberately, so a new file of that shape needs `git add -f` and a reason.

### Namespace Scoping

SealedSecrets are scoped to the namespace specified in the template. A SealedSecret sealed for namespace `immich` cannot be decrypted in namespace `paperless`. If you need to move a secret to a different namespace, re-seal it with the correct namespace.

### Refreshing the Public Cert

After cluster recreation (new Sealed Secrets key):

```bash
kubeseal --fetch-cert \
  --controller-name=sealed-secrets-controller \
  --controller-namespace=kube-system \
  > kubernetes/flux/pub-cert.pem

git add kubernetes/flux/pub-cert.pem
git commit -m "feat(k8s): refresh sealed-secrets public cert"
git push
```

Normal recovery never reaches this point: it restores the **old** controller key from
backup (below), so every SealedSecret in git still decrypts and nothing is re-sealed. If
that key is lost, every SealedSecret must be re-sealed by hand from plaintext against
the new cert. No procedure for that is written.

### Backing Up the Controller Key

**Do this immediately after first install and after any manual key rotation.**
Without this backup, all SealedSecrets are permanently unreadable if the cluster is rebuilt.

Run it in the repo checkout that holds `recovery.key`, in bash or zsh, with
`SOPS_AGE_KEY_FILE` set (`source .envrc`):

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

The key never reaches the disk in plaintext. The `grep` prints only how many keys the new
file decrypts to: expect 1 or more. If any step fails, the previous backup stays in place.
`--filename-override` is required: `.sops.yaml` only has rules for `*.sops.yaml` names, and
the input is a pipe.

`/mnt/Homelab` is the workstation's (leafeon's) SMB mount of the Synology `Homelab` share,
`//172.16.20.2/Homelab`, configured in the `nixos-dotfiles` repo. The `_keys` folder must exist.

A single age key covers all SOPS secrets (Talos, OpenTofu, Packer and this backup). It
lives in two places: the local `recovery.key` in the repo root, which the `justfile` and
`.envrc` put in `SOPS_AGE_KEY_FILE`, and an offline paper copy (not verified). There is no
copy on the Synology.

**Risk: outside the cluster, the controller key backup is only on the Synology.** The
nightly etcd snapshots on Filen also contain the key, but restoring one is untested, and
the restic and rclone credentials for Filen exist in git only as SealedSecrets, which need
that same key. Lose the Synology and the cluster together and the offsite backups cannot be
decrypted from git: the age key decrypts nothing there without the key backup file.

### Restoring the Key on Cluster Recreate

Restore before FluxCD reconciles any SealedSecrets — the controller will use the key whether it was restored before or after controller startup.

```bash
sops -d /mnt/Homelab/_keys/sealed-secrets-key.sops.yaml | kubectl apply -f -
kubectl rollout restart deployment sealed-secrets-controller -n kube-system
```

### Rotating the Controller Key After a Compromise

> **Untested.** Written from the repo state and the upstream sealed-secrets README and
> chart `values.yaml`. Never performed here. Correct it on first use.

Scheduled rotation stays off (`keyrenewperiod: "0"`). This is only for when the private
key may have leaked: a stray `kubectl get secret … -o yaml`, a copy of the key backup, or
a compromised workstation or Synology.

**A new key doesn't protect old values.** Anyone with the old key can decrypt every
SealedSecret ever committed, including all of git history. Upstream says renewal and
re-encryption are "not a substitute" for rotating the secret values. So the real work is
step 4: rotating each credential. Steps 1–3 only make sure the replacements are sealed
with a key the attacker doesn't have.

1. **Make the controller generate a new key, through git.** In
   `kubernetes/apps/kube-system/sealed-secrets/app/helm-values.yml` set
   `keycutofftime` to now, in RFC1123 (`date -R`, e.g. `"Thu, 10 Dec 2026 09:00:00 +0100"`).
   Merge it. Flux upgrades the HelmRelease and the restarted controller creates a new key
   because its newest key predates the cutoff. Old keys are kept and still decrypt, so
   nothing breaks. Check that there are now two keys (names only, no `-o yaml`):
   ```bash
   kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key
   ```
2. **Refresh `kubernetes/flux/pub-cert.pem`** ("Refreshing the Public Cert" above) and
   commit it. From now on `kubeseal --cert` seals with the new key.
3. **Back up the new key** ("Backing Up the Controller Key" above), then delete the old
   backup file. It holds the compromised key.
4. **Rotate every credential, then re-seal it.** For each `*-sealed.yml`, issue a new value
   at its source (Cloudflare token, Filen/restic, OIDC client secrets with
   `openssl rand -hex 32`, the `cluster-secrets` values, Flux's `gitea-deploy-key` and the
   bootstrap `github-deploy-key`, and so on), write the plaintext `*-secret.yml`, seal it with the new cert and commit.
   Start with whatever reaches outside the cluster. The files with no plaintext sibling
   (see "The plaintext files are not a backup") need a new value from scratch.
   `kubeseal --re-encrypt < x-sealed.yml > tmp && mv tmp x-sealed.yml` re-encrypts a
   file with the newest key without changing the value. It needs the controller, so run
   it against the cluster. That is acceptable only for a value that is not a credential;
   for a credential it leaves the leaked value in place.
5. **Retire the old key** once every SealedSecret in git is re-sealed and synced
   (`kubectl get sealedsecrets -A` shows all `Synced=True`). Relabel it so the controller
   stops loading it, then restart the controller:
   ```bash
   kubectl label secret -n kube-system <old-key-name> \
     sealedsecrets.bitnami.com/sealed-secrets-key=compromised --overwrite
   kubectl rollout restart deployment sealed-secrets-controller -n kube-system
   ```
   Any SealedSecret still sealed with the old key then stops decrypting, and its Secret
   keeps the last value it had. That's how a missed file shows up: check
   `kubectl get sealedsecrets -A` again.
6. Drop `keycutofftime` from the values again in a later change, so it doesn't read like
   an active setting.

Steps 1, 2 and 6 go through git and Flux. Steps 3–5 are the sanctioned imperative ones
here: kubeseal and the key backup.

---

## CNPG Database Passwords

Each managed role has one Secret in the `postgres` namespace, which CNPG reads:

```
postgres/<app>-role-secret  →  key: password
```

These are the **single source of truth** for database passwords. They are SealedSecrets,
except the `postgres/<app>-role-password` of Bazarr and RomM, which External Secrets generates
(`design/decisions/cnpg.md`, "Generated passwords").

### Onboarding a new app database (full recipe)

A CNPG `Database` CR alone is **not enough** — its `owner` role must exist first, and
the role only exists if it's declared in the cluster's `managed.roles`. Miss this and the
app crashloops with `password authentication failed` / the Database reports
`role "<app>" does not exist`. All five steps are required:

1. **Managed role** — add an entry to `managed.roles` in
   `kubernetes/apps/postgres/cluster/app/cluster.yml` (`name`, `login: true`,
   `passwordSecret.name: <app>-role-secret`). *This is what actually creates the role.*
2. **Role password** — `<app>-role-secret` SealedSecret in the `postgres` namespace,
   with the Reflector annotations below to mirror it into the app namespace.
3. **Database CR** — a `Database` resource (`owner: <app>`) in the app's `database/app/`.
4. **Backup** — add `<app>` to `kubernetes/apps/postgres/backup/app/databases.yml`
   (unless the app has its own quiesced backup CronJob).
5. **Network policy** — add the app's pods, and its own backup Job if it has one, to
   `kubernetes/apps/postgres/cluster/app/networkpolicy.yml`.

### Cross-Namespace Access via Reflector

Apps need the DB password in their own namespace. **Reflector** (in `kube-system`) mirrors the secret automatically.

On the SealedSecret template in `kubernetes/apps/<app>/database/app/role-sealed.yml` (which
seals to a Secret in the `postgres` namespace), add annotations:

```yaml
metadata:
  name: myapp-role-secret
  namespace: postgres
  annotations:
    reflector.v1.k8s.emberstack.com/reflection-allowed: "true"
    reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces: "myapp"
    reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"
    reflector.v1.k8s.emberstack.com/reflection-auto-namespaces: "myapp"
```

Reflector watches for changes to `postgres/myapp-role-secret` and syncs it to `myapp/myapp-role-secret`. The app then references:

```yaml
env:
  - name: DB_PASSWORD
    valueFrom:
      secretKeyRef:
        name: myapp-role-secret
        key: password
```

---

## OIDC Client Secrets

Every app's OIDC credentials are **sealed in git**, not issued by the IdP. Each
`KeycloakOIDCClient` CR points at a `keycloak/<app>-client-secret` via
`client.auth.secretRef`, and the matching app-side Secret carries the same value in
whatever shape the app wants. Two formats are used:

**Env-var style** (FreshRSS, Paperless, Immich) — flat key=value consumed as `envFrom: secretRef`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: myapp-oidc-secret
  namespace: myapp
data:
  OIDC_CLIENT_ID: <base64>
  OIDC_CLIENT_SECRET: <base64>
```

**Helm-valuesFrom style** (Gitea) — YAML fragment consumed via `valuesFrom.valuesKey` in HelmRelease:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: gitea-oidc-secret
  namespace: gitea
data:
  values.yaml: <base64-encoded YAML fragment with gitea.oauth list>
```

Use the Helm-valuesFrom style when credentials need to populate a chart values list.

A `KeycloakOIDCClient` carries no secret value: `spec.client.auth.secretRef` names a
Secret and a key (for example `immich-client-secret`, key `secret`). Rotation and realm
rebuild behaviour: `design/decisions/keycloak.md`.

**Generate these with `openssl rand -hex 32`, never `openssl rand -base64`.** Base64
emits `+`, which decodes as a SPACE in a form-encoded client-credentials body: Keycloak
answers `401 invalid_client_credentials` while the stored secret matches byte-for-byte.

**A SealedSecret will not overwrite a Secret it does not own.** Any Secret that already
exists — created by hand, or by a previous Terraform run — must first be annotated
`sealedsecrets.bitnami.com/managed: "true"`, and the SealedSecret's
`spec.template.metadata.annotations` must carry the same annotation so it survives
re-encryption. Without it the controller skips the write in silence and the app keeps
its old credentials.

---

## Backup CronJob Secrets

Backup CronJobs (`immich-backup`, `paperless-backup`, etc.) need three secrets per namespace:

| Secret name | Contents | Source |
|---|---|---|
| `rclone-secret` | rclone config with Filen credentials | SealedSecret (`rclone-sealed.yml`) |
| `restic-secret` | `RESTIC_PASSWORD`, `RESTIC_REPOSITORY` | SealedSecret (`restic-sealed.yml`) |
| `gotify-secret` | `GOTIFY_TOKEN` | Written by `gotify-bootstrap` Job (not a SealedSecret) |

`gotify-secret` is **not** a SealedSecret — `gotify-bootstrap` creates the Gotify app
token via REST API and writes the plain Secret, and it is the source of truth for the
token value. All backup jobs reference it with `optional: true` so they start even if
the token hasn't been provisioned yet.

---

## Talos Secrets (SOPS)

Talos cluster secrets (`talsecret.sops.yaml`) are encrypted with the homelab SOPS age key via talhelper:

```bash
cd kubernetes/talos/
talhelper gensecret > talsecret.sops.yaml
sops -e -i talsecret.sops.yaml
```

The Netbird setup key lives in `talos/talenv.sops.yaml` and is injected into `talconfig.yaml` via talhelper environment substitution. It is not embedded in plaintext in `talconfig.yaml`.

The same age key encrypts the OpenTofu variables (`infra/terraform/secrets.sops.tfvars`)
and the Packer credentials (`infra/packer/credentials.sops.pkr.hcl`); the `justfile`
recipes decrypt them on the fly. The `just nixos-*` recipes write the NixOS VM keys into the
OpenTofu file; they keep plain text in memory and print only public keys.

The SOPS age key is the root of the trust chain: age key → decrypt sealed-secrets backup → restore cluster.
OpenBao hangs off the same chain: sealed-secrets key → unseal key → everything in OpenBao.
