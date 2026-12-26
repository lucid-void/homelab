#!/bin/sh
set -u

FFMPEG="$${FFMPEG:-ffmpeg}"
FFPROBE="$${FFPROBE:-ffprobe}"
MEDIA_ROOT="$${MEDIA_ROOT:-/Media}"
TRASH_DIR="$${TRASH_DIR:-$MEDIA_ROOT/.tdarr-trash}"
DURATION_TOLERANCE="$${DURATION_TOLERANCE:-1}"
PACKET_TOLERANCE="$${PACKET_TOLERANCE:-0.001}"
SYNC_TOLERANCE="$${SYNC_TOLERANCE:-0.1}"
SSIM_MIN="$${SSIM_MIN:-0.95}"
SSIM_POINTS="$${SSIM_POINTS:-5}"
SSIM_SECONDS="$${SSIM_SECONDS:-10}"
SWAP_LOG="$${SWAP_LOG:-/app/logs/tdarr-swap.log}"

say() { printf 'swap: %s\n' "$*"; }
log_line() {
  line=$(printf '%s | file: %s' "$*" "$orig" | tr '\n' ' ')
  { say "$line" >> "$SWAP_LOG"; } 2>/dev/null || :
}
verify_fail() { say "VERIFY FAILED: $*" >&2; log_line "VERIFY FAILED: $*"; exit 10; }
swap_fail() { say "SWAP REFUSED: $*" >&2; log_line "SWAP REFUSED: $*"; exit 20; }

[ $# -eq 2 ] || { echo "usage: $0 <original> <output>" >&2; exit 2; }
orig=$1
out=$2

[ -f "$orig" ] || swap_fail "original missing: $orig"
[ -f "$out" ] || verify_fail "output missing: $out"
[ -s "$out" ] || verify_fail "output is empty"

probe() {
  "$FFPROBE" -v error -select_streams "$2" -show_entries "$3" -of csv=p=0 -- "$1"
}

src=$(probe "$orig" v:0 stream=codec_name,height,color_transfer | tr ',' ' ') \
  || swap_fail "ffprobe failed on original"
set -- $src
[ "$${1:-}" = h264 ] || swap_fail "source codec is '$${1:-}', only h264 is re-encoded"
[ "$${2:-0}" -le 1088 ] 2>/dev/null || swap_fail "source is $${2:-?}p, 4K is never re-encoded"
case "$${3:-}" in
  smpte2084 | arib-std-b67) swap_fail "source is HDR ($${3}), never re-encoded" ;;
esac
if "$FFPROBE" -v error -select_streams v -show_entries stream_side_data=side_data_type -of csv=p=0 -- "$orig" \
  | grep -qi -e dovi -e "dolby vision"; then
  swap_fail "source has Dolby Vision, never re-encoded"
fi

codec=$(probe "$out" v:0 stream=codec_name) || verify_fail "ffprobe failed on output"
[ "$codec" = "hevc" ] || verify_fail "video codec is '$codec', want hevc"

dur_o=$("$FFPROBE" -v error -show_entries format=duration -of csv=p=0 -- "$orig") || verify_fail "ffprobe failed on original"
dur_n=$("$FFPROBE" -v error -show_entries format=duration -of csv=p=0 -- "$out") || verify_fail "ffprobe failed on output"
awk -v a="$dur_o" -v b="$dur_n" -v t="$DURATION_TOLERANCE" \
  'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= t) }' \
  || verify_fail "duration $dur_n s vs original $dur_o s (tolerance $DURATION_TOLERANCE s)"

for kind in a s; do
  n_o=$(probe "$orig" "$kind" stream=index | wc -l)
  n_n=$(probe "$out" "$kind" stream=index | wc -l)
  [ "$n_o" -eq "$n_n" ] || verify_fail "'$kind' stream count $n_n, original has $n_o"
  l_o=$(probe "$orig" "$kind" stream_tags=language | sed 's/^und$//' | tr '\n' ',')
  l_n=$(probe "$out" "$kind" stream_tags=language | sed 's/^und$//' | tr '\n' ',')
  [ "$l_o" = "$l_n" ] || verify_fail "'$kind' languages '$l_n', original '$l_o'"
done

