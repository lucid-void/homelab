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

- **Overnight OOM kills are the loudness analysis, not playback** — the Butler starts
  three `Plex Transcoder` (ffmpeg) jobs at once, each with one `loudnorm` filter per audio
  track. On 4K files with 15+ audio tracks they grew from under 200 MiB to the 8Gi limit
  in seconds (2026-12-23), as anonymous memory. The kill ends the job before it records a
  result, so Plex retries the same files after each restart. Raising the limit only helps
  if the jobs then finish; otherwise turn the task off in Plex (Settings, Library,
  loudness analysis: never). The setting lives in Plex, not in git.
- **`TranscoderTempDirectory` is `/transcode`, which no volume backs** — it is not a RAM
  disk, so transcodes don't count against the memory limit. If it ever becomes an
  `emptyDir` with `medium: Memory`, set a `sizeLimit` and add it to the limit.

## Verify

```bash
mise exec -- kubectl get deploy plex -n media -o jsonpath='{.spec.replicas}'
mise exec -- kubectl get svc -n media -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}'
```
