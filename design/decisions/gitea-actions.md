# Gitea Actions — the runner and the PR checks

**Contents:** Current state (runners, Nix runner, trust model, caching, branch protection, workflows, rendered diff) · Rules · Verify

**Read before editing:** `kubernetes/apps/gitea-runner/`, `.gitea/workflows/`,
`.github/scripts/gitea_comment.py`, `.github/scripts/rendered_diff.py`, `kubernetes/images/gitea-runner/`,
`kubernetes/images/gitea-runner-nix/`

## Current state

The two PR gates, `manifest-scan` (kubeconform + the kube-linter delta) and
`image-scan` (the grype/osv-scanner CVE delta), run on Gitea Actions for every PR on
`lucid-void/homelab` (since 2026-12-03). The image builds stay on GitHub Actions and
ghcr.io, triggered by the push mirror's `main` (`design/decisions/gitea.md`). Gitea has
`[actions] ENABLED = true` in the HelmRelease, and Actions is ticked in the repo's
settings; both must stay on.

**Runners.** Three `gitea-runner` (formerly `act_runner`) pods, a StatefulSet in
namespace `gitea-runner`, spread across nodes; **host mode**: jobs run as processes
inside a runner pod, label `ubuntu-latest:host`, `capacity: 2` each (up to 6 jobs at
once). Image `ghcr.io/lucid-void/gitea-runner` (`kubernetes/images/gitea-runner/`,
built on GitHub): Debian slim with git, curl, jq, python3 and the runner binary from
`dl.gitea.com`. No Node.js in the image: the runner downloads its own pinned Node into
`~/.cache` for JavaScript actions, and its default `patch_actions` makes the stock
`upload-artifact`/`download-artifact@v4` work against Gitea.

- Registered at **repository level** on `homelab` only, so workflows in other repos
  cannot use it. An initContainer registers once with the sealed
  `gitea-runner-secret` (`kubernetes/apps/gitea-runner/seal-secrets.sh`); only that
  container mounts the token. Each pod registers under its own name
  (`gitea-runner-0..2`) into its own `data-gitea-runner-N` PVC, so a restart reuses it
  (init log: `already registered`). Adding a replica registers a new runner on start,
  which needs a valid registration token sealed in `gitea-runner-secret`.
- The runner talks to Gitea at `http://gitea-http.gitea.svc.cluster.local:3000`, and
  jobs get that same URL as `GITHUB_SERVER_URL`, so checkout never uses the Gateway.

**Nix runner** (`gitea-runner-nix`, own Flux Kustomization, `runner-nix/`). One pod,
label `nix:host` only, `capacity: 1`, 2Gi memory limit, registered at repository level
on `lucid-void/nixos-dotfiles` with its own sealed `gitea-runner-nix-secret`
(`seal-secrets.sh runner-nix`). It runs Nix **evaluation** only (`nix flake check
--no-build`, `nix eval`). Image `ghcr.io/lucid-void/gitea-runner-nix` is minimal, `FROM scratch`:
the static runner binary, the official Nix tarball's closure (single-user, owned by uid
1000) and the job tools (bash, coreutils, gitMinimal, nodejs-slim 24, ...) from a nixpkgs
commit Renovate moves, substituted, never built. Renovate moves only `NIXPKGS_REV`: its
git-refs datasource offers any nixpkgs ref (even the tag `v208`) as a newer
`NIXPKGS_BRANCH`, so a `nixpkgs` packageRule allows the current branch only. A new
NixOS release is a hand edit of `NIXPKGS_BRANCH` plus that rule's regex. Debian is only its build stage. No
distro glibc loader, so the runner config sets `node_download: false` and actions run on
the image's Node. Its one accepted Critical is libssh2, which Nix itself links (curl,
libgit2). `/etc/nix/nix.conf` on the read-only root sets flakes on, `sandbox = false` (no user namespaces in a restricted pod),
`allow-import-from-derivation = false` and `max-jobs = 0`, so any local build fails
with `local builds are disabled`. Substitution from cache.nixos.org still works. A job
can override all of this with `--option` or `NIX_CONFIG`, so eval-only guards against
mistakes; the hard bounds are the memory limit and emptyDir sizes. `/nix` is a 10Gi
`emptyDir` that the `seed-nix` initContainer fills from the image's `/nix` (store and
database, ~130 MB) once per pod, so a restart drops everything jobs fetched. Same pod
box and the same CiliumNetworkPolicy shape as the PR-check runners.

**Trust model.** A PR's checks run that PR's own workflow files, so anyone who can open
a PR can run any command in the runner pod. The pod is therefore
boxed:

- Pod Security `restricted`: non-root uid 1000, read-only root filesystem, all
  capabilities dropped, no service-account token.
- CiliumNetworkPolicy: no ingress; egress to kube-dns, Gitea's port 3000, and
  `0.0.0.0/0` minus `10/8`, `172.16/12`, `192.168/16`, `100.64/10`. Measured: the
  kube-apiserver, the Synology, node Talos ports, the Gateway VIP, Grafana and LiteLLM
  are unreachable; GitHub, Docker Hub and Gitea answer.