brief() { printf '%s' "$1" | head -3 | tr '\n' ' '; }
decode_audio() {
  "$FFMPEG" -nostdin -v error -i "$1" -map 0:a -f null - 2>&1 || echo "audio decode exited $?"
}
audio_id() {
  "$FFMPEG" -nostdin -v error -xerror -i "$1" -map 0:a -c copy -f streamhash -hash sha256 - 2>/dev/null \
    && "$FFPROBE" -v error -select_streams a -show_data_hash sha256 -show_entries stream=extradata_hash -of csv=p=0 -- "$1" 2>/dev/null
}
decode_video() {
  if [ -z "$inherited" ]; then
    "$FFMPEG" -nostdin -v error -xerror -i "$out" -map 0:v:0 -f null - 2>&1 || echo "video decode exited $?"
  else
    { "$FFMPEG" -nostdin -v error -xerror -i "$out" -map 0:v:0 -c copy -copyinkf -f matroska - 2>/dev/null \
        || echo "video stream could not be read" >&2; } 2>&3 \
      | "$FFMPEG" -v error -xerror -i - -map 0:v:0 -f null - 2>&1 || echo "video decode exited $?"
  fi 3>&1
}
inherited=
if [ "$(probe "$out" a stream=index | wc -l)" -gt 0 ]; then
  errs=$(decode_audio "$out")
  if [ -n "$errs" ]; then
    id_o=$(audio_id "$orig") || verify_fail "audio decode errors, and the original's audio could not be hashed: $(brief "$errs")"
    id_n=$(audio_id "$out") || verify_fail "audio decode errors, and the output's audio could not be hashed: $(brief "$errs")"
    [ -n "$id_o" ] && [ "$id_o" = "$id_n" ] || verify_fail "audio decode errors, and the audio differs from the original: $(brief "$errs")"
    [ -n "$(decode_audio "$orig")" ] || verify_fail "audio decode errors that the original does not have: $(brief "$errs")"
    inherited=$(brief "$errs")
  fi
fi
errs=$(decode_video)
[ -z "$errs" ] || verify_fail "video decode errors: $(brief "$errs")"

pktstat() {
  "$FFPROBE" -v error -select_streams "$2" -show_entries packet=pts_time -of csv=p=0 -- "$1" \
    | sort -g | awk 'BEGIN { m = 0; big = 0; first = 0; seen = 0 }
        { n++ }
        $1 ~ /^-?[0-9.]+$/ { if (seen) { g = $1 - p; if (g > m) m = g; if (g > 0.5) big++ } else first = $1; seen = 1; p = $1 }
        END { printf "%d %s %s %d\n", n, first, m, big }'
}
close_enough() {
  awk -v a="$1" -v b="$2" -v t="$3" 'BEGIN { d = a - b; if (d < 0) d = -d; l = b * t; if (l < 2) l = 2; exit !(d <= l) }'
}
n_a=$(probe "$orig" a stream=index | wc -l)
first_v_o=0; first_v_n=0
for st in v:0 $(i=0; while [ "$i" -lt "$n_a" ]; do echo "a:$i"; i=$((i + 1)); done); do
  set -- $(pktstat "$orig" "$st"); p_o=$1; f_o=$2; g_o=$4
  set -- $(pktstat "$out" "$st"); p_n=$1; f_n=$2; g_n=$4
  close_enough "$p_n" "$p_o" "$PACKET_TOLERANCE" || verify_fail "$st has $p_n packets, original $p_o (frames or audio dropped)"
  [ "$g_n" -le "$g_o" ] || verify_fail "$st has $g_n timestamp gaps over 0.5 s, original $g_o (a skip)"
  if [ "$st" = v:0 ]; then
    first_v_o=$f_o; first_v_n=$f_n
  else
    awk -v vo="$first_v_o" -v ao="$f_o" -v vn="$first_v_n" -v an="$f_n" -v t="$SYNC_TOLERANCE" \
      'BEGIN { d = (an - vn) - (ao - vo); if (d < 0) d = -d; exit !(d <= t) }' \
      || verify_fail "$st starts out of sync with video (source offset $(awk -v v="$first_v_o" -v a="$f_o" 'BEGIN{print a - v}') s, output $(awk -v v="$first_v_n" -v a="$f_n" 'BEGIN{print a - v}') s)"
  fi
done

set -- $(probe "$out" v:0 stream=profile,pix_fmt,level | tr ',' ' ')
case "$*" in
  "Main yuv420p "* | "Main 10 yuv420p10le "* | "Main 10 yuv420p "*) ;;
  *) verify_fail "video profile '$*' is not Main/Main 10 4:2:0" ;;
