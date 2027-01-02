# Flux

**Read before editing:** `kubernetes/flux/`, `kubernetes/apps/*/*/ks.yml`, `kubernetes/apps/flux-system/flux-operator/`, `kubernetes/apps/flux-system/flux-web/`, `kubernetes/apps/monitoring/flux-notifications/`, `kubernetes/bootstrap/`

**Contents** — read this list, then only the section you need:

- Current state
  - Flux Operator
  - Web UI
  - app-template chart source
- Rules
- Verify

## Current state

FluxCD reconciles everything under `kubernetes/apps/`. Every `Kustomization` object
lives in `flux-system`. Only some set `wait: true`, mostly operators and
infrastructure; most app Kustomizations do not, and none sets `healthChecks`.
`external-secrets-store`, `postgres-role-passwords` and the `*-secrets` ones that hold an
ExternalSecret add `healthCheckExprs`. Count them with:

```bash
kubectl get kustomizations -A -o json | jq '[.items[] | select(.spec.wait == true)] | length'
```

### Flux Operator

flux-operator installs and upgrades the Flux controllers from the `FluxInstance` `flux`
in `kubernetes/apps/flux-system/flux-operator/instance/fluxinstance.yml`. Two
Kustomizations in `kubernetes/apps/flux-system/flux-operator/ks.yml`: `flux-operator`
(the HelmRelease, chart from the cosign-verified `flux-operator` OCIRepository in
`kubernetes/flux/repositories/oci/`) and
`flux-instance` (`dependsOn: flux-operator`, so the CRD exists first). Both are
`prune: true`, so replaced values ConfigMaps and dropped RBAC are garbage-collected,
while the HelmRelease and the FluxInstance themselves carry
`kustomize.toolkit.fluxcd.io/prune: disabled`: deleting either would leave Flux
unmanaged or uninstall it, so Flux never does it, not even when its Kustomization
is removed.

- **No `spec.sync`.** The roots stay `home-kubernetes` + `cluster` in
  `kubernetes/flux/config/cluster.yml`; the FluxInstance only owns the controllers.
- **One Flux pin:** `spec.distribution.version`, exact. Bootstrap applies the same file
  (`kubernetes/bootstrap/flux/kustomization.yml` includes the `instance/` directory),
  so keep that directory to the FluxInstance alone. Renovate tracks it with a regex
  manager (`fluxcd/flux2` releases).
- **The operator chart is pinned twice**, the OCIRepository `ref.tag` and
  `kubernetes/bootstrap/helmfile.yml`;
  Renovate groups them as `flux-operator`. Its values file is shared by both.
- **No `distribution.artifact`:** the operator renders Flux from the manifests embedded
  in its own image (the documented air-gapped default), so a Flux version newer than
  the running operator knows leaves the FluxInstance Stalled, with the controllers
  still running. Renovate therefore puts `fluxcd/flux2` in the `flux-operator` group
  and holds it 7 days; a PR that bumps Flux without the operator waits for it.
- **The chart is cosign-verified** on the OCIRepository (`spec.verify`, keyless,
  subject `controlplaneio-fluxcd/charts/.github/workflows/release.yml@refs/tags/*`;
  source-controller reads the v3 bundle the charts repo stores as an OCI referrer).
  The OCIRepository and not `HelmRelease.chart.spec.verify`, because the datree CRD
  catalog the local validator uses does not yet know `matchOIDCIdentity` there. A bad
  signature fails the OCIRepository and leaves the running operator as it is. The
  operator **image** is pinned by tag only, and the bootstrap helmfile install is not
  verified.
- **Controller tuning lives in `spec.kustomize.patches`** (concurrency, QPS, 2 CPU/2Gi
  limits, memory requests, Helm OOMWatch), carried over from the old `flux` Kustomization.
  `cluster.networkPolicy: false` replaces the old NetworkPolicy-delete patch.
  `cluster.size` is left unset so the operator adds no sizing of its own on top.
- **Why the operator:** FluxReport and `get_flux_instance` for the MCP and the bot,
  upgrades as one field, and the Web UI (below).

