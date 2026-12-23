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

- **Overnight OOM kills are the loudness analysis, not playback** — the Butler (02:00-05:00
  local) runs three `Plex Transcoder` jobs at once, and each job decodes every audio track
  of its file in one process, with one `loudnorm` filter per track. Three episodes with 14
  tracks each (42 filters) reached the 8Gi limit about 3 seconds after the jobs started
  (2026-12-23). The kill ends the job before it records a result, so Plex queues the same
  files after every restart. How much memory these files need in total is not known.
- **Fix it in Plex, not with the memory limit** — set Settings > (server) > Library >
  "Analyze audio tracks for loudness" to "never". It lives in Plex's own preferences, and
  the linuxserver image has no variable for it. Forum users report that "never" also
  removes the loudness values already stored for music. The per-library "Enable loudness
  analysis" switch keeps those, but reports differ on whether the Butler obeys it.
- **The E-AC3 decoder leak was a different bug, fixed in Plex 1.43.6** — it caused the kills
  up to 2026-12-04, which stopped the day 1.43.6 was deployed. The kills since 2026-12-21
  happen on the fixed version, so waiting for that fix does not help
  ([Plex forum](https://forums.plex.tv/t/943677)).
- **`TranscoderTempDirectory` is `/transcode`, which no volume backs** — it is not a RAM
  disk, so transcodes don't count against the memory limit. If it ever becomes an
  `emptyDir` with `medium: Memory`, set a `sizeLimit` and add it to the limit.

## Verify

```bash
mise exec -- kubectl get deploy plex -n media -o jsonpath='{.spec.replicas}'
mise exec -- kubectl get svc -n media -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}'
```
