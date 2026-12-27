# Monitoring

**Contents:** Current state · VictoriaLogs · Alerts on log lines · Kubernetes audit log · Rules · Verify

**Read before editing:** `kubernetes/apps/monitoring/`, any `VMRule` or `VMServiceScrape`

## Current state

VictoriaMetrics (`vm-stack`) plus Grafana in the `monitoring` namespace (PSA
`privileged`), alerting routed to Gotify. Per-subject monitoring lives in its own Flux
Kustomization under `monitoring/` (e.g. `proxmox-monitoring`, `minecraft-monitoring`)
holding a scrape CR, a `VMRule` and a Grafana dashboard ConfigMap
(`grafana_dashboard: "1"`). vmagent runs `selectAllByDefault`, so adding one needs no
`vm-stack` HelmRelease edit.

Node-disk alerting lives in `vm-stack/vmrules.yml`: `NodeFilesystemAlmostFull` /
`NodeFilesystemCriticallyFull` at 80/90%, plus `SynologyShareAlmostFull` at 85%. The
80% warning sits above `imageGCHighThresholdPercent: 70` from `talconfig.yaml`, so
routine image GC churn stays quiet and an alert means GC ran and did not reclaim
enough.

`DeprecatedAPIRequested`, also in `vm-stack/vmrules.yml`, fires when any client calls a
built-in API that a later Kubernetes release removes (`apiserver_requested_deprecated_apis`
with a `removed_release`). An API server sets that gauge on the first such call and drops
it on restart, so the rule looks back a day and has no `for`: a one-off call is not lost and
a restart does not make it flap. To find the caller, search VictoriaLogs for
`"is deprecated in"`: client-go logs the API server's warning. The alert cannot see:

- which client made the call, or whether it still does: the series stays until that API
  server restarts, so after a fix the alert lasts until all three have restarted, plus a day
- a manifest nobody has applied since the API server started: Flux re-applies its own on
  every reconcile, but a Helm chart's manifests are only sent on install or upgrade
- deprecated CRD versions and built-in APIs without a removal date (`v1` Endpoints): their
  `removed_release` is empty
- APIs the running version already removed: those calls just fail
- a call made less than one scrape (3m) before that API server restarts

The Proxmox host (`pve-msa2`) has its own rules in `proxmox-monitoring`, including
`ProxmoxHostMemoryHigh` (over 90% for 15m, from node_exporter's `MemAvailable`; the host
sits near 81% from VM allocation, so it is the guard for resizing a VM; see
"Before resizing or adding a VM" in `design/runbook/operations.md`).

Certificate alerting lives in `cert-manager-monitoring`: a `VMServiceScrape` on the
cert-manager controller's metrics Service (labelled through the chart's
`serviceLabels`), and `CertManagerCertificateNotReady` (`Ready=False` for 1h),
`CertManagerCertificateExpiringSoon` (under 14 days left, so renewal at 30 days has been
failing for two weeks) and `CertManagerAbsent` (no certificate metrics for 1h, so the
other two can't fire). The scrape sets `honorLabels: true`: the metrics carry the
Certificate's own `namespace` label, which the target's `cert-manager` would otherwise
overwrite. Gatus's `[CERTIFICATE_EXPIRATION]` checks only colour the dashboard, because
the HTTP endpoints carry no `alerts:`.

Resource requests are sized from a 30-day VictoriaMetrics window — request ≈ p90,
limit ≈ 2x peak — queried as
`quantile_over_time(0.90, container_memory_working_set_bytes{metrics_path="/metrics/cadvisor",container!=""}[30d])`.
CPU is sized the same way from `container_cpu_usage_seconds_total` p95 over 7d, and memory
also against the working-set peak over that window. Every `container_*` selector needs
`metrics_path="/metrics/cadvisor"`. Both series come from the kubelet's cAdvisor endpoint;
there is no metrics-server.
Deliberately no memory limit on cilium-agent, cilium-envoy and the two democratic-csi
`driver` containers — OOMKilling the CNI or a CSI driver mid-mount is worse than the
overrun it would prevent.

### UnPoller — UniFi network metrics

`monitoring/unpoller` logs in to the UDM SE (`https://172.16.20.254`) with a local
read-only account from the OpenBao entry `monitoring/unpoller`. The five dashboards are upstream's
set for sites, clients, gateway, switches and access points, pointed at the
`VictoriaMetrics` datasource.

- **It cannot show which addresses a client talks to.** UnPoller has no collector for
  UniFi's traffic flows, so it can't find a device that uses `1.1.1.1` directly. That is
  only visible on the UDM itself.
- **Alert on `unpoller_prometheus_cache_age_seconds`, never on `unpoller_controller_up`.**
  When the UDM stops answering, UnPoller keeps serving its last good values with
  `controller_up` still at 1. `UnpollerDataStale` uses the cache age, which is `-1` until
  the first successful poll. A dead pod is `TargetDown`'s job.
- **The UDM's certificate is not verified.** It is self-signed for `unifi.local`, not for its
  IP. Pinning it (`ssl_cert_paths`) would break polling each time the UDM renews it, so
  the account must stay read-only and used for nothing else.
- **Two access point metrics exist but stay at 0**: `unpoller_device_vap_ccq_ratio` (on the
  U7 Pros) and `unpoller_device_bytes_total` (on every access point). The access point
  dashboard uses `unpoller_device_vap_satisfaction_ratio` and the summed per-network byte
  counters instead. Satisfaction is `-0.01` for a network with no clients, so filter `>= 0`.
- **Keep the dashboards' ConfigMaps out of Flux substitution** (the `substitute: disabled`
  annotation): one of them contains `${__series.name}`, which Flux would blank.

