# Image pinning

**Contents:** Current state · Rules · Verify · Mutable upstream tags: how to confirm, and the Renovate rules · Release age · No digest pinning or signature verification (accepted risk) · Image vulnerability scanning (CI)

**Read before editing:** `.github/renovate.json` (read-only — do not modify it here), `.gitea/workflows/image-scan.yml`, `.github/scripts/`, any manifest carrying an image tag

## Current state

Images are pinned to a minor semver or an exact tag (e.g. `traefik:v3.1`) — never a
rolling major tag (`latest`, `3`). Never add a digest (`@sha256:…`) to a tag — see
*No digest pinning* below.

Both custom runner images, `ghcr.io/lucid-void/gitea-runner` and
`ghcr.io/lucid-void/gitea-runner-nix`, use the same hand-bumped `v1.0.0` tag, which their
CI workflow re-pushes on every image change. Neither sets `imagePullPolicy`, so it
defaults to `IfNotPresent`: a rebuild reaches a pod only when the pod lands on a node
that has not cached the tag. To roll a rebuild out on purpose, bump `IMAGE_VERSION` in
the workflow and the tag in the manifests together.

**linuxserver.io (lscr) images are the exception and must use the full tag**, e.g.
`plex:1.43.3.10896-cb3ebc72d-ls321`, `sabnzbd:5.1.2-ls270`. lscr's short `X.Y.Z` tag is
mutable — it is re-pointed at every rebuild, several times a month, without the
upstream version changing, which makes it a rolling tag wearing a version number.
Renovate tracks the `ls` revision via four regex-versioning rules in
`.github/renovate.json`, grouped into one `linuxserver` PR so the fast rebuild churn
arrives as a single update. Four regexes because the tag shapes differ — table under
*Mutable upstream tags* below.

## Rules

- **Never pin an lscr image to the short `X.Y.Z` tag** — it defeats both gates at once.
  Renovate reports *no update available* (the string in git is already the newest
  `X.Y.Z`, so there is genuinely nothing to bump), and `image-scan` never sees the new
  image because no file changed. `imagePullPolicy` defaults to `IfNotPresent` (the tag
  is not `:latest`), so the node keeps serving the cached digest and a pod restart does
  not re-pull — the only escape is the tag string itself changing.
- **Re-validate the `linuxserver` Renovate regex rules whenever an lscr image changes
  its tag shape** — a regex that fails to parse a tag silently returns to "no update
  available", the same failure as running a short tag.
- **Pin `itzg/mc-proxy` as `<release>-javaNN`, never `javaNN-<release>`** — both names
  point at the same image, but Renovate's docker versioning cannot parse the second and
  skips it (`invalid-value`). With the first it offers newer releases of the same Java
  variant only, so no `packageRules` entry is needed. Plain `javaNN` is rolling.

## Verify

```bash
grep -n 'linuxserver' .github/renovate.json
grep -rn 'lscr.io' kubernetes/apps/media/
```

## Mutable upstream tags: how to confirm, and the Renovate rules

**linuxserver.io is the case that bit us.** A short lscr tag such as
`lscr.io/linuxserver/plex:<upstream version>` is mutable — lscr rebuilds the image
every few days (base-image and mod refreshes) and moves the short tag each time, while
the upstream release it names does not change. Two gates fail together, both silently:

- **Renovate reports no update.** The string in git is already the newest
  `X.Y.Z`, so there is genuinely nothing to bump. This is correct behaviour —
  do not go looking for a broken Renovate config.
- **`image-scan` never runs.** No file changes, so no PR, so no CVE diff.

And the cluster does not move either: `imagePullPolicy` defaults to
`IfNotPresent` (the tag is not `:latest`), so the node serves the digest it
cached the first time. **Restarting the pod does not re-pull.** Only the tag
string changing forces a new pull.

A short tag and `latest` resolving to the same index digest is how you confirm the
short tag is mutable:

```bash
TOKEN=$(curl -s "https://ghcr.io/token?scope=repository:linuxserver/plex:pull&service=ghcr.io" | jq -r .token)
curl -sI -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.oci.image.index.v1+json" \
  https://ghcr.io/v2/linuxserver/plex/manifests/1.43.3 | grep -i docker-content-digest
```

Compare that against what is actually running — the resolved digest, not the tag:

```bash
kubectl -n media get pod -l app.kubernetes.io/name=plex \
  -o jsonpath='{.items[0].status.containerStatuses[0].imageID}'
```

The fix is to pin the **full** lscr tag, which is immutable, and teach Renovate
to order those tags. `.github/renovate.json` carries four `regex:` versioning
rules because the shapes differ:

| Images | Shape | Example |
|---|---|---|
| plex | 4-part + upstream git hash + `ls` | `1.43.3.10896-cb3ebc72d-ls321` |
| sonarr, radarr, prowlarr, kavita | 4-part + `ls` (kavita has a leading `v`) | `4.0.19.2979-ls322`, `v0.9.0.2-ls121` |
| sabnzbd, tautulli, bazarr | 3-part + `ls` (tautulli and bazarr have a leading `v`) | `5.1.2-ls270`, `v2.19.2-ls257` |
| jellyfin | 2-part + Ubuntu base + `ls`, no separator | `12.1ubu2604-ls50` |

The jellyfin rule matches the `ubu####` segment but does not capture it — it tracks the
Ubuntu base, not Jellyfin, so capturing it would read a jump to `ubu2610` as an upstream
release.

All four share `groupName: linuxserver` so the churn arrives as one PR — lscr
rebuilds often enough that separate PR streams per image would crowd out everything
else.

**A regex that fails to parse a tag puts you straight back to "no update
available", with no error anywhere.** If lscr changes a tag shape, or a new lscr
image is added without a matching rule, the silence looks identical to "already
current". Re-validate by checking that every pinned tag still parses and that the
rule selects the newest tag in the registry.

## Release age

`minimumReleaseAge: "3 days"` holds every update until the release is three days old, so
a yanked or hot-fixed release never reaches a PR. `minimumReleaseAgeBehaviour:
timestamp-optional` goes with it: many registries publish no release timestamp, and the
default (`timestamp-required`) would hold those updates forever with no error — the same
silence as "already current".

## No digest pinning or signature verification (accepted risk)

