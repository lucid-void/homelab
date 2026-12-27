# Runbook: Suspected break-in

Go top to bottom. Attack still running? Do the matching case in step 3 first; what must wait for step 2 says so.
**CHANGES** marks every step that changes something. Type these yourself, never in an agent session: the
output can hold credentials.

**Contents:** 1 Is it real? · 2 Save evidence · 3 Contain (A pod, B namespace, C account, D cluster admin,
E Netbird, F Git or CI token, G node) · 4 Rotate · 5 Rebuild clean · 6 Afterwards

## 1. Is it real?

Did you, a merge or an update just do this? No explanation within 10 minutes: treat it as real.

| Alert | Look at | Case |
|---|---|---|
| `ShellInContainer`, `UnexpectedKubernetesAPIClient`, any Falco message | Falco query, that pod's logs | A |
| `KubernetesPodSession`, `KubernetesSecretRead`, `KubernetesRBACChanged` | audit query: service account → A, person → D | A or D |
| `WideRoleBound` | `kubectl get clusterrolebindings --sort-by=.metadata.creationTimestamp` (also `rolebindings -A`) | D |
| `KubernetesAnonymousRefused` | audit query, `account_type:=anonymous`: which device | E |
| `KeycloakLoginFailures` | the `LOGIN_ERROR` lines, then a success from the same address | C |
| `LiteLLMAuthFailures` | `litellm-*` logs in `ai` | A |
| `AuditLogNotCollected`, `VictoriaLogsDown` | blind, not proof: read the files from step 2 | |

Grafana → Explore → `VictoriaLogs` (what each alert means: [monitoring.md](../decisions/monitoring.md)):

```
{log="kube-audit"} | fields _time, user, impersonated_user, source_ip, verb, resource, namespace, name, code
{kubernetes.pod_namespace="security"} kubernetes.container_name:=falco
```

## 2. Save evidence, before any restart or delete

A deleted pod takes its disk and memory with it, and a busy node keeps only hours of audit files. Run this in
the checkout that holds `recovery.key`. Is the workstation itself suspect? Use another machine.

```bash
umask 077; d=~/breach-$(date +%F-%H%M); mkdir "$d"      # never inside the repo: it is public
export TALOSCONFIG=$PWD/kubernetes/talos/clusterconfig/talosconfig
# full audit files, about 1 GB per control plane before gzip
for n in 11 12 13; do
  mkdir -p "$d/$n"
  for f in $(talosctl -n 172.16.20.$n ls /var/log/audit/kube | grep '^kube-apiserver'); do
    talosctl -n 172.16.20.$n read "/var/log/audit/kube/$f" | gzip > "$d/$n/$f.gz"
  done &
done; wait

ns=<namespace>; pod=<pod>
kubectl -n $ns get pod $pod -o yaml > "$d/pod.yaml"
kubectl -n $ns logs $pod --all-containers --prefix --timestamps > "$d/pod.log"
kubectl -n $ns logs $pod --all-containers --prefix --timestamps --previous > "$d/pod-previous.log"  # an error is normal
kubectl get events -A -o yaml > "$d/events.yaml"
# the next line fires KubernetesPodSession: that one is you
kubectl -n monitoring port-forward svc/vlsingle-victorialogs 9428 & sleep 3
q() { curl -sSf localhost:9428/select/logsql/query --data-urlencode "query=$1"; }
q '_time:30d {log="kube-audit"}' > "$d/audit.jsonl"
q '_time:30d {kubernetes.pod_namespace="security"} kubernetes.container_name:=falco' > "$d/falco.jsonl"
q "_time:30d {kubernetes.pod_namespace=~\"keycloak|$ns\"}" > "$d/logs.jsonl"
kill %%; du -a "$d"                                     # no file you need may be 0
```

Copy `$d` to an encrypted USB drive that only you hold, then unplug it.

## 3. Contain

**First hold Flux**, or it puts Git state back within minutes to an hour. Running apps are not affected.

```bash
flux suspend kustomization --all                                                               # CHANGES
kubectl -n kube-system patch cronjob descheduler --type merge -p '{"spec":{"suspend":true}}'   # CHANGES: it evicts pods
kubectl get cronjob -A | grep backup      # they stop apps at night and prune old snapshots. For each:
kubectl -n <ns> patch cronjob <name> --type merge -p '{"spec":{"suspend":true}}'               # CHANGES

# at the end, with every fix in Git and those CronJobs set back to "suspend":false
flux resume kustomization --all                                                               # CHANGES
```

