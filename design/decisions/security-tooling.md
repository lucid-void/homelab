# Security tooling

**Contents:** Current state · Rules · Verify

**Read before editing:** `kubernetes/apps/security/`, `kubernetes/apps/kube-system/k8s-cleaner*/`, `kubernetes/apps/kube-system/descheduler/`, `.github/kube-linter-config.yaml`, `.github/kube-linter-run.sh` (read-only)

## Current state

The `security` namespace carries `pod-security.kubernetes.io/enforce: privileged`,
required for Falco's privileged container plus `hostPath` volumes; trivy-operator
and security-report schedule fine under it too.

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

**Trivy reports to Gotify** — two CronJobs in `trivy-operator/report/` share `lib.sh`, the
`backup-tools` image and the `gotify-secret` token:

- `exploited-cve-check` (daily, 07:45 UTC) downloads the CISA catalog of known exploited
  vulnerabilities (KEV), matches its CVE ids against every VulnerabilityReport of any
  severity, and sends only matches it has not reported before, at priority 8 so the
  Telegram triage cannot drop them. A failed download (CISA and its mirror), an empty or
  invalid catalog, no readable report, an invalid accepted-risk file or an unusable memory
  sends "Exploited CVE check failed" and exits non-zero.
- `security-report` (Mondays, 08:00 UTC) lists workloads with an exploited vulnerability
  first, then those with a fixable Critical, then the rest. Each table shows at most 20 rows
  and says how many are left out. A source it cannot read becomes a warning at the top.

A match is by CVE id only, because the KEV product name can differ from the affected package
(a library is listed under one product and ships in many). It means "review this", not
"this can be reached".

The memory is the ConfigMap `security/exploited-cve-reported`: one key per namespace, image
without tag, and CVE, with the date it was last seen. It needs no volume and no backup;
losing it only sends every match once more. An image update that still holds the CVE is not
sent again. A match unseen for 30 days is forgotten, so a report that is briefly missing
during a rescan does not repeat the message. Flux creates the ConfigMap empty and leaves it
alone afterwards (`ssa: IfNotPresent`). The daily job's ServiceAccount can patch this
one ConfigMap and nothing else; the weekly job's ServiceAccount is read-only.

Accepted risks are in `report/accepted-risks.json`, reviewed through a PR. An entry covers one
CVE in one image in one namespace, needs a reason, and stops the match from being sent or
ranked as exploited:

```json
[{"cve": "CVE-2020-0001", "namespace": "media", "image": "docker.io/example/app", "reason": "why this is accepted"}]
```

**Falco** — chart `falcosecurity/falco` (`https://falcosecurity.github.io/charts`),
`driver.kind: modern_ebpf`, `allowSchedulingOnControlPlanes: true` (removes the
NoSchedule taint, so the DaemonSet runs on all 3 CP nodes with no extra tolerations).
Falcosidekick routes Warning-and-above to Gotify via `GOTIFY_TOKEN` from
`security/falco-gotify-secret` (provisioned by `gotify-bootstrap`). The env entry must sit
under `falcosidekick.config.extraEnv`: the subchart ignores a top-level
`falcosidekick.extraEnv`, and its own Secret then supplies an empty token (Gotify 401).
Notice events of the shell and Kubernetes API rules go to Gotify another way, as counts from
VictoriaLogs (`monitoring.md`, "Alerts on log lines"), because Falcosidekick's message
includes the command line.
Rule noise is cut with `customRules` (mounted at `/etc/falco/rules.d`) appending
`exceptions` to the upstream rule with `override: exceptions: append`, each one matching
a single source on every field Falco reports for it. Never disable a rule or raise
`minimumpriority` to silence it. An exception keyed on `proc.pname` (the 15-char kernel
comm) silently stops matching when the app renames its binary, so prefer `proc.exe`
(argv[0]) plus `proc.exepath`: the Tdarr Node exception is keyed on
`proc.exe=tdarr-ffmpeg` (Node copies jellyfin-ffmpeg to that name in the upper layer at
startup), because its parent comm differs between releases and from the grandparent
(`Tdarr_Node_Runt` parent, `Tdarr_Node_Rust` grandparent at 3.12.00). The server row is
still keyed on `proc.pname` (`Tdarr_Server_Ru`), so re-check it after a Tdarr upgrade. A container that
installs or downloads a tool at startup trips the same rule, so use an image that already
holds the tool (`backup-tools`, or busybox in plain `alpine`). The one exception is
`etcd-snapshot`, which downloads `talosctl` because it must match the Talos version: it
matches `/tmp/talosctl` in container `backup` of `kube-system` only. Falco reports the
normalized repository (`docker.io/library/alpine` for `image: alpine`). Validate a rules
change with the matching image:
`docker run --rm -v <dir>:/rules:ro falcosecurity/falco:<tag> falco -V /rules/falco_rules.yaml -V /rules/<custom>.yaml`.

