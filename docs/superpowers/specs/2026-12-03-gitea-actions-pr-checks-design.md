# Gitea Actions for the PR checks — design

> **Note, 2026-12-20:** Hermes Agent, its `hermes` namespace and the `hermes-sandbox`
> image were removed (see `design/decisions/hermes.md`). The Hermes PRs, the `hermes` Gitea
> merge test and the `hermes-sandbox.yml` workflow below are history; the runner, its
> egress limits and the merge restrictions still stand for any PR author.


Date: 2026-12-03. Status: approved by the owner 2026-12-03.

## Intent

Pull requests now open and merge on Gitea `lucid-void/homelab`, and GitHub only receives
`main` through a push mirror. The two PR gates, `manifest-scan` (kubeconform plus the
kube-linter delta) and `image-scan` (the grype/osv-scanner CVE delta), still run only on
GitHub PRs, so every merge since the move has been unchecked. This brings both gates
back, on Gitea, with the same verdicts and the same PR comments.

## Goals

- Both gates run on every Gitea PR that touches `kubernetes/**` (and their own files),
  with the same logic, thresholds and comment format as today.
- Their verdict jobs ("Manifest Scan Passed", "Image Scans Passed") are required status
  checks on Gitea `main`.
- Renovate's PRs get the CVE diff again.

## Non-goals

- **Image builds stay on GitHub Actions** (owner decision): `backup-tools`,
  `hermes-sandbox`, `postgres-cnpg-immich` keep building on pushes to the mirrored
  `main` and pushing to ghcr.io. The images must pull while Gitea or the cluster is down.
- No Docker, `container:` jobs or `services:` on this runner.
- No runner for other Gitea repos.

## Anti-goals (a failure even if the checks pass)

- **A PR can reach more than it does today.** Hermes opens PRs, and a PR's checks run
  that PR's own copy of the workflow files, so whoever can open a PR can run any command
  on the runner. The runner must hold nothing worth stealing and reach nothing internal
  beyond Gitea.
- **A job token gets a PR into `main` without the owner.**
- **Gitea runs the GitHub image-build workflows.**

## Approaches considered

| | Setup | Trade-off |
|---|---|---|
| **A (picked)** | `act_runner` in host mode: jobs run as processes inside one unprivileged runner pod | Fits both gates (they only download tools and run Python). Worst case for a malicious PR: an unprivileged pod with no credentials beyond its own job token |
| B | `act_runner` with a privileged Docker-in-Docker sidecar | GitHub-like job containers, but a PR gets a privileged daemon, which means root on the node and then the cluster |
| C | One fresh pod per job | Cleanest isolation; no mature Gitea controller exists for it |

The owner picked A on 2026-12-03.

## Design

### Runner image (built on GitHub, like the other images)

`kubernetes/images/gitea-runner/`: Debian slim, plus the `act_runner` binary at a full
pinned version, plus `git`, `curl`, `ca-certificates`, `python3` and Node.js (host mode
runs JavaScript actions such as `actions/checkout` with the image's own `node`). It runs
as a fixed non-root user. A GitHub workflow `.github/workflows/gitea-runner.yml` builds
it to `ghcr.io/lucid-void/gitea-runner`, copying `hermes-sandbox.yml`. Renovate tracks
the image pin and the `act_runner` version (custom regex manager, like pgvector).

### Runner deployment

- Namespace `gitea-runner`, a single-replica Deployment (`kubernetes/apps/gitea-runner/`).
- Not privileged: `runAsNonRoot`, all capabilities dropped, no privilege escalation,
  `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`. Pod Security
  `restricted` on the namespace.
- Labels: `ubuntu-latest:host`, so the ported workflows keep `runs-on: ubuntu-latest`.
- Registers as a **repository-level** runner on `lucid-void/homelab` only, so workflows
  in Hermes's other repos cannot use it. The registration token comes from the repo's
  Settings → Actions → Runners, sealed into `gitea-runner-secret` by a `seal-secrets.sh`
  script. The runner talks to Gitea over `http://gitea-http.gitea.svc.cluster.local:3000`.
- State: the `.runner` registration file lives on a small `nfs-client` PVC so restarts
  do not register a new runner each time. It gets a `coverage-audit` exemption ("recovery
  is re-registering").
- Work directories: `emptyDir`, wiped with the pod.
- Capacity: `capacity: 2` (owner decision): two jobs at a time, so `manifest-scan` and
  an `image-scan` matrix leg run side by side; further legs queue.

### Network (CiliumNetworkPolicy)

- No ingress.
- Egress allowed: cluster DNS; `gitea-http` port 3000; the Gateway VIP `172.16.20.50:443`
  (jobs use the `ROOT_URL` for checkout); and the internet as `0.0.0.0/0` minus
  `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` (tool downloads, GitHub, and the
  registries grype pulls images from, which are too many to list by name).
- Denied by the rules above: kube-apiserver, every other in-cluster Service, and the LAN
  (Synology, Proxmox, nodes, other LoadBalancer IPs).

### Workflows

- `.gitea/workflows/manifest-scan.yml` and `.gitea/workflows/image-scan.yml`, ported from
  `.github/workflows/`. **`.gitea/workflows/` must exist before the runner registers**:
  while it is absent, Gitea falls back to `.github/workflows/` and would run the image
  builds too.
- The GitHub copies of the two scan workflows are deleted, since GitHub no longer sees
  PRs. The three build workflows stay in `.github/workflows/`.
- The shared logic stays in `.github/scripts/` and `.github/kube-linter-*`, used by both
  sides; no move.
- `gh pr comment` and the `gh api` comment delete-and-replace become `curl` calls to
  Gitea's API (`/repos/{owner}/{repo}/issues/{n}/comments`) with the job's token.
- The "Free disk space" step in `image-scan` is GitHub-runner-specific and is dropped.
- `upload-artifact`/`download-artifact` stay if this Gitea version supports their v4;
  otherwise the builder pins the newest version it does support.

### Branch protection on Gitea `main` (owner, by hand)

- Required status checks: the two verdict jobs. The exact context strings are whatever
  Gitea reports after the first run; the builder records them.
- **Merge whitelist: `lucid-void` only.**
- **Approvals restricted to whitelisted users: `lucid-void`.** Without both, a Hermes PR
  could use its job token to approve itself and then merge.
- Then confirm `hermes` and the Actions bot cannot merge: open a test PR as `hermes`.

### Docs

`design/decisions/gitea-actions.md` (new) with the trust model and its rules, a routing
line in `AGENTS.md`; update `design/docs/gitops.md` and `design/decisions/images.md`
(where the gates run now), `hermes.md` (PR workflows run on the runner), and delete the
`design/TODO.md` item.

## Left to the builder

- `act_runner` version and config file shape (`config.yaml` via ConfigMap).
- Exact Node.js and Python versions in the image.
- Resource requests and limits: start from the GitHub runner's 2 CPU/7 GB budget, scaled
  down for two concurrent jobs; `image-scan` holds whole images in memory.
- The exact Gitea status-check context names.

## Owner steps

1. Enable Actions on the repo (Settings → Repository → Actions), if it is off.
2. Copy a runner registration token (Settings → Actions → Runners), run the seal script.
3. Set the branch protection above.
