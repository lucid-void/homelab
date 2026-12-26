#!/bin/sh
set -u
SWAP="${SWAP:-/scripts/tdarr-swap.sh}"
FFMPEG="${FFMPEG:-ffmpeg}"
FFPROBE="${FFPROBE:-ffprobe}"
export MEDIA_ROOT="${MEDIA_ROOT:-/Media/.tdarr-test}"
export TRASH_DIR="$MEDIA_ROOT/.trash"
export SWAP_LOG="$MEDIA_ROOT/swap-$$.log"
T="$MEDIA_ROOT/run-$$"
mkdir -p "$T" "$TRASH_DIR"
fail=0

ok()   { echo "ok   - $1"; }
bad()  { echo "FAIL - $1"; fail=1; }
check() {
  n=$1; shift
  if "$@"; then ok "$n"; else bad "$n"; fi
}
exit_is() {
  n=$1; w=$2; shift 2
  "$@" >/dev/null 2>&1; g=$?
  if [ "$g" -eq "$w" ]; then ok "$n"; else bad "$n (want $w, got $g)"; fi
}
says() {
  n=$1; pat=$2; shift 2
  m=$("$@" 2>&1); g=$?
  if [ "$g" -eq 10 ] && printf '%s' "$m" | grep -q -- "$pat"; then ok "$n"; else bad "$n (exit $g: $m)"; fi
}
is_hevc() { [ "$("$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 -- "$1")" = hevc ]; }
not_old() { [ -z "$(find "$1" -mtime +1)" ]; }

mksrc() {
  "$FFMPEG" -v error -y -f lavfi -i testsrc=d=6:s=640x360:r=24 -f lavfi -i sine=d=6 \
    -c:v libx264 -pix_fmt yuv420p -crf 12 -c:a aac "$1"
}
mkout() {
  s=$1; o=$2; shift 2
  "$FFMPEG" -v error -y -i "$s" -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=error -crf 30 -c:a copy "$@" "$o"
}

mksrc "$T/a.mkv"; mkout "$T/a.mkv" "$T/a.out.mkv"
touch -d '2020-01-01' "$T/a.mkv"
exit_is "pass mkv exits 0" 0 sh "$SWAP" "$T/a.mkv" "$T/a.out.mkv"
check "pass: file at original path is hevc" is_hevc "$T/a.mkv"
check "pass: original is in trash" test -f "$TRASH_DIR/run-$$/a.mkv"
check "pass: trashed original mtime refreshed (review focus 3)" not_old "$TRASH_DIR/run-$$/a.mkv"

mksrc "$T/b.mp4"; mkout "$T/b.mp4" "$T/b.out.mkv"
exit_is "pass mp4 exits 0" 0 sh "$SWAP" "$T/b.mp4" "$T/b.out.mkv"
check "mp4: result is b.mkv" test -f "$T/b.mkv"
check "mp4: b.mp4 gone from library path" test ! -e "$T/b.mp4"
check "mp4: original b.mp4 in trash" test -f "$TRASH_DIR/run-$$/b.mp4"

mksrc "$T/c.mp4"; mkout "$T/c.mp4" "$T/c.out.mkv"; cp "$T/c.out.mkv" "$T/c.mkv"
exit_is "collision exits 20" 20 sh "$SWAP" "$T/c.mp4" "$T/c.out.mkv"
check "collision: c.mp4 untouched" test -f "$T/c.mp4"
check "collision: existing c.mkv untouched" cmp -s "$T/c.mkv" "$T/c.out.mkv"

mksrc "$T/d.mkv"; "$FFMPEG" -v error -y -i "$T/d.mkv" -c:v libx264 -pix_fmt yuv420p -crf 30 -c:a copy "$T/d.out.mkv"
exit_is "h264 output exits 10" 10 sh "$SWAP" "$T/d.mkv" "$T/d.out.mkv"
check "h264: original untouched" test -f "$T/d.mkv"

mksrc "$T/e.mkv"; mkout "$T/e.mkv" "$T/e.out.mkv" -t 3
exit_is "short output exits 10" 10 sh "$SWAP" "$T/e.mkv" "$T/e.out.mkv"

mksrc "$T/f.mkv"; mkout "$T/f.mkv" "$T/f.out.mkv" -an
exit_is "missing audio exits 10" 10 sh "$SWAP" "$T/f.mkv" "$T/f.out.mkv"

mksrc "$T/g.mkv"; mkout "$T/g.mkv" "$T/g.out.mkv"
sz=$(stat -c %s "$T/g.out.mkv")
dd if=/dev/urandom of="$T/g.out.mkv" bs=1 seek=$((sz / 2)) count=4096 conv=notrunc 2>/dev/null
exit_is "corrupt output exits 10" 10 sh "$SWAP" "$T/g.mkv" "$T/g.out.mkv"
check "corrupt: original untouched" test -f "$T/g.mkv"

mksrc "$T/h.mkv"
"$FFMPEG" -v error -y -i "$T/h.mkv" -c:v libx265 -x265-params lossless=1:log-level=error -c:a copy "$T/h.out.mkv"
exit_is "larger output exits 10" 10 sh "$SWAP" "$T/h.mkv" "$T/h.out.mkv"
check "larger: original untouched" test -f "$T/h.mkv"

mksrc "$T/i.mkv"; : > "$T/i.out.mkv"
exit_is "empty output exits 10" 10 sh "$SWAP" "$T/i.mkv" "$T/i.out.mkv"

D="$T/it's a \$dir"; mkdir -p "$D"
mksrc "$D/-weird name \"1\".mkv"; mkout "$D/-weird name \"1\".mkv" "$D/out file.mkv"
exit_is "awkward names exit 0" 0 sh "$SWAP" "$D/-weird name \"1\".mkv" "$D/out file.mkv"
check "awkward: result is hevc" is_hevc "$D/-weird name \"1\".mkv"

O=$(mktemp -d)
mksrc "$O/j.mkv"; mkout "$O/j.mkv" "$O/j.out.mkv"
exit_is "outside MEDIA_ROOT exits 20" 20 sh "$SWAP" "$O/j.mkv" "$O/j.out.mkv"
rm -rf "$O"

mksrc "$T/k.mkv"
"$FFMPEG" -v error -y -i "$T/k.mkv" -vf "select='not(between(t,2,3))',setpts=N/24/TB" -fps_mode passthrough \
  -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=error -crf 30 -c:a copy "$T/k.out.mkv"
says "dropped frames rejected" "packets" sh "$SWAP" "$T/k.mkv" "$T/k.out.mkv"
check "dropped: original untouched" test -f "$T/k.mkv"

mksrc "$T/l.mkv"
"$FFMPEG" -v error -y -i "$T/l.mkv" -vf "setpts='if(gte(N,72),PTS+0.8/TB,PTS)'" -fps_mode passthrough \
  -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=error -crf 30 -c:a copy "$T/l.out.mkv"
says "timestamp gap rejected" "gap" sh "$SWAP" "$T/l.mkv" "$T/l.out.mkv"

mksrc "$T/m.mkv"
"$FFMPEG" -v error -y -i "$T/m.mkv" -itsoffset 0.6 -i "$T/m.mkv" -map 0:v -map 1:a \
  -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=error -crf 30 -c:a copy "$T/m.out.mkv"
says "A/V offset rejected" "out of sync" sh "$SWAP" "$T/m.mkv" "$T/m.out.mkv"

mksrc "$T/n.mkv"; mkout "$T/n.mkv" "$T/n.out.mkv" -vf gblur=sigma=12
says "wrong picture rejected" "SSIM" sh "$SWAP" "$T/n.mkv" "$T/n.out.mkv"

mksrc "$T/o.mkv"; mkout "$T/o.mkv" "$T/o.out.mkv" -pix_fmt yuv444p10le
says "4:4:4 profile rejected" "profile" sh "$SWAP" "$T/o.mkv" "$T/o.out.mkv"

mksrc "$T/p.mkv"; mkout "$T/p.mkv" "$T/p.out.mkv"
exit_is "verify-only passes" 0 env VERIFY_ONLY=1 sh "$SWAP" "$T/p.mkv" "$T/p.out.mkv"
check "verify-only: nothing moved" test -f "$T/p.out.mkv" -a -f "$T/p.mkv"

mksrc "$T/q.mp4"; mkout "$T/q.mp4" "$T/q.out.mp4" -tag:v hvc1
exit_is "mp4 -> mp4 exits 0" 0 sh "$SWAP" "$T/q.mp4" "$T/q.out.mp4"
check "mp4 -> mp4: same path, now hevc" is_hevc "$T/q.mp4"

"$FFMPEG" -v error -y -f lavfi -i testsrc=d=6:s=640x360:r=24 -f lavfi -i sine=d=6 \
  -c:v libx264 -pix_fmt yuv420p -crf 12 -x264-params colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc \
  -c:a aac "$T/r.mkv"
mkout "$T/r.mkv" "$T/r.out.mkv"
exit_is "HDR source refused (20)" 20 sh "$SWAP" "$T/r.mkv" "$T/r.out.mkv"
check "HDR: original untouched" test -f "$T/r.mkv"

"$FFMPEG" -v error -y -f lavfi -i testsrc=d=2:s=3840x2160:r=24 -f lavfi -i sine=d=2 \
  -c:v libx264 -pix_fmt yuv420p -preset ultrafast -crf 12 -c:a aac "$T/u.mkv"
mkout "$T/u.mkv" "$T/u.out.mkv"
exit_is "2160p source refused (20)" 20 sh "$SWAP" "$T/u.mkv" "$T/u.out.mkv"

mksrc "$T/w.mkv"; mkout "$T/w.mkv" "$T/w.hevc.mkv"; mkout "$T/w.hevc.mkv" "$T/w.out.mkv"
exit_is "HEVC source refused (20)" 20 sh "$SWAP" "$T/w.hevc.mkv" "$T/w.out.mkv"

"$FFMPEG" -v error -y -f lavfi -i "life=s=640x360:r=24000/1001:mold=10:ratio=0.5:death_color=#202020:life_color=#e0e0e0,format=yuv420p" \
  -f lavfi -i sine=d=30 -t 30 -c:v libx264 -crf 4 -c:a aac "$T/r.mkv"
mkout "$T/r.mkv" "$T/r.out.mp4" -crf 24 -tag:v hvc1
exit_is "timestamp rounding is not a wrong picture" 0 env VERIFY_ONLY=1 sh "$SWAP" "$T/r.mkv" "$T/r.out.mp4"

logged() { [ "$(wc -l < "$SWAP_LOG")" -eq 1 ] && grep -qF -- "$1" "$SWAP_LOG" && grep -qF -- "| file: $2" "$SWAP_LOG"; }
mksrc "$T/s.mkv"; mkout "$T/s.mkv" "$T/s.out.mkv"; mkout "$T/s.mkv" "$T/s.short.mkv" -t 3
: > "$SWAP_LOG"
exit_is "log: verify failure exits 10" 10 sh "$SWAP" "$T/s.mkv" "$T/s.short.mkv"
check "log: verify failure has one line with reason and file" logged "VERIFY FAILED: duration 3" "$T/s.mkv"
: > "$SWAP_LOG"
exit_is "log: refusal exits 20" 20 sh "$SWAP" "$T/s.out.mkv" "$T/s.short.mkv"
check "log: refusal has one line with reason and file" logged "SWAP REFUSED: source codec is 'hevc'" "$T/s.out.mkv"
exit_is "log: unwritable log keeps exit 10" 10 env SWAP_LOG=/nonexistent/x sh "$SWAP" "$T/s.mkv" "$T/s.short.mkv"
exit_is "log: unwritable log keeps exit 20" 20 env SWAP_LOG=/nonexistent/x sh "$SWAP" "$T/s.out.mkv" "$T/s.short.mkv"
m=$(SWAP_LOG=/nonexistent/x sh "$SWAP" "$T/s.mkv" "$T/s.short.mkv" 2>&1)
check "log: unwritable log adds nothing to stderr" test "$(printf '%s\n' "$m" | wc -l)" -eq 1
: > "$SWAP_LOG"
exit_is "log: unwritable log does not stop a swap" 0 env SWAP_LOG=/nonexistent/x sh "$SWAP" "$T/s.mkv" "$T/s.out.mkv"
mksrc "$T/t.mkv"; mkout "$T/t.mkv" "$T/t.out.mkv"
exit_is "log: success exits 0" 0 sh "$SWAP" "$T/t.mkv" "$T/t.out.mkv"
check "log: success writes nothing" test ! -s "$SWAP_LOG"

damage() {
  "$FFMPEG" -v error -y -i "$1" -map 0 -c copy "-bsf:$2" "noise=amount='if($3,${5:-20},0)'" "$4"
}
mkaudio2() {
  "$FFMPEG" -v error -y -i "$1" -f lavfi -i sine=f=900:d=6 -map 0 -map 1 -c copy -c:a:1 ac3 "$2"
}
mksrc "$T/x0.mkv"
for w in "eq(n,100)" "lt(n,30)" "gte(n,0)"; do
  damage "$T/x0.mkv" a "$w" "$T/x.mkv"; mkout "$T/x.mkv" "$T/x.out.mkv"
  : > "$SWAP_LOG"
  exit_is "inherited audio damage $w exits 0" 0 sh "$SWAP" "$T/x.mkv" "$T/x.out.mkv"
  check "inherited $w: swapped" is_hevc "$T/x.mkv"
  check "inherited $w: one log line" logged "SWAPPED WITH INHERITED AUDIO DAMAGE" "$T/x.mkv"
done
damage "$T/x0.mkv" a "lt(n,30)" "$T/x.mp4"; mkout "$T/x.mp4" "$T/x.out.mp4" -tag:v hvc1
exit_is "inherited audio damage in mp4 exits 0" 0 sh "$SWAP" "$T/x.mp4" "$T/x.out.mp4"
mkaudio2 "$T/x0.mkv" "$T/x2.mkv"; damage "$T/x2.mkv" a:1 "gte(n,20)" "$T/x.mkv"
mkout "$T/x.mkv" "$T/x.out.mkv" -map 0
exit_is "inherited damage in second audio track exits 0" 0 sh "$SWAP" "$T/x.mkv" "$T/x.out.mkv"
mkout "$T/x2.mkv" "$T/x3.mkv" -map 0; damage "$T/x3.mkv" a:1 "gte(n,20)" "$T/x.out.mkv"
says "damage only in output's second audio track rejected" "audio differs" sh "$SWAP" "$T/x2.mkv" "$T/x.out.mkv"

mkout "$T/x0.mkv" "$T/y0.mkv"
damage "$T/y0.mkv" v "gte(n,120)" "$T/y.out.mkv" 2
says "damaged video rejected" "video decode errors" sh "$SWAP" "$T/x0.mkv" "$T/y.out.mkv"
check "damaged video: original untouched" test -f "$T/x0.mkv"
damage "$T/y0.mkv" a "eq(n,100)" "$T/y.out.mkv"
says "audio damaged only in output rejected" "audio differs" sh "$SWAP" "$T/x0.mkv" "$T/y.out.mkv"
check "output-only audio damage: original untouched" test -f "$T/x0.mkv"
for w in "eq(n,20)" "lt(n,30)"; do
  damage "$T/x0.mkv" a "$w" "$T/y.mkv"; mkout "$T/y.mkv" "$T/y1.mkv"
  damage "$T/y1.mkv" v "gte(n,120)" "$T/y.out.mkv" 2
  : > "$SWAP_LOG"
  says "inherited audio $w plus later damaged video rejected" "video decode errors" sh "$SWAP" "$T/y.mkv" "$T/y.out.mkv"
  check "audio $w plus video: original untouched" test -f "$T/y.mkv"
  check "audio $w plus video: logged as a failure" logged "VERIFY FAILED: video decode errors" "$T/y.mkv"
done
damage "$T/x0.mkv" a "eq(n,20)" "$T/y.mkv"; mkout "$T/y.mkv" "$T/y1.mkv"
damage "$T/y1.mkv" a "eq(n,200)" "$T/y.out.mkv"
says "extra audio damage on top of inherited rejected" "audio differs" sh "$SWAP" "$T/y.mkv" "$T/y.out.mkv"
printf '#!/bin/sh\ncase "$*" in *streamhash*) exit 1 ;; esac\nexec "%s" "$@"\n' "$FFMPEG" > "$T/nohash.sh"; chmod +x "$T/nohash.sh"
says "failed audio comparison rejected" "could not be hashed" env FFMPEG="$T/nohash.sh" sh "$SWAP" "$T/y.mkv" "$T/y1.mkv"
printf '#!/bin/sh\ncase "$*" in *copyinkf*) "%s" "$@" | head -c 50000; exit 1 ;; esac\nexec "%s" "$@"\n' "$FFMPEG" "$FFMPEG" > "$T/noread.sh"; chmod +x "$T/noread.sh"
says "unreadable video stream rejected" "could not be read" env FFMPEG="$T/noread.sh" sh "$SWAP" "$T/y.mkv" "$T/y1.mkv"

exit_is "no args exits 2" 2 sh "$SWAP"

rm -rf "$T" "$TRASH_DIR/run-$$" "$SWAP_LOG"
if [ "$fail" -eq 0 ]; then echo "ALL PASSED"; else echo "SOME FAILED"; exit 1; fi
