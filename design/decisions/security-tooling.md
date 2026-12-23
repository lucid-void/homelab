# Security tooling

**Contents:** Current state · Read-only login for the bots · Rules · Verify

**Read before editing:** `kubernetes/apps/security/`, `kubernetes/apps/kube-system/k8s-cleaner*/`, `kubernetes/apps/kube-system/descheduler/`, `.github/kube-linter-config.yaml`, `.github/kube-linter-run.sh` (read-only)

## Current state

The `security` namespace carries `pod-security.kubernetes.io/enforce: privileged`,
required for Falco's privileged container plus `hostPath` volumes; trivy-operator,
kubent and security-report all schedule fine under it too.

**Trivy Operator** — chart `aquasecurity/trivy-operator`, mode `ClientServer` through
the chart's built-in server (`operator.builtInTrivyServer: true`): one `trivy-server`
StatefulSet in `security` holds the vuln DB on a 5Gi `openebs-hostpath` PVC, and scan
jobs query it instead of each downloading ~300 MB. `scanJobsConcurrentLimit: 2`, operator
memory limit `1728Mi`, `operator.infraAssessmentScannerEnabled: false`,
`operator.sbomGenerationEnabled: false`. Scan jobs reach the server at
`http://trivy-service.security:4954` (set by the chart). The server's
memory is sized from measured usage. Its PVC is exempt in
`coverage-audit` (a re-downloadable cache).

Standalone mode, used until 2026-12, had every scan job pull its own DB copy (a share of
the recurring `/var/lib/containerd` growth), and a multi-container pod's parallel scans
could deadlock on the one shared cache lock. **Unverified:** the trivy-operator docs
describe ClientServer only for vulnerability scans; whether exposed-secret scans still
produce `exposedsecretreports` in this mode isn't documented. After the change lands,
check that `kubectl get exposedsecretreports -A` still lists reports and the Monday
`security-report` still has its exposed-secret section. Check `configauditreports` the
same way.

**Falco** — chart `falcosecurity/falco` (`https://falcosecurity.github.io/charts`),
`driver.kind: modern_ebpf`, `allowSchedulingOnControlPlanes: true` (removes the
NoSchedule taint, so the DaemonSet runs on all 3 CP nodes with no extra tolerations).
Falcosidekick routes Warning-and-above to Gotify via `GOTIFY_TOKEN` from
`security/falco-gotify-secret` (provisioned by `gotify-bootstrap`). The env entry must sit
under `falcosidekick.config.extraEnv`: the subchart ignores a top-level
`falcosidekick.extraEnv`, and its own Secret then supplies an empty token (Gotify 401).
Rule noise is cut with `customRules` (mounted at `/etc/falco/rules.d`) appending
`exceptions` to the upstream rule with `override: exceptions: append`, each one matching
a single source on every field Falco reports for it. Never disable a rule or raise
`minimumpriority` to silence it. An exception keyed on `proc.pname` (the 15-char kernel
comm) silently stops matching when the app renames its binary, so prefer `proc.exe`
(argv[0]) plus `proc.exepath`: the Tdarr Node exception is keyed on
`proc.exe=tdarr-ffmpeg` (Node copies jellyfin-ffmpeg to that name in the upper layer at
startup), because its parent comm differs between releases and from the grandparent
(`Tdarr_Node_Runt` parent, `Tdarr_Node_Rust` grandparent at 3.12.00). The server row is
still keyed on `proc.pname` (`Tdarr_Server_Ru`), so re-check it after a Tdarr upgrade. Alpine Jobs that `apk add` tools at startup trip the same rule; only the
`kavita-bootstrap` Job (media, `docker.io/library/alpine`, container `bootstrap`, curl and jq)
has an exception, so any other such Job still alerts. Falco reports the normalized
repository (`docker.io/library/alpine` for `image: alpine:3.25`). Validate a rules change with the matching image:
`docker run --rm -v <dir>:/rules:ro falcosecurity/falco:<tag> falco -V /rules/falco_rules.yaml -V /rules/<custom>.yaml`.