- What a job can still reach inside the pod: every job runs as the same uid in the same
  pod, so a job can read another running job's environment (`/proc/<pid>/environ`,
  including its job token), tamper with its workspace under `/work`, and leave a
  process running that does the same to **later** jobs until the pod restarts. It can
  also read the runner's `/data/.runner` credential. The job token of a same-repo PR
  can likely **write** to the repository: branch protection keeps it out of `main`,
  but other branches (Renovate's, agent sessions') are open to it.
- So the verdicts guard against **mistakes, not malice**: one malicious PR can falsify
  every check result until the pod restarts. What it cannot do is merge, reach `main`
  or GitHub, or reach the cluster or the LAN. Review a PR's diff, not only its green
  checks, above all an automated PR that touches `.gitea/` or `.github/scripts/`.

**Caching.**

- **Shared grype DB:** the `grype-db-refresh` CronJob (04:00 daily) runs
  `grype db update` into the `grype-db` PVC (RWX, ~3.5 GB unpacked) via a staging
  directory and a rename. The runner mounts it **read-only** at `/grype-db`, so no job
  can poison it. image-scan uses it when `grype db status` says `valid` and the build
  date is under 4 days old; otherwise the leg downloads a private copy, as before.
- **Runner cache server** (`cache.enabled`, `127.0.0.1`, `emptyDir` at `/cache`, wiped
  on restart) backs `actions/cache`. Both workflows cache their release downloads in
  `.ci-dl/` (gitignored). Any PR's job can write cache entries, so
  `.github/scripts/ci_tools.py fetch` re-downloads the upstream checksum file on every
  run and replaces any cached file that does not match. kube-linter publishes no
  checksum file and is never cached.
- The GitHub image builds use buildx's GitHub Actions layer cache (`type=gha`).

**Branch protection on Gitea `main`.** Required status checks
`Manifest Scan / Manifest Scan Passed (pull_request)` and
`Image Security Scan / Image Scans Passed (pull_request)`; merge whitelist, approvals
whitelist and push whitelist are `lucid-void` only, so a job token cannot approve and
merge its own PR.

**Workflows** (`.gitea/workflows/`), ported from the GitHub versions:

- No `paths:` filter: a required check that never reports blocks the merge. A PR that
  touches nothing scanned skips inside the job (`manifest-scan`'s `changes` step;
  `image-scan` gets an empty matrix) and both verdicts report success.
- Tools, the grype DB, `TMPDIR` and scratch files live in each job's `$RUNNER_TEMP`:
  the root filesystem is read-only and two jobs run at once.
- osv-scanner scans a tarball pulled with `crane` (`--archive`): it can only pull
  images through a Docker daemon, which the runner does not have.
- PR comments go through `.github/scripts/gitea_comment.py upsert` (deletes every
  comment carrying the marker, posts one); tests in `test_gitea_comment.py`. The
  shared scan logic stays in `.github/scripts/` and `.github/kube-linter-*`.

**Rendered diff** (`rendered-diff.yml`, `.github/scripts/rendered_diff.py`). One PR
comment with what the touched Kustomizations and HelmReleases render to before and after
the PR. Information only, never a required check.

