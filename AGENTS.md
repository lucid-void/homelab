# Homelab — agent context

**Output shape:** lead with the action or answer; number multi-step work; say where we
are each turn; give time estimates in real units; end on one concrete next step; no
preamble, recap or sign-off. Full rules, only if asked about them:
`.agents/skills/i-have-adhd/SKILL.md`.

Talos Linux Kubernetes cluster on a private domain (`${CLUSTER_DOMAIN}`, written `<domain>` in docs), managed by FluxCD.
Everything is declarative and driven from git: VM templates (Packer), VMs + Cloudflare
DNS (OpenTofu, always applied by hand), node OS (talhelper, SOPS+age),
cluster workloads (Flux, from `main`).

## Hard rules

- **Never write a raw `Secret`** — seal it: `kubeseal --cert kubernetes/flux/pub-cert.pem --format yaml < /tmp/secret.yaml > <name>-sealed.yml`; the one exception is a Secret whose values are only `${SECRET_*}` placeholders that Flux fills from `cluster-secrets` (the two `cloudflare-secret.yml` files)
- **Never read or print secret material** — `recovery.key`, gitignored `*-secret.yml` plaintext, `kubernetes/flux/vars/cluster-secrets.yml`, `infra/terraform/terraform.tfstate*`, `kubernetes/talos/clusterconfig/`, decrypted SOPS output, `kubectl get secret -o yaml|json`; credentials have leaked into agent transcripts before, and each one then has to be rotated
- **Never hardcode the domain** — use `${CLUSTER_DOMAIN}` (the app's `ks.yml` needs `postBuild.substituteFrom` with `cluster-secrets`, and any existing `${...}` in that path must become `$${...}`); in docs write `<domain>`
- **Never use `Ingress`** — use `HTTPRoute`/`GRPCRoute` with `parentRefs: [{name: shared, namespace: gateway}]`
- **Never `kubectl apply` a config change** — it goes through git and Flux; `kubectl` is for diagnostics only; the bootstrap and recovery procedures in `design/runbook/` are the only sanctioned imperative steps
- **Never set `spec.targetNamespace`** on a Kustomization whose resources span namespaces — it overrides every explicit namespace field
- **Never use `nfsvers=4.1`** in a static PV — the Talos kernel supports NFSv4 only
- **Never use a rolling image tag** (`latest`, `3`) — and linuxserver.io images need the FULL tag, their short `X.Y.Z` is mutable
- **Never put Python at 0-indent** inside a YAML `|` block scalar — it breaks the kustomize parser
- **Never `apk add` without `timeout 300`** in a Job or initContainer — an unbounded stall wedges the pod Running with empty logs forever
- **Never run an `apk add` Job as non-root** — set `runAsUser: 0` AND `runAsNonRoot: false`; `runAsUser: 0` alone is rejected by the kubelet, and non-root fails at exit 99 with empty logs
- **Never install rclone from Alpine apk** where the filen backend is needed — it needs v1.69+, from `downloads.rclone.org`
- **Never trust `optional: true` on an app-template `envFrom`** — chart 3.7.3 strips it silently
- **Never assume a Helm values path took effect** — a wrong path is a silent no-op; render or check the live object
- **Size a workload from cAdvisor history in VictoriaMetrics** (7d working-set peak, CPU p95) — there is no metrics-server, so `kubectl top` and VPA have no data
- **Never push to or merge on GitHub** — the primary repo is Gitea `lucid-void/homelab`; GitHub gets `main` only, by a force-pushing push mirror, so anything landed there directly is wiped at the next sync. Open and merge PRs on Gitea; merging into Gitea `main` publishes the commit to public GitHub within seconds

## Tools

All tooling is on the `PATH`; call it directly:
`kubectl|flux|kubeseal|talosctl|talhelper|helm|kubeconform`

After editing a manifest, run `.agents/scripts/validate-manifests.sh <file>` — a schema
violation that reaches `main` wedges the whole Flux Kustomization, not just that file.
It takes ONE file: loop over files for more than one, a directory checks nothing. A
`SKIPPED:` line means the file was NOT validated, and exit 3 means kubeconform itself is
missing or does not run.

- **Clean up throwaway tests** — label their containers/volumes `agent-test=$id`, name their kind cluster `$id`, and set up this
  block before testing (cleanup also runs on failure). Never use `docker image prune -a` or `docker system prune`:
  ```bash
  before=$(mktemp); id="agent-test-$$-$RANDOM"
  docker image ls -q --no-trunc | sort -u >"$before"
  trap 'kind get clusters | grep -Fx "$id" | xargs -r -n1 kind delete cluster --name
    docker ps -aq --filter "label=agent-test=$id" | xargs -r docker stop
    docker ps -aq --filter "label=agent-test=$id" | xargs -r docker rm
    docker volume ls -q --filter "label=agent-test=$id" | xargs -r docker volume rm
    comm -13 "$before" <(docker image ls -q --no-trunc | sort -u) | xargs -r docker image rm
    rm -f "$before"' EXIT
  ```

Repo task runner: `justfile` — Packer, OpenTofu and SOPS helpers only, no Talos or
Kubernetes recipes.

## Network and storage

One flat `172.16.20.0/24`; every HTTPRoute lands on the Gateway VIP `.50`, and the pinned
LoadBalancer IPs `.51`–`.54` must not drift. IP plan and hardware: `design/docs/networking.md`;
storage classes and which data lives where: `design/docs/storage.md`.

## Which file to read

Read only the file for your task. A bare name is under `design/decisions/`. When a file
opens with a **Contents** list, read that, then only the section you need — never a
large file whole.

- adding or changing a service, Flux structure: design/docs/gitops.md
- a pod stuck Running or at `Status: Error`, zero logs, `backoffLimit` never fires, exit 99: jobs-and-scripts.md
- Flux Kustomizations, Flux version pins, `force: true` re-runs: flux.md
- HTTPRoute, DNS, certs, Gateway API: design/docs/networking.md
- Blocky, ad blocking, LAN resolvers, per-device DNS dashboards, node `nameservers`: dns.md
- Cilium config, MTU, ALPN, TCPRoute: cilium-gateway.md
- Postgres, CNPG, DB passwords, Reflector: cnpg.md
- PVCs, storage classes, NFS, Synology shares, `extraMounts`: design/docs/storage.md
- Sealed Secrets, OIDC bootstrap secrets: design/docs/secrets.md
- OpenBao, External Secrets Operator, `ExternalSecret`, unseal key, break-glass: openbao.md
- HelmRelease values, app-template, Reloader: helm-charts.md
- restic, rclone offsite copies, etcd snapshots, backup schedules, the weekly restore drill: backups.md
- VictoriaMetrics, VictoriaLogs, container logs, the Kubernetes audit log, Grafana, VMRule alert rules, workload sizing, Gatus, coverage-audit, UnPoller (UniFi metrics): monitoring.md
- Minecraft metrics, mc-monitor, world-size alerts: minecraft-monitoring.md
- Gotify, its app tokens, the Telegram alerts module: gotify.md
- Telegram bot (core, modules, commands): telegram-bot.md
- Trivy, Falco, kube-linter, k8s-cleaner: security-tooling.md
- pinning an image tag, lscr tags, Renovate regexes, the image-scan CI gate: images.md
- self-hosted Renovate, its Gitea account and tokens, its CronJob: renovate.md
- Gitea Actions, the gitea-runner, the PR checks in `.gitea/workflows/`: gitea-actions.md
- Keycloak, SSO, OIDC clients, realm, client roles: keycloak.md
- oauth2-proxy, a Keycloak login for an app without OIDC (Sonarr, Radarr, Prowlarr, Bazarr, changedetection, Suwayomi): oauth2-proxy.md
- Gitea, the primary repo, its push mirror to GitHub: gitea.md
- FreshRSS, Paperless, or Reactive Resume (OIDC and the app itself): oidc-apps.md
- Immich: immich.md
- Plex: plex.md
- Jellyfin the deployment, its Keycloak wiring: jellyfin.md
- Jellyfin plugins, its theme, the SSO plugin fork: jellyfin-ui.md
- watch history sync between Plex and Jellyfin, CrossWatch: watch-sync.md
- sonarr/radarr/prowlarr/bazarr/sabnzbd/seerr/suwayomi/kavita: media-stack.md
- Tdarr, transcoding, the `.tdarr-trash` directory, shrinking the media library: tdarr.md
- Minecraft servers, Velocity proxy, world data: minecraft.md
- RomM: romm.md
- Homebox: homebox.md
- Obsidian LiveSync: obsidian-livesync.md
- Proton Mail Bridge: protonmail-bridge.md
- changedetection.io, sockpuppetbrowser, its feed token: changedetection.md
- Proxmox OIDC: proxmox-oidc.md
- the LLM stack: llm.md
- service inventory, hostnames, auth model: design/docs/services.md
- UPS, NUT Pi, power-loss shutdown order: ups.md
- topology, nodes, IP plan, Netbird, `talconfig.yaml`: design/architecture.md
- a suspected break-in, bootstrap, upgrades, restore, recovery, VM provisioning (Packer, OpenTofu), NixOS VMs: design/runbook/CONTEXT.md
- accepted gaps: design/TODO.md (planned work: Gitea issues labelled `planned`, never this file)

## Keeping docs in sync

When you change IaC, update the one file this list routes to — design files describe the
**implemented** state, so reality wins over the plan. New gotchas go to
`design/decisions/<topic>.md`, never into this file; only add a line here if the rule
applies repo-wide. Never record a deployed version number: a stale pin reads as
authoritative and gets copied into manifests. Versions belong in a decision file only as
durable constraints (`rclone v1.69+`, Gateway API `<1.7.0`, homebox `0.25.0`).

After adding, renaming or removing a design file, run `.agents/scripts/check-doc-routing.sh`:
every name routed above must exist, and every design file must have a route. A file over 150
lines opens with a **Contents** list.

This file breaks the usual ~60-line limit for an entry file on purpose: the hard rules must
load every session, and the routing list is the catalog. Anything else goes to a design file.