### Custom resources through kube-state-metrics

`customResourceState` in the `vm-stack` HelmRelease turns fields of a custom resource into
metrics. It holds one: `keycloak_oidc_client_has_errors`, for `KeycloakClientHasErrors`
(`vm-stack/app/vmrules.yml`). Another kind needs an entry there and a line in `rbac.extraRules`.
kube-state-metrics then watches every CRD in the cluster, which costs it some memory.

### coverage-audit — what is missing its standard wiring

A daily CronJob (`monitoring/coverage-audit`, 07:30) that reads the live cluster and
reports to Gotify every hostname on a `gateway/shared` HTTPRoute with no Gatus check or
no Homepage tile, and every PVC no backup CronJob mounts. Read-only, stateless, and it
sends nothing when there are no gaps. Deliberate gaps are listed with a reason in
`kubernetes/apps/monitoring/coverage-audit/app/exemptions.json`. SSO is out of scope:
`sso-audit` covers login gates (`design/decisions/keycloak.md`).

## VictoriaLogs — container logs

`monitoring/victorialogs` holds a `VLSingle` (storage), a `VLAgent` (one collector per
node, llm-1 included) and a `VMRule`, all run by the VictoriaMetrics operator from
`vm-stack`. The operator also makes the scrapes. Logs are kept for 30 days or 10 GB,
whichever is reached first; the cap drops whole days, oldest first. Data is on an
`nfs-client` PVC, not backed up. Query it in Grafana (Explore, datasource
`VictoriaLogs`); it has no route and no login of its own, so never give it one.

