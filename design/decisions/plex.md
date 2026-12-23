# Plex

**Read before editing:** `kubernetes/apps/media/plex/`

## Current state

`media` namespace, `replicas: 1`, `lscr.io/linuxserver/plex`. Web access is via
HTTPRoute; direct/GDM access is via a dedicated `pool-b` LoadBalancer at
`172.16.20.51:32400` (`ADVERTISE_IP` set to match, IP pinned with
`lbipam.cilium.io/ips`). Transcoding is CPU-only — no GPU device plugin wired in.

## Rules

- **Never let the pool-b IP drift to `.52`** — `172.16.20.52` is the Minecraft
  Velocity proxy's own pinned pool-b address; sharing or swapping breaks direct
  connect/GDM for one of the two services.
- **Pin the full linuxserver.io tag, never the short `X.Y.Z`** — lscr re-points the
  short tag at every rebuild without the upstream version changing, so it reads as a
  version but behaves as a rolling tag: Renovate sees nothing to bump and
  `imagePullPolicy: IfNotPresent` keeps serving the cached digest through a restart.
  Plex specifically needs its own Renovate regex because its tag carries an upstream
  git hash between the build number and the `ls` revision, unlike the other lscr
  images here.

- **Overnight OOM kills are the loudness analysis, not playback** — in the 02:00-05:00
  local window Plex runs several `Plex Transcoder` jobs at once, and each job decodes every
  audio track of its file, with one `loudnorm` filter per track. Three episodes with 14
  tracks each (42 filters) reached the 8Gi limit about 3 seconds after the jobs started
  (2026-12-23). The kill ends the job before it records a result, so Plex queues the same
  files after every restart.
- **Loudness analysis stays on, with a 14Gi memory limit** (owner decision, 2026-12-23) — do
  not fix the kills with "never" or by turning it off per library. 14Gi is an experiment:
  what three parallel jobs need is unmeasured, only that it is more than 8Gi. It is also the
  most to try on `cp-1`, where the config volume pins the pod: about 18 GiB is available
  there without Plex, so a full 14Gi leaves about 4 GiB for everything else.
- **Fallback if the kills continue: `LoudnessAnalysisThreads=1`** (not applied) — it makes
  Plex run one loudness job at a time. It is a hidden setting that Plex does not document.
  Unset, 1.43.6 runs a third of the CPUs it sees, rounded up, at most 8: 3 jobs on an 8-CPU
  node. It lives in Plex's `Preferences.xml`, not in git. `$PLEX_TOKEN` is the owner's token:
  `curl -X PUT "http://172.16.20.51:32400/:/prefs?LoudnessAnalysisThreads=1&X-Plex-Token=$PLEX_TOKEN"`
- **Memory per loudness job grows with the number of tracks and channels** — measured with
  Plex's own transcoder on synthetic 5.1 FLAC tracks: about 140 MB per track at the start,
  then flat at about 115 MB, so about 2 GB for 14 tracks and 6 GB for three such jobs. The
  E-AC3 decoder's share is not included: it needs a helper that could not be run outside
  the server.
- **The E-AC3 decoder leak was a different bug, fixed in Plex 1.43.6** — it caused the kills
  up to 2026-12-04, which stopped the day 1.43.6 was deployed. The kills since 2026-12-21
  happen on the fixed version ([Plex forum](https://forums.plex.tv/t/943677)).
- **`TranscoderTempDirectory` is `/transcode`, which no volume backs** — it is not a RAM
  disk, so transcodes don't count against the memory limit. If it ever becomes an
  `emptyDir` with `medium: Memory`, set a `sizeLimit` and add it to the limit.

## Verify

```bash
mise exec -- kubectl get deploy plex -n media -o jsonpath='{.spec.replicas}'
mise exec -- kubectl get svc -n media -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}'
```