**K8s-Cleaner** — OCI chart `oci://ghcr.io/gianlucam76/charts` (chart `k8s-cleaner`) in
`kube-system`. Cleaner CRs (cluster-scoped, `apps.projectsveltos.io/v1alpha1`) live in
a separate `k8s-cleaner-rules` Flux Kustomization that depends on `k8s-cleaner`, so the
CRDs exist before any Cleaner resource is applied. Two rules: `succeeded-pods` (every
6h on the hour) and `failed-pods` (every 6h at :30) delete pods by phase cluster-wide.
`failed-pods` skips the `restore-drill` namespace, whose failed pods are the only record
of why a weekly drill failed (`backups.md`, "Restore drill"); add a namespace to its
`keep` table rather than writing a second rule.

**kubent** — weekly CronJob (Monday 08:00, alongside `security-report`),
`activeDeadlineSeconds` `900`. Two containers: initContainer `scan` runs the scratch
image `ghcr.io/doitintl/kube-no-trouble` directly (`-o text -O /work/kubent.out`, no
runtime apk/GitHub download) into a shared `emptyDir`; main container `notify`
(`curlimages/curl`) reads the file and posts pass/fail to Gotify via `gotify-secret`
(`optional: true`), echoing findings to its own stdout. No `--exit-error` — a
"deprecated APIs found" result is a Gotify message, not a job failure; a genuine
kubent error still exits non-zero. `ttlSecondsAfterFinished: 86400`.

The Helm v3 collector is off (`--helm3=false`): it reads every Secret in the cluster. The
ClusterRole has `list` on the Cluster collector's resources only, no Secrets. kubent logs
a refused list at debug level and carries on, so compare `rbac.yml` with
`pkg/collector/cluster.go` whenever the image tag moves.

**A clean kubent result says very little here.** The Cluster collector judges only the
`kubectl.kubernetes.io/last-applied-configuration` annotation, which Flux and Helm do not
write; on 2026-12-23 two objects in the cluster had it (`flux-edit`, `flux-view`). The
manifests of Helm releases are no longer checked at all. For what clients really call,
query the API server's own metric in VictoriaMetrics; it covers every client since the
API server last started:
`apiserver_requested_deprecated_apis{removed_release!=""}`.

`scan` needs a 512Mi memory limit: at 128Mi it was
OOMKilled (exit 137, `Init:OOMKilled`) on 2026-10-26 and `backoffLimit: 0` failed the Job.

**manifest-scan gate** — `.github/kube-linter-run.sh` discovers leaf dirs holding raw
workloads and runs kube-linter's default check set (not `addAllBuiltIn: true`, which
adds ~460 style/convention findings including `minimum-three-replicas` — wrong for a
3-node cluster with no dedicated workers). Baseline findings are suppressed via
`ignore-check.kube-linter.io/<check>` annotations on top-level metadata. kube-linter
cannot render `HelmRelease` CRs, so app-template workloads are never linted. kubeconform
gates on `exit_code` and needs no equivalent fix.

**Descheduler** — `kube-system`, chart `kubernetes-sigs/descheduler`
(`https://kubernetes-sigs.github.io/descheduler/`), runs as a CronJob every 5 minutes
with default policies. Depends on the `cilium` Flux Kustomization.

## Read-only login for the bots

ServiceAccount `security/bots-readonly` is the login for the bots that only look (Security
check, Pull request review). Homelab-ops keeps the admin login because it reconciles Flux.
Creating, renewing and revoking a token: `design/runbook/operations.md`.

- **A ServiceAccount, not a client certificate**: Kubernetes cannot revoke a client
  certificate before it expires. Deleting the ServiceAccount ends all its tokens.
- **Own ClusterRoles, not the built-in `view`**: `view` is aggregated and grows whenever an
  operator ships a role with an `aggregate-to-view` label.