- **Keep the data on NFS** — owner choice over a local node disk
  (Gitea issue #210).
- **Never collect logs from an app that prints credentials** — the collector's
  `excludeFilter` skips the pods `protonmail-bridge-*` (a failed IMAP LOGIN is logged
  with the password) and `sonarr-*`, `radarr-*`, `prowlarr-*` (the Postgres connection
  string is logged at startup), and `bazarr-*` as a precaution. vlagent matches pod metadata only and cannot redact text
  inside a line, so the whole pod is excluded and its log files are never opened. Add a
  new *arr app, or any other app found doing this, to the filter before it is deployed.
  Only these cases are known; other apps have not been checked.
- **Trivy scan pods are excluded as noise** — `scan-vulnerabilityreport-*` in `security`
  print their whole report (almost half of all log lines), and the operator stores it as
  `VulnerabilityReport` objects. To debug a scan, read the pod with `kubectl logs`.
- **Removing a pod from the filter also ships what it already logged** — vlagent has no
  read position for it, so it reads the container's current log file from the start.
- **When VictoriaLogs or the NAS is down, each collector buffers on its node**, in
  `/var/lib/vlagent-data`, and sends the backlog afterwards. The buffer is capped at
  1 GB per node, then the oldest logs are dropped. `VictoriaLogsDown` fires after 15m.
  A clean stop loses nothing, but **a crash or OOM kill of VictoriaLogs does**: it accepts
  rows into memory and writes them to disk within about 5 seconds, and the collector
  deletes a block as soon as it is accepted. During a backlog that can be hundreds of
  thousands of rows.
- **Keep `GOMAXPROCS=2` on the `VLSingle`** — insert buffers scale with it and the default is
  every core of the node. At 8, four collectors sending a backlog OOM-killed it over and
  over at the 1Gi limit and about a third of the rows were lost (local test, 1.9M rows; it
  also happened on the first rollout). At 2 the same test lost none and stayed below
  600 MiB, also with five times the backlog. `-maxConcurrentInserts=2` does not
  replace it (within 40 MiB of the limit), and one sender queue per collector still ended
  in OOM kills.
- **The collectors' `job` label is `monitoring/vlagent-victorialogs`** — the operator scrapes
  them through a `VMPodScrape`, which adds the namespace; `vlsingle-victorialogs` comes from
  a `VMServiceScrape` and has none. A rule with the wrong one matches nothing.
- **`VictoriaLogsNodeNotCollected` checks that a collector is up, not that it sends rows** —
  llm-1 logs only a few lines a minute, so a row-rate check could fire on a healthy node.
  One collector that is up but reads nothing is therefore not alerted on.
- **Keep `logsPath` off its default** — with `/var/log/containers` the operator mounts
  the node's whole `/var/log` and `/var/lib`, and `/var/lib/kubelet` holds every Secret
  mounted on that node.
- **Do not enable `vlsingle` in the `vm-stack` chart instead** — with `vmsingle` also on,
  the chart adds an internal VMAuth and sends vmalert's metric queries through it, so all
  alerting would depend on one more pod. There is no value to turn that off.
- **The Grafana datasource and its plugin go together** — a provisioned datasource without
  its plugin stops Grafana from starting. The plugin (`grafana.plugins`) is downloaded from
  grafana.com onto Grafana's PVC once per version: later restarts work offline, but a new
  version or an empty PVC needs internet or Grafana does not start. Renovate does not
  track the pin.

## Alerts on log lines

A second `VMAlert`, `victorialogs`, evaluates LogsQL rules against VictoriaLogs and sends to
the same Alertmanager, so its alerts reach Gotify like any other. It exists because one
vmalert has one datasource. Its alert state goes to VMSingle, next to the metric alerts.

To add a log alert, write a `VMRule` with the label `monitoring/datasource: victorialogs` and
`type: vlogs` on the group. The `vm-stack` vmalert skips that label and this one selects it.
Without the label the rule goes to the metrics vmalert, which cannot run it.
`AlertingRulesError` covers both.

`suspicious-sessions` (`victorialogs/app/log-vmrules.yml`) holds four alerts:

| Alert | Fires on | Source |
|---|---|---|
| `KeycloakLoginFailures` | 5 wrong-credential logins in 10m, all realms | `LOGIN_ERROR` events, only the errors a wrong user or password gives |
| `ShellInContainer` | any event | the three Falco shell rules, after the exceptions in `security-tooling.md` |
| `UnexpectedKubernetesAPIClient` | any event | Falco `Contact K8S API Server From Container`, same exceptions |
| `LiteLLMAuthFailures` | 20 rejected requests in 10m | access log lines with 401, or 403/500 on `/mcp` |

- **LiteLLM answers 500, not 401, on `/mcp` when the key is missing or wrong**, so a broken MCP
  endpoint fires the same alert. A 403 elsewhere is a valid key asking for an admin route and
  is not counted.
- **Never put a log field that can hold a user name, client address, command line or token in
  a label or annotation** — group by namespace, pod and rule only, and let the reader open
  VictoriaLogs. Alert text leaves the cluster through Telegram.
- **Put the count's `filter` after `stats`, and keep `keep_firing_for`** — the window is
  short, so without it a slow repeat resolves and sends again each time.
- vmalert evaluates 30s behind real time, so a test event takes up to two minutes to arrive.

Test-fire, one at a time (replace `<domain>` and `<tag>`):

```bash
# KeycloakLoginFailures: sign in 5 times at https://sso.<domain>/realms/homelab/account
# with a user name that does not exist, so no real account is locked

# ShellInContainer
kubectl -n homepage exec -it deploy/homepage -- sh -c exit

# UnexpectedKubernetesAPIClient
kubectl run falco-test --rm -i --restart=Never --image=curlimages/curl:<tag> \
  --command -- curl -sk -o /dev/null https://kubernetes.default.svc.cluster.local/version

# LiteLLMAuthFailures
for i in $(seq 20); do curl -s -o /dev/null https://llm.<domain>/mcp/; done
```

## Kubernetes audit log

`monitoring/audit-log` is a Vector DaemonSet on the control-plane nodes. It tails the
kube-apiserver audit file, keeps the few events an alert or an investigation needs, and sends
them to VictoriaLogs as the stream `{log="kube-audit"}`, one flat record per event.

- **Filter at the collector, never in VictoriaLogs** — the API servers write several GB a day,
  mostly lease updates, which would push every other log out of the 10 GB cap. The filter keeps
  under 1 MB. vlagent cannot do this: it tails plain files but only drops fields, not lines.
- **`filter.vrl` is an allowlist of events and of fields.** It keeps sessions into pods, Secret
  reads by accounts outside `known_secret_readers`, RBAC writes, writes by people, and anonymous
  requests that were refused. Dry runs are dropped.
- **Never add `requestObject`, `responseObject` or the URL query to the record** — a body can hold
  a Secret and an exec URL holds the command line. The Talos audit policy logs metadata only; the
  filter does not depend on that.
- **It runs as uid 65534, the user that owns the audit files**, with a read-only mount of that one
  directory and no service account token. Never make it root or privileged.
- **Never set `type` on its `hostPath`** — the kubelet runs that check inside its own container,
  which has only `containers` and `pods` from `/var/log`, so the pod never starts. Without a type
  containerd mounts the host path, and creates an empty directory if the path is wrong;
  `AuditLogNotCollected` catches that.
- **Its read position lives in an `emptyDir`**: a new pod reads the current file from the start,
  so events can appear twice. Count with `count_uniq(audit_id)`. The API server deletes old audit
  files by size, which is a matter of hours on a busy node.
- **Fluent Bit was rejected**: its image has Critical findings and fails the `image-scan` gate for
  a new image. Vector's `distroless-static` image has none.

| Alert | Fires on |
|---|---|
| `KubernetesPodSession` | any exec, attach or port-forward, also a refused one |
| `KubernetesSecretRead` | any Secret read by an account outside `known_secret_readers`, or refused to one of them |
| `KubernetesRBACChanged` | any role or binding written by something other than Flux and the operators in the rule |
| `KubernetesAnonymousRefused` | 20 refused requests without a valid login in 10m, per API server |
| `WideRoleBound` | a binding to `cluster-admin`, `admin`, `edit` or another wide role, created in the last hour by anyone |
| `AuditLogNotCollected` | a control-plane node whose audit log is not read for 30m |

- **`WideRoleBound` reads kube-state-metrics, not the audit log** — a metadata event names the
  binding but not its role. A role reference cannot be edited, so a changed one is always a new
  binding. Add a new wide role to its list.
- **Normal admin work fires these alerts too**, on purpose: match them with what you just did. The
  one exception is the port-forward to the `vmsingle` pod that the VictoriaMetrics MCP opens by
  itself. That event is still stored.
- **Give each new controller that reads Secrets a line in `known_secret_readers`**, by exact name.

Test-fire, one at a time (`<tag>` as above). The refused calls change nothing:

```bash
# KubernetesPodSession
kubectl -n homepage exec deploy/homepage -- true

# KubernetesSecretRead: an account without rights, so nothing is read
kubectl -n default run audit-test --rm -i --restart=Never --image=curlimages/curl:<tag> --command -- \
  sh -c 'curl -sk -o /dev/null -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" https://kubernetes.default.svc.cluster.local/api/v1/namespaces/default/secrets'

# KubernetesRBACChanged: a role that grants nothing real, then remove it
kubectl -n default create role audit-test --verb=get --resource=pods --resource-name=none
kubectl -n default delete role audit-test

# KubernetesAnonymousRefused
for i in $(seq 30); do curl -sk -o /dev/null https://<api-vip>:6443/api/v1/secrets; done
```

`WideRoleBound` has no safe live test; `vmalert-tool unittest` covers it.

## Rules

- **`coverage-audit` matches Gatus and Homepage by regex, not a YAML parse** — it looks
  for `url: <scheme>://<host>` in `gatus-config` and `href: <scheme>://<host>` in the
  `homepage` ConfigMap's `services.yaml`, one per line. A URL written any other way (a
  multi-line scalar, a templated value) reads as "no check" and needs an exemption.
