# Tdarr

**Read before editing:** `kubernetes/apps/media/tdarr/` and `kubernetes/apps/monitoring/tdarr/`

## Current state

Re-encodes H.264 to HEVC to shrink `/volume2/Media`. Status: manifests built; the libraries,
the flow, the test encode and the pilot are runtime work still to do (Gitea issue #227).

- **Server** in `media` (`bjw-s/app-template`): UI on 8265 behind `tdarr.<domain>`,
  node port 8266 cluster-internal, config on a `tdarr-config` `nfs-client` PVC. No Keycloak
  gate — Tdarr has no OIDC, so reachability is the Gateway only.
- **One node** pinned to **llm-1** (tolerates `workload=llm`), CPU x265 only, `startPaused: false`
  (the queue resumes by itself after a restart), one CPU encode worker, CPU request `500m` and limit `6`. Clef
  requests 2 CPUs there, so the low request lets it win contention. The node was chosen
  because llm-1 averaged 1.2% CPU (p95 3.7%, peak 9%) over 7 days.
- **Mounts:** server and node both mount `media-nfs` read-write, like sonarr/radarr. The encode
  cache, `/app/configs` and `/app/logs` on the node are `emptyDir`s.
- **`tdarr-swap.sh`** (ConfigMap `tdarr-scripts`, mounted at `/scripts` on the node) verifies an
  encode and swaps it in. Exit codes: 0 swapped, 10 verify failed, 20 swap refused, 2 usage.
  Checks: HEVC video, duration within 1 s, same audio and subtitle stream counts and languages,
  a clean full decode of the video and of every audio track, output smaller than the source. Playability is checked
  automatically, so nobody has to watch outputs: per-stream packet counts within 0.1% of the
  source (a dropped frame is a skip), no more timestamp gaps over 0.5 s than the source, audio
  and video start offset unchanged (A/V sync), HEVC Main or Main 10 4:2:0 at level 5.1 or lower
  (what the TV and iPad direct-play), and SSIM of at least 0.95 on five 10 s segments spread
  across the file, seeking into both files. Real encodes measure SSIM 0.98-0.99, with identical
  packet counts and zero gaps, so the floor catches broken output rather than taste. Frames are
  paired by frame number, never by timestamp: two files that round timestamps differently pair a
  frame with its neighbour, and a slow pan then scores about 0.94 on a perfect encode (observed on a Mario clip). A low segment is retried with the output one frame later, then earlier, because
  the two seeks can land a frame apart (an mp4 output starts its video a frame late).
  `VERIFY_ONLY=1 tdarr-swap.sh <orig> <out>` runs the checks and moves nothing, which audits a
  swapped file against its trashed original. The original is renamed into
  `/Media/.tdarr-trash/<relative path>` and touched; the output takes its path. A source that is not H.264, is over 1088 lines, HDR (PQ/HLG)
  or Dolby Vision is refused (exit 20) before anything else, whatever the flow filters let through.
- **Audio damage is accepted only when the original has it too.** Audio is copied, so the script
  requires the original to decode with errors as well, and the audio packets (`streamhash` with
  `-c copy`) and codec headers to be identical in both files. Remuxing between mkv and mp4 does not
  change the packet hash. If the comparison fails, the swap is rejected. Such a swap logs
  `SWAPPED WITH INHERITED AUDIO DAMAGE`. Audio and video are decoded in separate passes, so an
  accepted audio error cannot hide a video error. ffmpeg test-decodes audio when it opens a file,
  even with only video mapped, so the video of such a file is decoded from a video-only stream.
- **A failed check or refused swap is also written to the node's container log**, one line with the
  reason, the measured value and the file, so VictoriaLogs keeps it (Tdarr stores the script's
  stderr only in the job report). The script appends to `/app/logs/tdarr-swap.log` (`SWAP_LOG`), and
  a root service mounted at `/custom-services.d/swap-log` tails that file to the container's stdout.
  The script runs as uid 2202 and cannot open `/proc/1/fd/*`: PID 1 is root and its pipes are
  root-only. A log that cannot be written is ignored and never changes the exit code.
- **`tdarr-trash-purge`** CronJob (daily 04:23) deletes trash files older than 14 days by mtime, and
  stale files (older than a day) in `/Media/.tdarr-staging`, where a flow puts a finished encode
  before the swap. A crash or power cut can leave a half-written file there.
- **API key**: the node and the exporter use one key, OpenBao entry `media/tdarr` (`openbao.md`,
  "Service tokens").
- **Exporter** (`homeylab/tdarr-exporter`, Docker Hub) in `monitoring`, scraped every 60 s
  with `scrapeTimeout: 50s`. The exporter calls the Tdarr API live on every scrape, and that
  API stalls when its NFS-backed DB is slow, so the 10 s default failed about 12% of scrapes
  and raised `TooManyScrapeErrors`. A long stall (11-18: ~8 h, the node could not poll
  either) still shows as `TargetDown`, which is a real outage. Availability alerts exist; queue and error alerts are written after the live series names
  are known.

## Scope (10,622-file census)

Target: H.264, 720p/1080p, video bitrate 6 Mbps and up, over 5 minutes, in `Series/`,
`Series_done/` and `Movies/`, over-15-Mbps files first. Skipped: HEVC/AV1/VP9, DV and HDR,
2160p, under 6 Mbps, and everything outside those three trees. The H.264 pool is about
6 TB; the savings estimate (1.8–2.4 TB at 30–40%) is an assumption until the test encode
replaces it. Target codec is HEVC: no evidence the Living Room TV decodes AV1.

## Measured encode results

Five 5-minute clips at CRF 21, 10-bit, `slow`: 56-83% smaller, SSIM 0.97-0.99 (the 21 Mbps
Blu-ray movie scored lowest, 0.967, so over-15 Mbps sources are the risk; consider a lower CRF
there). Speed was 0.4-1.0x realtime on the node's 6 CPUs, so the 6-9 Mbps band alone is
roughly two months of continuous encoding. The flow was then run end to end on two copies in a
throwaway library: 365 MB -> 63 MB and 273 MB -> 95 MB, originals parked in the trash.

## Rules

- **Never use Tdarr's "replace original" step.** `/volume2/Media` has no backup; the swap
  script is the only thing allowed to remove an original, and it moves rather than deletes.
- **Never put the trash inside `Series/`, `Series_done/` or `Movies/`.** It sits at the share
  root so Plex, Jellyfin and Tdarr never index it. Keep it on the same share and NFS mount,
  or the swap stops being an atomic rename (the script refuses a cross-filesystem swap).
- **Never raise the node's CPU limit above 6.** Clef runs on the same 8 vCPU.
- **Set `startPaused` back to `true` before changing the policy** (flow, CRF, filters), and test
  the change on a throwaway library first. With `false` (the full run, since the pilot passed) the
  queue resumes by itself after a clean UPS shutdown and reboot; an encode in flight restarts from
  zero.
- **The trash purge ages files by mtime**, so the swap must `touch` the original when it moves
  it (rename keeps the old mtime). Removing the `touch` makes the purge delete originals at
  once.
- **Pin both Tdarr images to the same tag**, full version, never `latest`.
- **Libraries and the flow live in Tdarr's own database**, not git. The flow is exported as
  `design/decisions/tdarr-flow.json` (11 nodes). To rebuild it after losing the config PVC, POST it
  to `/api/v2/cruddb` with `{"data":{"collection":"FlowsJSONDB","mode":"insert","docID":"h264-to-hevc-slow","obj":<file>}}`
  and the node's `apiKey` in an `x-api-key` header. Libraries are created in the UI (three:
  `/Media/Series`, `/Media/Series_done`, `/Media/Movies`, cache `/temp`, folder watch off, flow
  selected). The flow is: codec is h264 -> resolution 720p or 1080p -> video bitrate 6 Mbps and up (a `customFunction`, see below)
  -> begin command -> 10-bit -> `libx265` preset `slow` CRF 21, hardware encoding off -> cap x265
  pools at 6, tag `hvc1` -> execute (container unchanged) -> copy to `/Media/.tdarr-staging` (keeping
  the relative path, as the working file) -> `Run CLI` `/scripts/tdarr-swap.sh "<original>" "<staged>"`,
  whose output file is `{{{args.originalLibraryFile._id}}}` and becomes the working file. A non-zero
  exit from the script fails the item as a transcode error.