- **Two roles.** `bots-readonly` is cluster-wide and covers kinds that only refer to
  credentials. `bots-readonly-workloads` covers ConfigMaps and everything with a pod spec,
  and is bound one namespace at a time, because RBAC cannot exclude one object or one
  namespace from a cluster-wide list. A new namespace is closed until it is added to
  `rolebindings.yml`; when a namespace is removed, remove its RoleBinding too.
- **`gitea` is not bound**: the chart renders the admin login into the `configure-gitea`
  init container as a literal env value, so any read of its Deployment, ReplicaSets or
  pods shows it. Bind it only after the chart takes that login from
  `gitea.admin.existingSecret` and the old ReplicaSets are gone.
- **Left out because the kind can hold a credential inline**: SealedSecrets (Git has them),
  `exposedsecretreports` (they quote the matched text), external-secrets generators, Flux
  Providers, Receivers, ResourceSets and their input providers, KeycloakRealmImports,
  VMUsers, VMAuths, and the VictoriaMetrics and Prometheus Alertmanager and scrape configs.
- **`pods/log` is left out**: some apps print passwords at startup.
- **HelmReleases are readable, so keep credentials out of `spec.values`**: use `valuesFrom`
  with a Secret. The same goes for literal env values and ConfigMaps in a bound namespace.
- **`diff_kubernetes_manifest`, `kubectl diff` and `flux diff` do not work with this login**:
  each is a server-side dry run, which the API server authorizes as a real `patch`. Build
  both sides from Git instead (`flux build kustomization --dry-run`) and read the live object.
- **It inherits one connect right**: the sealed-secrets chart lets every authenticated
  identity reach the `sealed-secrets-controller` Service through `services/proxy`.
- **It does not contain a bot by itself.** While the same Linux user can read the admin
  kubeconfig, a bot can use that instead, and the MCP servers in `.mcp.json` always do.

## Rules

- **Never override `trivy.dbRepository` with a full `ghcr.io/...` path** — the chart
  prepends the registry itself, producing a double-prefixed `mirror.gcr.io/ghcr.io/...`
  that fails to pull. Leave it at the chart default (`aquasec/trivy-db`).
- **Never size Trivy Operator from its steady state; `1Gi` is too low** — it holds the report
  set in memory while reconciling and pins to the ceiling during a full scan sweep even
  though steady state is far lower. Re-check with
  `max_over_time(container_memory_working_set_bytes{namespace="security",container="trivy-operator",metrics_path="/metrics/cadvisor"}[7d])`.
- **Set Trivy's namespace scope with the chart's top-level `excludeNamespaces`, never under
  `operator:`** — a nested key is silently ignored, and every namespace was scanned that
  way until 2026-12. `excludeNamespaces` only works while `targetNamespaces` is empty.