- **"Backed up" means mounted by a CronJob with `backup` in its name** — a PVC protected
  any other way (`pg_dump`, the Minecraft `mc-backup` sidecar) needs an exemption that
  says how. A backup job named without `backup` covers nothing as far as the audit goes.
- **A stale exemption is itself a finding** — one that no longer excuses anything is
  reported until it is deleted, so adding the Gatus check or backup job means removing
  the exemption in the same change. Patterns are globs matched against the whole
  hostname or `namespace/pvc`; an exemption with an empty reason is reported and
  exempts nothing.
- **An `UNDECIDED:` reason in `exemptions.json` is a backlog entry, not a decision** —
  it silences the audit for a gap nobody has ruled on. Each one needs a Gitea issue labelled `planned`.
- **`coverage-audit`'s Flux Kustomization has no `targetNamespace`** — it owns a Role in
  `homepage` beside everything else in `monitoring`, and `targetNamespace` would move
  both into one namespace.
- **A failed read fails the run rather than reporting gaps** — an API error, a missing
  ConfigMap key, a config in which the regex finds no host at all, or a malformed
  `exemptions.json` sends "Coverage audit failed" at priority 8 and exits non-zero. It
  must never degrade into "everything is uncovered".
- **Gaps that could not be delivered also fail the Job** — with Gotify down or
  `coverage-audit-gotify-secret` missing (it is `optional: true`), a run that found gaps
  exits non-zero so `KubeJobFailed` carries it. A clean run needs no token and stays
  green.