- **Never put a step after the swap that reads the staged file, and never end the flow on it.** Tdarr
  loads the current working file before every step; once the swap has moved the staged file, a
  missing working file makes the node try to download it from the server, which fails with HTTP 501
  (`Unmapped nodes and API file access are disabled`) and marks a successful swap as an error. The
  swap step hands back the original path instead, which works only because the container is kept.
- **Keep the source container.** An mp4 source stays mp4: Sonarr/Radarr keep their path (no rescan),
  and `mov_text` subtitles and mp4 data streams cannot be copied into mkv. `hvc1` is what Apple
  devices need for HEVC in mp4, and is ignored by mkv. The libraries take only `mkv,mp4`.
- **Never use the stock `checkVideoBitrate` plugin.** It reads only MediaInfo's per-stream video
  bitrate and throws `Video bitrate not found` (a transcode error) on mkv files muxed without
  stream statistics. The flow's `customFunction` tries MediaInfo, then ffprobe's stream `bit_rate`
  or `BPS` tag, then the container bitrate minus audio (from ffprobe, else the file record's
  `bit_rate`, else size over duration); a file with no usable bitrate is skipped, never failed.
  The container fallback counts unknown audio as 0, so it can let a file slightly under 6 Mbps in.
- **Tdarr's `/api/v2/poll-worker-limits` is a long-poll.** The node logging `Worker limit polling
  failed ... ETIMEDOUT` every ~30 s is normal, not a network fault.
- **Directories Tdarr's worker (uid 2202) cannot write make the swap refuse.** Never create a
  library or test folder as root (`kubectl exec` runs as root); chown it to `2202:2200`. A refused
  swap leaves the original untouched and shows as `Transcode: Error` in Tdarr.
- **The node's ffmpeg has no libvmaf.** Judge quality with SSIM/PSNR (`ssim` and `psnr` filters), or
  by eye, not VMAF.

## Verify

```bash
kubectl get deploy -n media tdarr-server tdarr-node
kubectl get deploy -n media tdarr-node -o jsonpath='{.spec.template.spec.nodeName}{" "}{.spec.template.spec.containers[0].resources}{"\n"}'
kubectl exec -n media deploy/tdarr-node -- ls /Media/.tdarr-trash
kubectl get cronjob -n media tdarr-trash-purge
kubectl logs -n media deploy/tdarr-node | grep 'swap:'
```