- *Why:* a Helm value the chart never reads passes every other check (Falco's
  `falcosidekick.extraEnv`, Trivy's `operator.targetNamespaces`). The render is then the
  same on both sides, so an empty diff says nothing; the comment instead says
  **HelmRelease values changed, rendered output did not** and names the values.
- *How:* `flux build kustomization --dry-run` per touched Kustomization, `helm template`
  per HelmRelease, no cluster. flux-local was dropped: it is sunset upstream, renders the
  whole repo (15 s, 0.8 GiB, against 2 s and 0.1 GiB) and ignores `postRenderers`. Its successor
  `flate` renders this repo well from v0.8.3, but older releases never finish on a
  FluxInstance repo; worth another look, since it would replace most of the script.
- *Trust:* the `Render` job runs the PR's code with a `contents: read` token and no
  secrets. The `Comment` job checks out the base branch and only passes the text on.
  Measured: neither token can create a branch (403), but both can post a PR comment
  (201), also the read-only one. Both jobs still come from the PR's own workflow file and
  share the pod, so this too guards against mistakes, not malice (trust model above): a
  same-repo PR can edit the workflow to give itself a wider token.
- *Secrets:* values in `Secret` and `SealedSecret` objects are removed in memory before
  anything is written; a change in them shows as "hidden values changed". Tool errors are
  reduced to a fixed list of reasons, because stderr can quote content. Credentials a
  chart puts in ConfigMaps, env or arguments are hidden by key name and shape, which is
  best effort. The render never has a real secret: sealed variables and `valuesFrom`
  Secrets are placeholders, so what could leak is only what the PR itself has in git.
- *What stays hidden:*
  - one effective and one ignored value changed in the same HelmRelease: the output
    changed, so there is no notice, only the list of changed values to look for;
  - an ignored value in a **new** HelmRelease: there is nothing to compare it with;
  - a value that only matters on a live cluster (`lookup`, an API group missing from
    `API_VERSIONS` in the script) can get a false notice;
  - contents of a `valuesFrom` Secret, of CRDs, and of Kustomizations built from another
    repo (`gateway-api`, `keycloak-operator`);
  - values that differ on every render (generated certificates and passwords), masked as
    `<random>`, and chart version labels.

## Rules

- **Never give the runner a Docker daemon, `privileged`, or a `docker://` label** — any
  PR author would get root on the node. Workflows needing `container:` or `services:`
  do not belong on this runner.
- **Never turn on builds on `gitea-runner-nix`** (`max-jobs`, IFD, `sandbox = true`) —
  it is sized and boxed for evaluation; builds belong on a machine made for them.
- **The Nix runner needs its own CiliumNetworkPolicy** — the namespace has no default
  deny, so a pod no policy selects is unrestricted.
- **Never widen the runner's egress to a private range or an in-cluster Service** beyond
  Gitea — that hands it to every PR author. Re-run the probe in Verify after any change.
- **`.gitea/workflows/` must always exist** — when it is missing, Gitea falls back to
  `.github/workflows/` and runs the GitHub image builds too.
- **Never add a `paths:` filter to a required workflow** — PRs outside the paths never
  get the status and cannot be merged.
- **kubeconform's `-summary` JSON is `{resources, summary}`** — read `.resources[]`; a
  list-shaped jq fails and counts 0 errors next to a red verdict.
- **A non-manifest YAML under `kubernetes/` needs an `-ignore-filename-pattern`** in
  `manifest-scan.yml`, or every PR fails with
  `missing 'kind' key`.
- **Gitea's issue-comments endpoint has no paging** — one GET returns all comments; a
  page loop never ends once a PR has a comment.
- **Never mount `grype-db` writable in the runner, or cache anything without a
  checksum check** — the cache and the DB are shared by every later job, and any PR can
  write to what jobs can write to.
- **The CronJob's and the workflow's `GRYPE_VERSION` move together** (one Renovate
  package) — the DB schema follows the grype version.
- **Every tool pin in `image-scan.yml` and `rendered-diff.yml` needs a Renovate custom
  manager** — each has one. An old
  osv-scanner rejects new fields in OSV API responses (`unknown field "source"`), prints
  no JSON, and fails every scan that touches an affected advisory.
- **Never make `Rendered Diff` a required check, and never print a tool's stderr in it** —
  a chart download can fail, and stderr can quote a Secret.
- **`grype db status` exits 0 for an invalid DB** — read its `Status:` line.
- **Download Gitea release binaries from `dl.gitea.com`**, not gitea.com's release
  pages, which reset connections from GitHub's hosted runners.
- **Re-register the runner** by deleting `/data/.runner` (or the PVC) and restarting
  the pod with a fresh token sealed; reset the registration token in the repo's
  Settings → Actions → Runners afterwards.

## Verify

```bash
mise exec -- kubectl -n gitea-runner logs sts/gitea-runner -c runner | grep 'declare successfully'
mise exec -- kubectl -n gitea-runner logs sts/gitea-runner-nix -c runner | grep 'declare successfully'
mise exec -- kubectl -n gitea-runner exec sts/gitea-runner-nix -c runner -- nix --version
# Nix runner egress (its image has no curl): first two must be blocked, last two open
mise exec -- kubectl -n gitea-runner exec sts/gitea-runner-nix -c runner -- bash -c '
  for hp in kubernetes.default.svc:443 172.16.20.2:5000 cache.nixos.org:443 \
            gitea-http.gitea.svc.cluster.local:3000; do
    timeout 5 bash -c "exec 3<>/dev/tcp/${hp%:*}/${hp#*:}" 2>/dev/null \
      && echo "open    $hp" || echo "blocked $hp"; done'
# shared DB: last refresh, and the DB as the runner sees it
mise exec -- kubectl -n gitea-runner get jobs -l app.kubernetes.io/name=grype-db-refresh
mise exec -- kubectl -n gitea-runner exec sts/gitea-runner -c runner -- ls -l /grype-db/6
gt run list -R lucid-void/homelab -L 5
# the rendered diff, locally (flux, helm and yq on PATH through mise)
mise exec -- python3 .github/scripts/rendered_diff.py --base gitea/main --out /tmp/rendered-diff.md
# egress from the runner's own network identity: first two must fail, last two answer
mise exec -- kubectl -n gitea-runner exec sts/gitea-runner -c runner -- bash -c '
  for u in https://kubernetes.default.svc http://172.16.20.2:5000 https://github.com \
           http://gitea-http.gitea.svc.cluster.local:3000; do
    curl -sk -o /dev/null --max-time 5 "$u" && echo "open    $u" || echo "blocked $u"; done'
```