Every pod that is meant to call the Kubernetes API has a row in `known_api_clients`
(`notice-exceptions.yaml`): namespace, image, container and binary. Add one with each new
controller or `kubectl` job, or it alerts when it first connects. `proc.exepath` is the
resolved path, not the image's entrypoint: `/bin/external-secrets` is
`/usr/bin/external-secrets`, and CNPG's `/manager` is `/operator/manager_amd64`. The Keycloak
operator and `coverage-audit` rows hold a Java and a Python version, so update them with
those images. `kube-system` needs no rows, the upstream rule skips it.

**K8s-Cleaner** — chart from the `k8s-cleaner` OCIRepository in
`kubernetes/flux/repositories/oci/`, runs in `kube-system`. Cleaner CRs (cluster-scoped, `apps.projectsveltos.io/v1alpha1`) live in
a separate `k8s-cleaner-rules` Flux Kustomization that depends on `k8s-cleaner`, so the
CRDs exist before any Cleaner resource is applied. Two rules: `succeeded-pods` (every
6h on the hour) and `failed-pods` (every 6h at :30) delete pods by phase cluster-wide.
`failed-pods` skips the `restore-drill` namespace, whose failed pods are the only record
of why a weekly drill failed (`backups.md`, "Restore drill"); add a namespace to its
`keep` table rather than writing a second rule.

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
  kubectl -n security scale deploy/trivy-operator --replicas=0
  kubectl -n security wait --for=delete pod -l app.kubernetes.io/name=trivy-operator --timeout=120s
  kubectl -n security delete jobs -l app.kubernetes.io/managed-by=trivy-operator
  kubectl -n <namespace> delete vulnerabilityreports,exposedsecretreports,configauditreports,rbacassessmentreports --all
  kubectl -n security scale deploy/trivy-operator --replicas=1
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
- **Check a weekly CronJob's `lastSuccessfulTime` against its `lastScheduleTime`** rather
  than trusting the absence of a firing alert — `ttlSecondsAfterFinished` deletes a failed
  Job and its evidence, so a weekly failure is invisible unless the schedule is checked.
- **Never use kubent for deprecated APIs** — its Helm collector reads every Secret in the
  cluster, and without it kubent sees only objects applied with `kubectl`, almost none here.
  `DeprecatedAPIRequested` covers this (`monitoring.md`).
- **Size the memory limit of `security-report` and `exploited-cve-check` from the
  VulnerabilityReport volume, not the script** — both fetch every report with one
  `kubectl get … -o json`, and kubectl holds the decoded list at about nine times the JSON
  size. At 33 MB of JSON a `256Mi` limit is OOMKilled (exit 137) before the script can send
  anything. Re-measure with `kubectl get vulnerabilityreports -A -o json | wc -c`.
- **Keep the KEV download's short connect timeout, retries and mirror** — `cisa.gov` leaves
  some connection attempts unanswered, so a single try would raise false failure alerts.
  The fallback is CISA's own GitHub mirror (`cisagov/kev-data`), used only when the download
  fails; an empty or invalid catalog alerts and is never replaced. All attempts together must
  stay under the job's `activeDeadlineSeconds`.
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
kubectl get cronjob security-report exploited-cve-check -n security
kubectl get configmap exploited-cve-reported -n security -o jsonpath='{.data}'
docker run --rm -v "$PWD/kubernetes/apps/security/trivy-operator:/w:ro" --entrypoint bash ghcr.io/lucid-void/backup-tools:<tag> /w/tests/test_reports.sh
kubectl get pods -n security -l app.kubernetes.io/name=trivy-operator
kubectl get pods -n kube-system -l app.kubernetes.io/name=k8s-cleaner
```
