# Renovate

**Read before editing:** `kubernetes/apps/renovate/`, `.github/renovate.json`

## Current state

Self-hosted Renovate, a CronJob in namespace `renovate` (`renovate/app/cronjob.yml`),
against Gitea `lucid-void/homelab`, the primary repo. GitHub only receives `main` from
Gitea's push mirror (`design/decisions/gitea.md`), so a hosted GitHub app cannot see the
work.

- **Runs hourly** (`concurrencyPolicy: Forbid`, `emptyDir` cache). The repo config's
  `schedule: every weekend` still decides when branches and PRs are created; the other
  runs only rebase and refresh the Dependency Dashboard issue.
- **Reaches Gitea in-cluster:** `RENOVATE_ENDPOINT` is the `gitea-http` Service and
  `RENOVATE_GIT_URL=endpoint` makes git clone and push over the same URL instead of the
  `clone_url` Gitea's API returns (the public hostname, through the Gateway).
- **One repo, no discovery:** `RENOVATE_REPOSITORIES=["lucid-void/homelab"]`,
  autodiscover and onboarding off, `requireConfig: required`. The config is the existing
  `.github/renovate.json`, unchanged from the GitHub app era.
- **Account:** `renovate` is an SSO account created through Keycloak (group
  `/gitea/user` only), a *Write* collaborator on `homelab` only. Its token
  has repository and issue read-write, user and organization read, repository access
  *All* (a token limited to chosen repos cannot carry the user and organization scopes).
- **GitHub token:** a fine-grained PAT with public-repo read-only access and no
  permissions, for changelogs and the `github-releases` datasource (pgvector).
  Unauthenticated, GitHub allows 60 requests an hour.
- Both tokens come from OpenBao, entry `renovate/renovate`; how to change them: `openbao.md`,
  "Service tokens". `kubernetes/apps/renovate/seal-secrets.sh` (hidden prompts) writes the sealed
  copy `renovate-secret`.

## Rules

- **Never let Renovate commit as its Gitea account's default email** — Gitea's no-reply
  address contains the private domain, and every commit merged into `main` is pushed to
  public GitHub. `RENOVATE_GIT_AUTHOR` pins `renovate@homelab.invalid`.
- **Never turn on `automerge` or `platformAutomerge`** — merging into Gitea `main` is
  publishing to GitHub and deploying through Flux; the owner merges every PR, after reading the CVE
  and manifest gates (`design/decisions/gitea-actions.md`).
- **Never disable Renovate with `"enabled": false` in `.github/renovate.json`** — that
  file is the only config; to pause it, suspend the CronJob in git
  (`spec.suspend: true`).
- **The root filesystem stays writable** — the image's containerbase installs tools at
  run time under `/opt/containerbase` and the user's home.

## Verify

```bash
# trigger a run now instead of waiting for :17 (a run, not a config change)
kubectl -n renovate create job --from=cronjob/renovate renovate-manual-$(date +%s)
kubectl -n renovate logs -f job/<that job>
# a healthy run ends with "Repository finished" and no WARN about authentication
```