The adoption: the operator server-side-applies the same objects the old `flux`
Kustomization applied and marks them `kustomize.toolkit.fluxcd.io/ssa: Ignore` and
`prune: Disabled`. The operator's render differs in two pod-template fields
(`--events-addr` with the namespace written out, a `safe-to-evict` annotation), so
each controller rolled once at cutover. The old `flux` Kustomization was kept
`suspend: true` + `prune: false` through the cutover so nothing it applied was
garbage-collected, then deleted with its `flux-manifests` OCIRepository. Because its
last applied spec was `prune: false`, deleting it left its inventory in place.
image-reflector, image-automation and source-watcher were dropped from `components`
in the same cleanup (unused: no Image* or ArtifactGenerator objects existed). They
were kept through the cutover on purpose: the operator deletes only components it
owns, so dropping them in the adopting change would have orphaned them.

- **Components are the four core controllers.** Adding image automation or
  `ArtifactGenerator` back means adding the component here first.

**No way back to the old install.** The two-commit rollback (disable the FluxInstance's
reconcile, then un-suspend the old `flux` Kustomization) existed only while that
Kustomization did; the cleanup deleted it. Flux is now operator-managed only: fix
forward through the FluxInstance. Never delete the FluxInstance while the operator
runs: its finalizer uninstalls Flux.

### Web UI

The Web UI at `flux.<domain>` is a **separate unit**: Kustomization `flux-web`
(`kubernetes/apps/flux-system/flux-web/`) with a second release of the same chart, from
the same verified OCIRepository, in `web.serverOnly` mode. It runs a standalone
Deployment `flux-web` that serves only the UI, with no CRDs and no operator RBAC.
The operator release keeps `web.enabled: false`. The split is deliberate: the UI needs
the Keycloak client Secret and the domain, and a `valuesFrom` Secret that is missing
fails its HelmRelease. Inside the `flux-operator` release, that would leave
`flux-operator` NotReady and freeze `flux-instance` through `dependsOn`. On its own,
it only takes the UI down. Removing the UI is a plain revert of `flux-web/`: pruning
it uninstalls only the UI release.

- **Login:** Keycloak client `flux` (gate `user`, claim `flux_roles`). The impersonation
  CEL sets username `keycloak:<sub>`, prefixed so a Keycloak username can never name a
  Kubernetes user or ServiceAccount, and groups `keycloak:flux:<role>`.
- **One client secret:** `keycloak/flux-client-secret` (sealed), mirrored to
  `flux-system` by Reflector, read by the HelmRelease's `valuesFrom`.
- **RBAC** (`flux-web/app/rbac.yml`). `user` is bound to `flux-web-viewer`, our own
  role: read Flux objects, pods, services, events and workloads, **no Secrets**. The
  chart's `flux-web-user` is created but deliberately left unbound, because it grants
  `get` on `*/*`, Secrets included. `admin` is bound to the chart's `flux-web-admin`,
  which reads every Secret and can patch, suspend and reconcile any Flux object (the
  FluxInstance too). That is enough to delete what a Kustomization or the FluxInstance
  manages. It can also restart workloads and delete pods: cluster admins only.
- The chart's web NetworkPolicy is off, like everywhere else in this cluster.

The UI server itself is **cluster-admin-equivalent**. Its ServiceAccount role
`flux-web-view` (from the chart) can read every object, Secrets included, and
`impersonate` any user or group, so whoever controls the `flux-web` pod controls the
cluster. Accepted risk. What limits users is the Keycloak
login (gate `user`) plus the roles the impersonated groups are bound to:
`flux-web-viewer` and `flux-web-admin`.

Failure alerting is `kubernetes/apps/monitoring/flux-notifications/`
(`dependsOn: gotify-bootstrap`; `Alert`/`Provider` are `notification.toolkit.fluxcd.io/v1`,
which needs Flux 2.10+): one `Provider` (`type: generic` →
`http://gotify.monitoring.svc.cluster.local/message`) plus one `Alert` at
`eventSeverity: error`, both in `monitoring`. Auth is the `flux` Gotify token in
`monitoring/flux-gotify` under the key **`headers`**, holding `X-Gotify-Key: <token>`
(written by `gotify-bootstrap`). This closes the meta-hole: Flux deploys the
metrics-alerting stack, so without it Flux itself could fail silently.