- **The Telegram bot's `/status` reads `ALERTS`, `kube_pod_status_phase`,
  `kube_deployment_status_replicas_unavailable` and `kube_cronjob_*` from VMSingle** —
  renaming or dropping those series (a kube-state-metrics or vmalert change) turns its lines
  red. Detail in `design/decisions/telegram-bot.md`.
- **Pin `metrics_path="/metrics/cadvisor"` on every `container_*` selector** — the
  kubelet exports `container_memory_working_set_bytes`, `container_cpu_usage_seconds_total`
  and the rest from two scrape endpoints (`/metrics/cadvisor` and `/metrics/resource`),
  so an unfiltered selector matches each container twice: an alert fires in duplicate,
  and a `sum by (...)` panel silently doubles. `kube_pod_container_*`
  (kube-state-metrics) has a single source and is unaffected. Verify with
  `count by (metrics_path) (<metric>{...})`.
- **Key a `VMServiceScrape` selector off a dedicated label
  (`monitoring.<domain>/scrape: <target>`), never `app.kubernetes.io/name`** —
  Flux `commonMetadata` rewrites that label on every resource in a Kustomization, so
  selecting on it silently matches the wrong Services or none.
- **The four `kube-apiserver-*` SLO rule groups are off, and must stay off while the
  apiserver scrape drops its histogram buckets** — `availability`, `burnrate`,
  `histogram` and `slos` are all built on `apiserver_request_sli_duration_seconds_bucket`,
  which the `kubeApiServer` scrape drops as the highest-cardinality series on a control
  plane already under leader-election pressure. Enabled, every rule evaluated to zero
  samples and fired a permanent (info) `RecordingRulesNoData`; `KubeAPIErrorBudgetBurn`
  read the empty burnrate recordings and could never fire. Re-enable the groups only in
  the same change that un-drops the bucket metric, and re-add an alertmanager route for
  `KubeAPIErrorBudgetBurn` only then — a route for an alert that cannot fire reads as
  coverage that does not exist. Real apiserver alerting is unaffected: the
  `kubernetes-system-apiserver` group (`KubeAPIDown`, `KubeAPITerminatedRequests`,
  `KubeAggregatedAPIErrors`, `KubeClientCertificateExpiration`) uses metrics outside the
  drop regex.