- **Clear the reports of a newly excluded namespace only while the operator is stopped** —
  the exclusion filters events on workloads but not events on the reports themselves
  (upstream #2817, open), so any report event, a delete included, rescans its owner:
  delete them under a running operator and they are all back within minutes. With no
  reports left there is nothing to trigger a scan and the exclusion holds, for new
  workloads and across restarts. They never expire on their own, because the report TTL
  cleaner skips excluded namespaces. Once per newly excluded namespace:

  ```bash
  mise exec -- kubectl -n security scale deploy/trivy-operator --replicas=0
  mise exec -- kubectl -n security wait --for=delete pod -l app.kubernetes.io/name=trivy-operator --timeout=120s
  mise exec -- kubectl -n security delete jobs -l app.kubernetes.io/managed-by=trivy-operator
  mise exec -- kubectl -n <namespace> delete vulnerabilityreports,exposedsecretreports,configauditreports,rbacassessmentreports --all
  mise exec -- kubectl -n security scale deploy/trivy-operator --replicas=1
  ```
- **Skip a Trivy false positive by exact path in `trivy.skipFiles`, never by rule or
  directory** — it reaches every scan job as `TRIVY_SKIP_FILES` and hides the file from all
  scanners, secrets included. The one entry is the placeholder key from Debian's `ssl-cert`
  package, present in every CNPG Postgres image.
- **Leave `operator.sbomGenerationEnabled` at `false`** — nothing reads SBOM reports
  (vulnerability reports do not need them; CI scans images with grype), and they are
  huge: ~580 of them were most of etcd's live data, `media`'s alone listed at 66 MB, an
  all-namespace `kubectl get sbomreports -A -o json` returned nothing, and every
  kube-apiserver held them in a ~5 GiB watch cache. Turning the flag off does not delete
  existing reports; clear them with `kubectl delete sbomreports -A --all`, then defrag etcd.
- **Leave `operator.infraAssessmentScannerEnabled` at `false`** — node-collector tries
  to `mkdir /etc/systemd`, which fails on Talos's read-only root filesystem.
- **Falco must use `driver.kind: modern_ebpf` on Talos, never the kernel module or
  legacy eBPF driver** — the kernel module needs `insmod` (unavailable on an immutable
  OS) and legacy eBPF needs kernel headers Talos does not expose. Modern eBPF uses
  CO-RE + BTF (`/sys/kernel/btf/vmlinux`) and needs no host OS access.
- **A Cleaner rule's `aggregatedSelection` must return `{resources = {{resource = obj}, …}}`,
  never a bare list of objects** — the controller unmarshals `resources` into
  `[]ResourceResult`, so a bare object leaves `Resource` nil and the controller
  segfaults on `GetKind()` (`executor/worker.go:721`). The crash only happens when
  there is something to delete, so a wrong-shaped rule can ship and silently delete
  nothing while merely restarting on a schedule boundary. Check the Lua return shape
  first if K8s-Cleaner is restarting on a 6h boundary.
- **Check `kubectl get cronjob kubent -n security -o jsonpath='{.status}'` and compare
  `lastSuccessfulTime` against `lastScheduleTime`** rather than trusting the absence of
  a firing alert — `ttlSecondsAfterFinished: 86400` deletes a failed Job (and its
  evidence) before three failures would otherwise retain it, so a self-deleting weekly
  failure is invisible unless the schedule is checked directly. Run
  `kubectl create job --from=cronjob/kubent` before any Talos/k8s upgrade.
- **Size `security-report`'s memory limit from the VulnerabilityReport volume, not the
  script** — it pulls every report as one `kubectl get … -o json` and pipes it to jq,
  and kubectl holds the decoded list at several times the JSON size. At 166 reports
  (33 MB of JSON, 2026-11-27) a `256Mi` limit was OOMKilled (exit 137) within 12 s,
  silently, two Mondays running; the same `lastSuccessfulTime` check as kubent (below)
  is how it surfaced. Re-measure with
  `kubectl get vulnerabilityreports -A -o json | wc -c` when the limit is hit again.
- **`.github/kube-linter-config.yaml`'s `checks.exclude` must be a flat list of check
  name strings, not an object with `objects:` keys** — the object shape fails config
  load, and if the workflow captures that failure into its own JSON output instead of
  erring, both base and PR violation counts silently read `0` and the gate passes
  without linting anything.
- **Never let a simplified invocation replace `.github/kube-linter-run.sh`'s leaf-dir
  discovery** (e.g. reverting to plain `kube-linter lint kubernetes/`) — kube-linter
  treats any directory containing a `kustomization.yml` as a kustomize root, renders
  it, and does not descend further. Every `apps/<ns>/kustomization.yml` renders only
  to Flux `Kustomization` CRs plus a `Namespace` — no pod specs — so pointing it at
  the repo root saw 6 files and **zero workloads**, and fixing the `checks.exclude`
  shape alone would only have moved the gate from 0-vs-0 to 19-vs-19, not to a real
  one. This is the same "passes loudly while doing nothing" failure class as the
  K8s-Cleaner `aggregatedSelection` bug above.

## Verify

```bash
mise exec -- kubectl get cronjob kubent -n security -o jsonpath='{.status}'
mise exec -- kubectl get pods -n security -l app.kubernetes.io/name=trivy-operator
mise exec -- kubectl get pods -n kube-system -l app.kubernetes.io/name=k8s-cleaner
```