Owner decision (Gitea #222).

- **Decision:** minor-semver (or lscr full) tags only. No digest pinning, no image
  signature verification.
- **Why:** with digests Renovate opens a PR for every upstream rebuild, too many to
  review. The remaining guards are tag pinning, `minimumReleaseAge`, and the
  `image-scan` CI gate.
- **Rejected:** digest pinning across the repo; Kyverno or cosign `verifyImages`, even
  for the custom `ghcr.io/lucid-void/*` images.
- **Accepted risk:** a re-pushed tag or a compromised registry or upstream image is
  pulled without any check that it is the image that was reviewed.
- **Revisit if:** a supply-chain incident hits an image we run; Renovate can group or
  auto-merge digest bumps so the PR volume stops being a cost; or the cluster gains
  anything exposed beyond the VPN-gated private network.

## Image vulnerability scanning (CI)

`.gitea/workflows/image-scan.yml` scans every container image a PR changes, so
Renovate bumps carry a CVE diff. It runs on Gitea Actions (`design/decisions/gitea-actions.md`);
required status check: `Image Security Scan / Image Scans Passed (pull_request)`.
osv-scanner reads a tarball that `crane` pulls (the runner has no Docker), and the
comment is posted by `.github/scripts/gitea_comment.py`.

osv-scanner reports as `--format gh-annotations`, written to stderr and captured to
`osv.gha`. Its table holds the same rows as the JSON format's
`results[].packages[].groups[]`, with the group's `max_severity` as the CVSS column,
but lists group IDs only, not aliases. `scan-report.py osv-check` fails the scan step
when osv-scanner exits other than 0 (clean) or 1 (vulnerabilities found), or when
its output does not parse. When a scan job dies without a result, the PR comment
names that image as **Scan failed**: `comment` takes the detect-images matrix, not
just the uploaded artifacts.

**Gate:** with a baseline (a tag bump), a PR fails on any Critical, High or
unknown-severity finding the running image does not already have, even when the upgrade
fixes more than it adds. With no baseline (a brand-new image) any Critical fails.

A finding is *already there* only when the baseline has the same advisory, for the same
package, in the same file, at least as severe (`new_findings` in `scan-report.py`):

- Never compare totals. Plex ls338 to ls339 failed on High 6 to 7 while nothing was new:
  the new `pebble` lists its Go modules, so an advisory it already had through `stdlib`
  matched again on `golang.org/x/net`.
- That case is the only exception: a `GO-` advisory seen on both `stdlib` and
  `golang.org/x/*` in one binary is one flaw, because the standard library contains
  copies of those modules. The comment lists it as matched again. Any other package or
  binary is new.
- An osv-scanner row can hold several advisory IDs, and a later ID stays when the first
  is fixed. Compare all of them, not the one shown. The row's CVSS is the highest in the
  group, so a member can look more severe in the baseline than it is alone.
- An unknown severity matches an unknown one or a baseline Critical. It matches any other
  severity only on the same version of the package: the advisory lost its score, the
  package did not change.
- Each baseline finding accounts for one new finding, so an extra copy is new.
- A baseline that cannot be scanned counts as empty: everything is new and the comment
  says so. Re-run the checks; if the old tag is gone, the owner decides.
- Version numbers in file paths are ignored. A file that moves for another reason makes
  its findings new.

### Images the detector misses

`image_evidence.py` is a second look that shares no parsing with `extract-images.py`: any
line of a changed manifest that shows an image, and that the extractor did not use, fails
the `Detect changed images` job. So does a workload or HelmRelease without any image. The
error names the file, the line and the fix. Exceptions are in
`.github/scripts/image-detect.toml`:

- `[[tag_only]]`: the chart takes only a tag; the entry names the real image, which is
  then scanned. Prefer this over `[[allow]]`.
- `[[allow]]`: nothing to scan, with a reason. An entry covers one rule and an exact
  number of findings, and fails when it no longer matches.

Most `[[allow]]` entries are charts whose default image is not named in the manifest.
**Those images are not scanned**, and neither is a chart bump that changes them.
Check every manifest with `python3 .github/scripts/image_evidence.py --all`.

### osv-scanner exceptions

`.github/scripts/osv-image-scan.toml`, osv-scanner's own ignore
config, applied to the new and the baseline scan. It holds approved exceptions only,
one exact advisory ID each, with the reason and links. A missing file, bad TOML or an
unknown key makes osv-scanner exit 127, which fails the scan step.

- `DEBIAN-CVE-2019-1010022` (glibc, CVSS 9.8, so a Critical in every
  Debian image that ships the package database). Debian rates it unimportant and lists
  no fix, and upstream does not treat it as a security issue, so no image bump clears it.
- `GO-2025-3833` and `GO-2026-5147` (oauth2-proxy): both fixed before the version we run,
  but the binary reports its version as `(devel)`, so osv-scanner cannot tell. Review both
  if the image is ever moved below 7.15.2.
- Use the ID osv-scanner prints: the bare `CVE-2019-1010022` matches nothing, and the
  log then says `has unused ignores`.
- The ignored finding is absent from the PR comment; the raw `osv.gha` artifact has a
  `has been filtered out because` line for each one.
- grype has no exception: it does not rate these Critical or High.
- To remove one, delete its `[[IgnoredVulns]]` block, for example once Debian ships a
  fix. If it was the last one, keep the file: the workflow needs it, and a file with
  only comments is valid.

### Output and scripts

Both scanners run on each image: **grype** (Anchore) and **osv-scanner** (Google).
Results are posted as a single PR comment with before/after/delta tables and
collapsible introduced/fixed CVE lists. Raw scanner output (grype JSON, osv-scanner
gh-annotations) is uploaded as a 30-day artifact.

Logic lives in `.github/scripts/`, not inline in the workflow:

| Script | Role |
|---|---|
| `extract-images.py` | Pairs old/new image refs across the diff |
| `image_evidence.py` | Fails on an image the extractor missed |
| `scan-report.py` | Normalises both scanners, computes the delta, renders the comment |

Three things make this repo-specific and are easy to get wrong if the workflow is
ever rewritten:

- **Renovate usually does not change a whole image reference.** The bjw-s
  app-template and Helm-values form splits the image across two lines, so a bump
  shows up as a lone `tag:` line with `repository:` sitting on an unchanged
  context line. Grepping the diff's `+`/`-` hunks for `image:` misses these
  entirely. `extract-images.py` instead extracts the full image set from the base
  and head versions of each changed file and diffs those sets.
- **osv-scanner v2 removed severity labels.** v1 exposed
  `database_specific.severity` as `CRITICAL`/`HIGH`; in v2 that field is always
  null and severity is only available as a CVSS base score on
  `groups[].max_severity`. Any filter keyed off the v1 field silently counts zero
  for every image — a dead gate that still reports green. `scan-report.py` bands
  the CVSS score instead. grype's `matches[].vulnerability.severity` is unaffected.
- **Never switch osv-scanner back to `--format json`.** The JSON reporter embeds
  every advisory in full, and Ubuntu advisories list every binary and version of
  every release: plain `ubuntu:24.04` gives a 79 MB report, and the Tdarr image
  needed more than 6 GiB. The runner pod OOM-kills, both legs of the PR die without a
  result, and the comment reads "No container image changes detected". gh-annotations does the same scan in about 0.5 GiB. **SARIF is no
  substitute:** its rule score is computed over a regrouped alias set and can
  miss a member (USN-9730-1 scored 5.9 in SARIF against `max_severity` 7.8),
  which would turn a High into a Medium.

Helm chart coordinates (`chart:` + `version:`, OCIRepository `url:`) are
deliberately not scanned — they are chart artifacts, not runnable images.

Tests, which the `Detect changed images` job also runs on every PR:
`python3 -m unittest discover -s .github/scripts`.

Test the extractor against a real PR without pushing:

```bash
git fetch gitea main <renovate-branch>
python3 .github/scripts/extract-images.py --base gitea/main --head gitea/<renovate-branch>
```