Until you resume, no merge deploys, new sealed secrets included.

**A. One pod.** Cut its network, keep it running. Deleting it first destroys the evidence, and its controller
starts an equally open copy. *Flux: does not undo this, neither the label nor the policy is in Git.*

```bash
kubectl -n $ns apply -f - <<'YAML'                      # CHANGES
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: breach-isolate}
spec:
  endpointSelector: {matchLabels: {breach: isolate}}
  ingressDeny:   # not "all": that blocks health probes, and the kubelet restarts the pod
    - fromEntities: [world, remote-node, ingress, health, init, unmanaged]
    - fromEndpoints: [{matchExpressions: [{key: io.kubernetes.pod.namespace, operator: Exists}]}]
  egressDeny:
    - toEntities: [all]
YAML
kubectl -n $ns label pod $pod breach=isolate            # CHANGES
kubectl -n $ns get ciliumendpoint $pod -o jsonpath='{.status.identity.labels}' | grep -c breach   # 1 = active, allow 30 s
```

It beats every allow policy and cuts open connections. It does nothing for a `hostNetwork` pod: use G. Undo:
`kubectl -n $ns delete cnp breach-isolate` (CHANGES). After step 2, delete the pod: that also ends its service
account token. Then rotate every Secret it could read.

**B. One namespace.** The same policy with `endpointSelector: {}` and no label. Never in `kube-system`.
*Flux: does not undo it.*