esac
lvl=$(probe "$out" v:0 stream=level)
[ "$lvl" -le 153 ] 2>/dev/null || verify_fail "HEVC level $lvl is above 5.1"

ssim_at() {
  "$FFMPEG" -nostdin -v info -ss "$1" -t "$2" -i "$orig" -ss "$3" -t "$2" -i "$out" \
    -lavfi '[0:v:0]setpts=N/(1000*TB),format=yuv420p10le[a];[1:v:0]setpts=N/(1000*TB),format=yuv420p10le[b];[a][b]ssim' \
    -f null - 2>&1 | sed -n 's/.*SSIM Y:\([0-9.]*\).*/\1/p' | tail -1
}
ssim_ok() { [ -n "$1" ] && awk -v s="$1" -v m="$SSIM_MIN" 'BEGIN { exit !(s >= m) }'; }
frame=$(probe "$orig" v:0 stream=r_frame_rate \
  | awk -F/ '$1 > 0 { d = ($2 > 0 ? $2 : 1); printf "%.6f", d / $1; ok = 1 } END { if (!ok) print "0.041708" }')
i=0
while [ "$i" -lt "$SSIM_POINTS" ]; do
  at=$(awk -v d="$dur_o" -v i="$i" -v n="$SSIM_POINTS" -v w="$SSIM_SECONDS" \
    'BEGIN { if (w > d / 3) w = d / 3; t = d * (i + 0.5) / n - w / 2; if (t < 0) t = 0; printf "%.3f %.3f", t, w }')
  set -- $at
  ssim=$(ssim_at "$1" "$2" "$1")
  for k in 1 -1; do
    ssim_ok "$ssim" && break
    s2=$(ssim_at "$1" "$2" "$(awk -v t="$1" -v k="$k" -v f="$frame" 'BEGIN { t += k * f; if (t < 0) t = 0; printf "%.6f", t }')")
    [ -n "$s2" ] && { [ -z "$ssim" ] || awk -v a="$s2" -v b="$ssim" 'BEGIN { exit !(a > b) }'; } && ssim=$s2
  done
  [ -n "$ssim" ] || verify_fail "could not measure similarity at $${1}s"
  awk -v s="$ssim" -v m="$SSIM_MIN" 'BEGIN { exit !(s >= m) }' \
    || verify_fail "picture at $${1}s differs from the original (SSIM $ssim, need $SSIM_MIN)"
  i=$((i + 1))
done

sz_o=$(stat -c %s "$orig")
sz_n=$(stat -c %s "$out")
[ "$sz_n" -lt "$sz_o" ] || verify_fail "output $sz_n B is not smaller than original $sz_o B"
say "verified: $sz_o -> $sz_n bytes, no drops or gaps, ssim ok at $SSIM_POINTS points"
[ -z "$inherited" ] || say "audio damage inherited from the original: $inherited"
[ "$${VERIFY_ONLY:-}" = 1 ] && exit 0

case "$orig" in
  "$MEDIA_ROOT"/*) rel=$${orig#"$MEDIA_ROOT"/} ;;
  *) swap_fail "original is not under $MEDIA_ROOT" ;;
esac
dest="$${orig%.*}.$${out##*.}"
if [ "$dest" != "$orig" ] && [ -e "$dest" ]; then
  swap_fail "$dest already exists"
fi

trash="$TRASH_DIR/$rel"
[ -e "$trash" ] && trash="$trash.$(date +%s)"
mkdir -p -- "$(dirname -- "$trash")" || swap_fail "cannot create trash directory"

dev_o=$(stat -c %d -- "$(dirname -- "$orig")")
dev_n=$(stat -c %d -- "$(dirname -- "$out")")
dev_t=$(stat -c %d -- "$(dirname -- "$trash")")
if [ "$dev_o" != "$dev_n" ] || [ "$dev_o" != "$dev_t" ]; then
  swap_fail "output, original and trash are not on one filesystem"
fi

mv -- "$orig" "$trash" || swap_fail "could not move original to trash"
touch -- "$trash"
if ! mv -- "$out" "$dest"; then
  mv -- "$trash" "$orig"
  swap_fail "could not move output into place; original restored"
fi
say "swapped: $dest (original kept at $trash)"
[ -z "$inherited" ] || log_line "SWAPPED WITH INHERITED AUDIO DAMAGE: audio is identical to the original: $inherited"
exit 0