- **`ScrapePoolHasNoTargets` ignores the `minecraft-world-size` pool while both Minecraft
  servers are scaled to 0** — overridden through `defaultRules.rules.<Alert>.spec.expr`
  in the vm-stack HelmRelease (a `spec` override merges into the upstream rule; its
  annotations, `for` and labels survive). The pool scrapes a sidecar in the game pods,
  so with `replicas: 0` it is empty by design. The exception is keyed on the summed
  `kube_deployment_spec_replicas` of `matcha`+`vanilla` being 0, so it re-arms the
  moment either server is scaled up, and a missing kube-state-metrics drops nothing.
  Never exempt a pool unconditionally: an empty pool is usually a broken selector or a
  wrong port name.
- **Validate rules with `promtool check rules` before pushing** — it also checks
  annotation templates, not just PromQL.
- **Never combine `[BODY]` and `[CERTIFICATE_EXPIRATION]` on one gatus endpoint** — a
  `[BODY]` condition makes gatus read the response to the end, so Go returns the
  connection to the idle pool and a sub-90s `interval` keeps it alive indefinitely.
  Every later check reports the certificate from the *first* handshake, so the moment
  cert-manager renews `shared-tls` the endpoint goes red against a certificate no
  server is serving any more, while the service itself is fine. Endpoints without a
  `[BODY]` condition leave the body unread, get their connection closed, and
  re-handshake each interval — which is why only the one body-checking endpoint
  drifts.
- **Every `[CERTIFICATE_EXPIRATION]` endpoint needs `headers: {Connection: close}`** —
  the "endpoints without `[BODY]` re-handshake" claim above does not hold: after a
  `shared-tls` renewal all 31 cert-checking endpoints (1m and 5m
  intervals alike) stayed on the old certificate's countdown an hour later, while a
  fresh handshake from a pod on gatus's node got the new one. `Connection: close`
  makes Go drop the connection after each request (HTTP/1.1 and HTTP/2), so every
  check handshakes fresh. Confirm drift by comparing the dashboard's expiry with
  `kubectl run tlscheck -n monitoring --rm -i --restart=Never --image=curlimages/curl:<tag> --overrides='{"spec":{"nodeName":"<gatus-node>"}}' --command -- sh -c 'curl -svo /dev/null https://<host> 2>&1 | grep "expire date"'`
  — `kubectl debug` into the gatus pod does not work, its `runAsNonRoot` rejects a
  root debug image.
- **Keep `[CERTIFICATE_EXPIRATION]` thresholds well under the renewal window** —
  `shared-tls` renews 720h before expiry, so a `> 720h` condition trips exactly when
  cert-manager is *supposed* to act. The threshold is `> 360h`: red means renewal
  has been failing for 15 days.