Notification-controller has no namespace wildcard
([nc#784](https://github.com/fluxcd/notification-controller/issues/784)), so coverage is
two layers:

- `Kustomization` / * / `flux-system` — catches every build and apply failure, in any
  namespace, because every Kustomization is in `flux-system`. It is **not** a gapless
  backstop for HelmReleases: only a Kustomization with `wait: true` goes NotReady when a
  HelmRelease it applied fails to install. Without `wait: true` the HelmRelease object
  applies cleanly, the parent reports Ready, and this layer stays silent.
- `HelmRelease` / * / `<ns>` — enumerated per namespace in
  `flux-notifications/app/alert.yml`. For a HelmRelease under a Kustomization without
  `wait: true` this is the **only** layer that reports a failed install or upgrade.

The generic payload carries no `priority`, so these land at Gotify priority 0 (still
forwarded to Telegram).

### app-template chart source

- **One `OCIRepository`, `app-template`, is shared by the app-template HelmReleases**
  (`kubernetes/flux/repositories/oci/app-template.yml`, `spec.chartRef`). All apps run one
  chart version, so an update is one changed line. The accepted cost: an update reaches
  all of them at once.
- **Moving the apps is in progress** (Gitea issue 365). A HelmRelease still on
  `chart.spec` uses the `bjw-s` HelmRepository; keep it until none does. Until then
  Renovate sees the two forms as two packages.
- **The chart is cosign-verified** (keyless, subject
  `bjw-s/helm-charts/.github/workflows/chart-release-steps.yaml@refs/heads/main`).
- **`ghcr.io/bjw-s/helm` stops at 3.7.3.** Newer releases are published under
  `ghcr.io/bjw-s-labs/helm`, so a chart upgrade changes the URL too, and the signer
  identity must be checked again.
- **The switch restarts no pod:** Flux adds the digest to the chart version, and
  app-template puts `helm.sh/chart` on object metadata only, not on pod templates.

## Rules

- **Only put resources in a `targetNamespace` Kustomization when every one of them
  belongs in that namespace** — `spec.targetNamespace` overrides the namespace on ALL
  namespaced resources unconditionally, including resources carrying an explicit
  `metadata.namespace`.
- **Never let `wait: true` alone gate an app on a custom resource whose controller fills in
  the status later** — an object without conditions counts as healthy. Seen live:
  `homebox-secrets` went Ready 39 ms after creating its ExternalSecret, and Homebox was
  recreated onto a Secret that did not exist. Add `healthCheckExprs` with
  `has(status.conditions) && status.conditions.exists(c, c.type == 'Ready' && c.status == 'True')`.
  Not the `filter(...).all(...)` form from the Flux docs: that is true for an empty list. With
  no `status` at all the expression errors (`no such attribute`); Flux then keeps waiting and
  fails at `timeout`, and `retryInterval` tries again (tested live).
- **Never prune or delete the FluxInstance or the flux-operator HelmRelease** — deleting
  the FluxInstance uninstalls Flux. Both carry `kustomize.toolkit.fluxcd.io/prune:
  disabled` for this; keep that annotation if you move or rewrite either file.
- **Bump the flux-operator chart in the OCIRepository and the bootstrap helmfile together**
  — otherwise a rebuild installs a different operator than the one running.
- **Before a Flux minor upgrade that removes an API version, clear that version from
  every CRD's `status.storedVersions`** — the dry-run fails on a stored version even
  with zero objects of that kind. Symptom is *only* the FluxInstance going NotReady
  (and `flux-instance` with it) with
  `... missing from spec.versions; v1beta2 was previously a storage version`;
  controllers stay on the old version and nothing else breaks. Confirm no objects exist,
  then:
  `kubectl patch crd <name> --subresource=status --type=merge -p '{"status":{"storedVersions":["v1"]}}'`.
  The three `image.toolkit.fluxcd.io` CRDs are the ones that bite — unused here, but
  installed by the Flux manifests.
- **Set `force: true` on the Flux Kustomization of every bootstrap Job** — Job spec is
  immutable, so editing the manifest while the old Job still exists (inside its
  `ttlSecondsAfterFinished` window, or still Running) fails the dry-run with
  `spec.template: Invalid value` / "field is immutable" and takes the Kustomization
  NotReady. `force: true` makes Flux delete+recreate it; the manual escape is
  `kubectl delete job <name> -n <ns>`. `gotify-bootstrap` sets it. This applies to
  every bootstrap Job, not just that one.
- **Expect `helm uninstall` to report an error when an app is removed with its
  namespace** — Flux prunes the Namespace and the HelmRelease in the same apply, the
  namespace goes `Terminating`, and any chart `post-delete` hook then fails to create
  its Job: `forbidden: unable to create new content in namespace <ns> because it is
  being terminated`. Helm logs `uninstallation completed with 1 error(s)` and the next
  reconcile logs `uninstalled Helm release for deleted resource` — the release is gone
  either way. A chart `post-delete` hook whose only job is deleting objects in the
  namespace that is already going away is harmless. Before dismissing it, check what the
  hook actually does: one
  that reaches *outside* the namespace (an external database, an object store) really
  would be skipped, and that work then falls to you.
- **Deliver a bootstrap Job's script through `configMapGenerator`** — the hash-suffixed
  ConfigMap name changes when the script changes, which changes the Job's pod spec,
  which makes `force: true` re-run the Job. That is what turns "edit the script" into
  "re-run now".
- **Do not use Reloader to re-run a Job** — it does support Jobs (`ReCreateJobFromjob` =
  delete+recreate; CronJobs get `CreateJobFromCronjob`, an immediate Job off the
  template), but it fires on in-place ConfigMap *content* updates while a hash-suffixed
  generator produces new **names**, so there is nothing for it to see
  (`--reload-on-create` is off on this install). `force: true` is needed anyway for
  edits to `job.yml` itself.
- **Label a ConfigMap or Secret with a fixed name that `substituteFrom` or `valuesFrom`
  reads with `reconcile.fluxcd.io/watch: Enabled`** — without it a changed value waits for
  the next `interval`. In a SealedSecret the label goes in `spec.template.metadata`. A
  `configMapGenerator` ConfigMap does not need it: its name changes with its content.
  The label does nothing for a Reflector mirror such as `flux-system/flux-client-secret`:
  Reflector does not copy labels, so after rotating that secret run
  `flux reconcile helmrelease flux-web -n flux-system`.
- **After adding a new app token to `gotify-bootstrap`, add its Secret to
  `gotify-bootstrap/app/rbac.yml` and update the echo log at the end of the job
  script** — otherwise the Job fails, or under-reports what it provisioned.
- **A HelmRelease in a new namespace needs its own eventSource on the `Alert`** —
  mandatory when its Kustomization lacks `wait: true`: nothing else reports a failed
  install, so a forgotten entry means a silent failure. With `wait: true` the
  `flux-system` layer still catches it, but slowly and without naming the release.

## Verify

```bash
# the Flux pin and the operator's two pins
grep -n 'version:' kubernetes/apps/flux-system/flux-operator/instance/fluxinstance.yml
grep -n 'tag:' kubernetes/flux/repositories/oci/flux-operator.yml
grep -n -A3 'name: flux-operator' kubernetes/bootstrap/helmfile.yml

# operator, instance and report
kubectl -n flux-system get fluxinstance flux
kubectl -n flux-system get fluxreport flux

# stored versions on a CRD, before an upgrade that drops an API version
kubectl get crd <name> -o jsonpath='{.status.storedVersions}'

# a bootstrap Job's Kustomization really forces
kubectl get kustomization <name> -n flux-system -o jsonpath='{.spec.force}'
```