**C. App or Keycloak account.** At `https://sso.<domain>/admin/master/console/`, realm `homelab` → Users → the
user: **Enabled** off, then Sessions → **Sign out all active sessions** (CHANGES). Apps keep their own
sessions and API keys: end those in each app too. Admin in Flux, OpenBao or Proxmox? Also do D. Your own
`admin` is in realm `master`; locked out:
[recovery.md](recovery.md#keycloak-break-glass-locked-out-of-the-admin-console). *Flux: does not undo it.*

**D. Kubernetes or Talos admin login.** A stolen kubeconfig or talosconfig cannot be revoked. Cut the device
off (E, or its LAN port), then replace both CAs. That ends every old login, yours too:

```bash
talosctl -n 172.16.20.11 rotate-ca -o "$d/talosconfig"                    # dry run, the default
talosctl -n 172.16.20.11 rotate-ca -o "$d/talosconfig" --dry-run=false    # CHANGES: prints the new CA keys
talosctl --talosconfig "$d/talosconfig" -n 172.16.20.11 kubeconfig --merge=false "$d/kubeconfig"
```

Not tested here; read [Talos: CA rotation](https://docs.siderolabs.com/talos/v1.13/security/ca-rotation)
first. Never run `talhelper apply` before `talsecret.sops.yaml` holds the new CAs: it puts the old ones back.
Service account tokens survive this. Look for what the intruder left: step 1's bindings command, the same for
`serviceaccounts -A` and `pods -A`. *Flux: does not undo it, and does not remove extra objects.*

**E. Netbird device or key.** In the Netbird dashboard (CHANGES): delete the peer, block its user, revoke the
setup key. Revoking a key alone leaves its devices connected. *Flux: not involved.*

**F. Git or CI token.** (CHANGES) *Flux: undoes only the scale-down, so hold it.*
- Gitea account: Site Administration → User Accounts → the user → **Disable Sign-In**. Stops its tokens, SSH
  keys and web login at once.
- Deploy key: repo Settings → Deploy Keys → delete. GitHub token: revoke it on GitHub; the mirror stops.
- Runner: repo Settings → Actions → Runners → delete it. Then, after step 2, stop the pods. Last, check what
  landed on both remotes:

```bash
kubectl -n gitea-runner scale sts gitea-runner gitea-runner-nix --replicas=0   # CHANGES
git fetch --all && git log --since='<date>' --stat gitea/main origin/main
```

**G. A whole node.** Never cut two control planes: etcd stops. *Flux: not involved, but the next `just apply`
reconnects the VM.*
1. `kubectl cordon <node>` (CHANGES). Do not drain: that deletes its pods.
2. On the Proxmox host: `qm snapshot <vmid> breach --vmstate 1` (CHANGES; saves disk and memory, so it
   needs over 30 GB free). IDs are in `infra/terraform/kubernetes.tf`. If cp-2 refuses because of its iGPU,
   drop `--vmstate 1`.
3. Proxmox → the VM → Hardware → Network Device → tick **Disconnect** (CHANGES).
4. A control plane holds every Secret and both CA keys: do D and all of step 4.

## 4. Rotate, in this order

Start with what the intruder could reach. Resume Flux once Git is clean, or new sealed values do not arrive.

| # | Credential | Opens | Steps |
|---|---|---|---|
| 1 | Kubernetes and Talos admin logins | everything | D; then the new CAs in `talsecret.sops.yaml` and new logins for `etcd-snapshot` and the NUT Pi: **no steps yet** |
| 2 | Proxmox token and root, Netbird setup key, Cloudflare tokens | VMs, network, DNS | **no steps yet** |
| 3 | Keycloak `admin` and users | all apps | Keycloak console; `keycloak-operator` client secret: **no steps yet** |
| 4 | Gitea runners, Renovate, Flux deploy key, local admin | what gets deployed | [gitea-actions.md](../decisions/gitea-actions.md), [renovate.md](../decisions/renovate.md), [gitea.md](../decisions/gitea.md) |
| 5 | Gitea `orca` token, GitHub mirror token, `github-deploy-key` | the same, and public GitHub | **no steps yet** |
| 6 | Sealed Secrets key | every sealed value | [secrets.md](../docs/secrets.md#rotating-the-controller-key-after-a-compromise) |
| 7 | SOPS age key (`recovery.key`) | rows 1 and 2, the backup of row 6 | **no steps yet** |
| 8 | Filen (rclone) login, restic password | all backups, delete included | **no steps yet** |
| 9 | OpenBao unseal key, break-glass | its secrets | [openbao.md](../decisions/openbao.md), "Rules" and "Sealed files" |
| 10 | Database passwords | app data | [Gitea](operations.md#rotate-the-gitea-database-password); other generated ones: [cnpg.md](../decisions/cnpg.md#generated-passwords); sealed ones: **no steps yet** |
| 11 | OIDC client secrets | one app each | [Kavita](operations.md#rotate-the-kavita-oidc-client-secret), [proxied apps](../decisions/oauth2-proxy.md#create-or-rotate-the-secrets), [generated ones](../decisions/keycloak.md#generated-client-secrets); others: **no steps yet** |
| 12 | App keys, Gotify, Telegram, mail | one app each | [gotify.md](../decisions/gotify.md); others: **no steps yet** |

**A leaked row 6 or 7 key: a new key does not protect old values.** The encrypted files are public on GitHub,
copies and history included, so anyone with the old key reads them forever. Replace the key, then **change
every value it ever sealed**.

## 5. Rebuild clean

1. Write down the first bad event in the evidence: that time is **T0**. No sign of how they got in? Take an
   earlier T0.
2. Read every commit since T0 (F). Revert what you did not make, before Flux resumes.
3. A node: [recreate one control plane](recovery.md#recreate-one-control-plane-cluster-has-quorum). A stolen
   admin login or control plane: new [Talos secrets](bootstrap.md#phase-1--talos-cluster-secrets-once-only),
   then [recreate all of them](recovery.md#recreate-all-control-planes-full-cluster-wipe). Do not restore an
   etcd snapshot: it brings the intruder's objects back.
4. App data survives a rebuild on the Synology, changes by the intruder included. Per app, list the backups
   with `restic snapshots` and take the **newest one from before T0**, by its ID, never `latest`:
   [restore from a given date](recovery.md#restore-an-application-backup-from-a-given-date).
   Older than 30 days, only one per month is left.
5. Resume Flux and the CronJobs. Watch the alerts for a week.

## 6. Afterwards

1. Write down, in a private place, never in this repo or its issues: timeline, way in, what was reached, what
   you rotated, what you rebuilt, what is still open.
2. For each thing the intruder did, name the alert that should have caught it. Did it fire, and did you see
   it? If there is none, add one: [monitoring.md](../decisions/monitoring.md#alerts-on-log-lines).
3. Write the rotation steps you had to invent into the repo, and correct this page.
4. Delete `$d` and the Proxmox snapshot (CHANGES) once you no longer need them: they hold credentials.