- **A gatus endpoint asserts what "up" means for that service, and several here do not
  assert `200` on `/`** — the probe path is a judgement, so record it rather than
  rederive it:
  - **Keycloak** is checked at `/realms/homelab/.well-known/openid-configuration`
    because its real `/health` is on management port 9000 and the Gateway does not
    route it. The discovery document is also what every OIDC app fetches, so a `200`
    means SSO works, not merely that the pod answers.
  - **LiteLLM** is checked at `/health/liveliness` (`/health` needs the master key).
    That proves only the proxy process — it never reaches a model backend, so a
    dead one still shows green. Nothing else watches the external backends.
  - **Obsidian LiveSync and FreshRSS assert `401`, not `200`.** For LiveSync a `200`
    would mean CouchDB's `require_valid_user` had come off, i.e. the probe going green
    *is* the incident.
  - **Jellyfin SSO asserts `302`** at `/sso/OID/start/keycloak`, and needs
    `client.ignore-redirect: true` — without it gatus follows the redirect and reports
    *Keycloak's* status, so the check stays green while Jellyfin's end is broken. It
    exists because `/health` stays `200` through a completely broken login, while the
    SSO plugin is a third-party fork that Jellyfin's *Update Plugins* task upgrades
    unattended on every pod restart. Two limits worth knowing: gatus cannot assert on
    response headers, so this catches "SSO is broken" but not "the `302` carried a
    usable PAR `request_uri`"; and the probe is **not read-only** — each run pushes an
    authorization request that Keycloak stores until expiry, which is why it runs at
    `5m` rather than the usual `1m`. It also carries no
    `[CERTIFICATE_EXPIRATION]` condition: the `Jellyfin` endpoint already asserts that
    same host's `shared-tls` certificate every minute, and two endpoints asserting one
    certificate alert twice for one condition.
  - **Sonarr, Radarr and Prowlarr assert `302`** on `/initialize.json` with
    `ignore-redirect`, so a `200` (login gone, API key readable) goes red. `<App> API` asks
    for an open API path without a key and asserts `401`: `200` means the app no longer
    checks its key, `302` that outside API clients are cut off. `<App> app` asks the app
    itself at its in-cluster URL. **Bazarr** asserts `302` on `/`, which holds its API key, and
    has no API check because no path is open.
  - **changedetection and Suwayomi assert `302`** the same way, and have an `app` check each.
    `Changedetection API` asserts `403`, the app's answer to a missing key.
  - **Synology DSM** is checked at `nas.<domain>:5001`, not `synology.<domain>:5001`: DSM
    routes by hostname and the second name gets a `404` page. The unauthenticated
    `SYNO.API.Info` query returns `200` even when it fails, so the check asserts
    `[BODY].success`. It sets `client.insecure` because DSM's certificate is expired.
- **Never reinstall Goldilocks/VPA without metrics-server** — the recommender ingests
  nothing without it and emits only its configured floors, so every recommendation is
  fabricated. There is no metrics-server here; size workloads from the cAdvisor history
  described under **Current state** (*Resource requests are sized from…*).
- **Treat `kubelet_volume_stats_*` as reporting the backing filesystem, never the
  PVC, for both storage classes** — `openebs-hostpath` claims all report the node's
  `/var` (a plain directory, no quota; PSA `baseline` forbids `hostPath` on most
  namespaces, closing the node-exporter textfile workaround), and `nfs-client` claims
  all report the whole Synology `/volume2`, so every `nfs-client` PVC returns
  byte-identical capacity and usage. A per-PVC "almost full" alert on either class is
  really a node-disk or NAS alert wearing the wrong name, and two PVCs on one node
  produce duplicate alerts for one condition. Real per-directory size needs `du` run
  inside the pod — see
  `kubernetes/apps/media/minecraft/app/world-size-configmap.yml` for the pattern.
- **Keep Grafana's memory limit well above its working set.** The chart sets `GOMEMLIMIT` to
  about 90% of the limit by itself. With the limit at 512Mi and a p90 of 440 MiB, opening a large
  dashboard reached that target, pegged several cores in garbage collection for minutes, failed
  the health check and ended in an OOM kill. The symptoms read as a storage fault, including
  `database is locked` from SQLite, so check `lastState` and working set first.

## Verify

```bash
kubectl get vmservicescrape -A

promtool check rules kubernetes/apps/monitoring/vm-stack/app/vmrules.yml

# VictoriaLogs: all operational, and a collector on every node
kubectl -n monitoring get vlsingle,vlagent,vmalert,ds,pvc

# audit-log: filter tests, with the image tag from its daemonset.yml
docker run --rm -e NODE_NAME=test --tmpfs /data \
  -v "$PWD/kubernetes/apps/monitoring/audit-log/app:/config:ro" \
  -v "$PWD/kubernetes/apps/monitoring/audit-log/tests:/tests:ro" \
  timberio/vector:<tag> test /config/vector.toml /tests/filter.toml

# coverage-audit: unit tests, then a manual run of the CronJob
python3 -m unittest discover -s kubernetes/apps/monitoring/coverage-audit/tests
kubectl -n monitoring create job --from=cronjob/coverage-audit coverage-audit-manual
kubectl -n monitoring logs job/coverage-audit-manual
```
