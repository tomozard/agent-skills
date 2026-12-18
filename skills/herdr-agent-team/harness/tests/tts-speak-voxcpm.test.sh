#!/usr/bin/env bash
# Standalone unit test for bin/tts-speak-voxcpm and the tts-thai.sh switch.
# No real voxsay, no network, no afplay: a fake voxsay stub records argv.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADAPTER="$ROOT/bin/tts-speak-voxcpm"
SWITCH="$ROOT/bin/tts-thai.sh"
SETUP="$ROOT/setup_harness.sh"

fail() {
  echo "tts-speak-voxcpm.test: $*" >&2
  exit 1
}

[ -x "$ADAPTER" ] || fail "bin/tts-speak-voxcpm is missing or not executable"
[ -f "$SWITCH" ] || fail "bin/tts-thai.sh is missing"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tts-voxcpm-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

FAKE="$TMP/voxsay"
ARGV_LOG="$TMP/argv.log"
TEXT_LOG="$TMP/text.log"
: > "$ARGV_LOG"
: > "$TEXT_LOG"

cat > "$FAKE" <<'PY'
#!/usr/bin/env python3
import os, sys, time, wave

args = sys.argv[1:]
text = args[args.index("--text") + 1] if "--text" in args else ""
out = args[args.index("--output") + 1] if "--output" in args else ""
with open(os.environ["FAKE_VOXSAY_LOG"], "a", encoding="utf-8") as fh:
    fh.write("\t".join(args) + "\n")
with open(os.environ["FAKE_VOXSAY_TEXT_LOG"], "a", encoding="utf-8") as fh:
    fh.write(f"{len(text)}\t{text}\n")
sleep = float(os.environ.get("FAKE_VOXSAY_SLEEP", "0") or 0)
if sleep > 0:
    time.sleep(sleep)  # records argv first, so a killed call still shows up
if os.environ.get("FAKE_VOXSAY_FAIL") == "1":
    print("fake voxsay: forced failure", file=sys.stderr)
    sys.exit(1)
if not out:
    print("fake voxsay: missing --output", file=sys.stderr)
    sys.exit(2)
with wave.open(out, "wb") as wav:
    wav.setnchannels(1)
    wav.setsampwidth(2)
    wav.setframerate(16000)
    wav.writeframes(b"\x00\x00" * 4000)
PY
chmod +x "$FAKE"

run_adapter() {
  env \
    VOXSAY_BIN="$FAKE" \
    TTS_VOXCPM_CACHE="$TMP/cache" \
    TTS_VOXCPM_NO_PLAY=1 \
    TTS_THAI_ACCENT=0 \
    TTS_VOXCPM_MAX_CHARS=80 \
    VOXCPM_HOME="$TMP/no-voxcpm-home" \
    FAKE_VOXSAY_LOG="$ARGV_LOG" \
    FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
    "$ADAPTER" "$@"
}

calls() { wc -l < "$ARGV_LOG" | tr -d ' '; }

# (a) output-arg success writes the file; voxsay gets --voice ploy + cleaned text
OUT_A="$TMP/a/out.wav"
run_adapter '**สวัสดี** `code` ครับ' "$OUT_A"
[ -s "$OUT_A" ] || fail "(a) output wav was not written"
[ "$(calls)" = "1" ] || fail "(a) expected 1 voxsay call, got $(calls)"
grep -q -- '--voice	ploy' "$ARGV_LOG" || fail "(a) --voice ploy not passed"
grep -q -- '--voice	fahsai' "$ARGV_LOG" && fail "(a) --voice fahsai must no longer be the default"
grep -q -- '--mode	clone' "$ARGV_LOG" || fail "(a) --mode clone not passed"
grep -q -- '--play' "$ARGV_LOG" && fail "(a) --play must not be passed"
LAST_TEXT="$(tail -1 "$TEXT_LOG" | cut -f2)"
[ "$LAST_TEXT" = "สวัสดี ครับ" ] || fail "(a) cleaned text was [$LAST_TEXT]"
case "$LAST_TEXT" in
  *'*'*|*'`'*) fail "(a) markdown survived cleaning: $LAST_TEXT" ;;
esac
echo "  ok  (a) output arg writes wav and voxsay receives cleaned text"

# (b) identical second run is a cache hit: voxsay is not called again
OUT_B="$TMP/b/out.wav"
run_adapter '**สวัสดี** `code` ครับ' "$OUT_B"
[ -s "$OUT_B" ] || fail "(b) cache-hit output wav was not written"
[ "$(calls)" = "1" ] || fail "(b) cache miss on identical text: calls=$(calls)"
echo "  ok  (b) identical second run is a cache hit"

# (c) voxsay exits 1 -> adapter exits non-zero, writes no target, leaves no cache
OUT_C="$TMP/c/out.wav"
if env \
  VOXSAY_BIN="$FAKE" \
  TTS_VOXCPM_CACHE="$TMP/cache-fail" \
  TTS_VOXCPM_NO_PLAY=1 \
  TTS_THAI_ACCENT=0 \
  VOXCPM_HOME="$TMP/no-voxcpm-home" \
  FAKE_VOXSAY_LOG="$ARGV_LOG" \
  FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
  FAKE_VOXSAY_FAIL=1 \
  "$ADAPTER" 'ข้อความที่จะล้มเหลว' "$OUT_C" >/dev/null 2>&1; then
  fail "(c) failing voxsay must make the adapter exit non-zero"
fi
[ -e "$OUT_C" ] && fail "(c) failing voxsay must not leave an output file"
if find "$TMP/cache-fail" -name '*.wav' 2>/dev/null | grep -q .; then
  fail "(c) failing voxsay left a cached wav behind"
fi
echo "  ok  (c) voxsay failure -> non-zero exit, no output, no cache"

# (d) text longer than 80 chars is truncated before voxsay
LONG="$(printf 'ก%.0s' $(seq 1 120))"
run_adapter "$LONG" "$TMP/d/out.wav"
[ -s "$TMP/d/out.wav" ] || fail "(d) long-text output wav was not written"
LAST_LEN="$(tail -1 "$TEXT_LOG" | cut -f1)"
[ "$LAST_LEN" -le 80 ] || fail "(d) voxsay received $LAST_LEN chars (>80)"
[ "$LAST_LEN" -gt 0 ] || fail "(d) voxsay received an empty line"
echo "  ok  (d) over-limit text truncated to <=80 chars ($LAST_LEN)"

# (e) tts-thai.sh switch: VoxCPM before gTTS, no VoiceStudio probe, no omni exec
grep -q 'tts-speak-voxcpm' "$SWITCH" || fail "(e) tts-thai.sh does not reference tts-speak-voxcpm"
grep -q 'voicestudio-speech' "$SWITCH" && fail "(e) tts-thai.sh still probes voicestudio-speech"
grep -qE '(exec|run)?.*tts-speak-omni' "$SWITCH" && fail "(e) tts-thai.sh still invokes tts-speak-omni"
VOX_LINE="$(grep -n 'VOX_BIN=' "$SWITCH" | head -1 | cut -d: -f1)"
GTTS_LINE="$(grep -n 'find_gtts()' "$SWITCH" | head -1 | cut -d: -f1)"
[ -n "$VOX_LINE" ] || fail "(e) tts-thai.sh has no VOX_BIN block"
[ -n "$GTTS_LINE" ] || fail "(e) tts-thai.sh has no gTTS path"
[ "$VOX_LINE" -lt "$GTTS_LINE" ] || fail "(e) VoxCPM block must come before the gTTS path"
bash -n "$SWITCH" || fail "(e) tts-thai.sh has a syntax error"
echo "  ok  (e) tts-thai.sh prefers VoxCPM before gTTS, no VoiceStudio/omni"

# (f) setup_harness.sh installs the new adapter
grep -q 'tts-speak-voxcpm' "$SETUP" || fail "(f) setup_harness.sh does not install tts-speak-voxcpm"
echo "  ok  (f) setup_harness.sh lists tts-speak-voxcpm"

# (g) voxsay timeout -> non-zero fast, no cache, no target; rerun then succeeds
OUT_G="$TMP/g/out.wav"
CALLS_BEFORE_G="$(calls)"
T0_G="$(date +%s)"
if env \
  VOXSAY_BIN="$FAKE" \
  TTS_VOXCPM_CACHE="$TMP/cache-timeout" \
  TTS_VOXCPM_NO_PLAY=1 \
  TTS_THAI_ACCENT=0 \
  TTS_VOXCPM_TIMEOUT=1 \
  VOXCPM_HOME="$TMP/no-voxcpm-home" \
  FAKE_VOXSAY_LOG="$ARGV_LOG" \
  FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
  FAKE_VOXSAY_SLEEP=5 \
  "$ADAPTER" 'ข้อความที่ช้า' "$OUT_G" >/dev/null 2>&1; then
  fail "(g) voxsay timeout must make the adapter exit non-zero"
fi
ELAPSED_G=$(( $(date +%s) - T0_G ))
[ "$ELAPSED_G" -le 3 ] || fail "(g) timeout took ${ELAPSED_G}s (expected ~1s)"
[ -e "$OUT_G" ] && fail "(g) timeout must not leave an output file"
if find "$TMP/cache-timeout" -name '*.wav' 2>/dev/null | grep -q .; then
  fail "(g) timeout left a cached wav behind"
fi
env \
  VOXSAY_BIN="$FAKE" \
  TTS_VOXCPM_CACHE="$TMP/cache-timeout" \
  TTS_VOXCPM_NO_PLAY=1 \
  TTS_THAI_ACCENT=0 \
  TTS_VOXCPM_TIMEOUT=1 \
  VOXCPM_HOME="$TMP/no-voxcpm-home" \
  FAKE_VOXSAY_LOG="$ARGV_LOG" \
  FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
  "$ADAPTER" 'ข้อความที่ช้า' "$OUT_G"
[ -s "$OUT_G" ] || fail "(g) rerun after timeout did not produce output"
[ "$(calls)" = "$((CALLS_BEFORE_G + 2))" ] || fail "(g) rerun did not call voxsay once more"
echo "  ok  (g) timeout exits non-zero in ${ELAPSED_G}s, no cache, rerun succeeds"

# (h) editing voice.json invalidates the cache for the same text
VHOME="$TMP/voxhome"
mkdir -p "$VHOME/voices/ploy"
printf 'ref-audio-bytes' > "$VHOME/voices/ploy/reference.wav"
printf '{"name":"พลอย","control_instruction":"A","cfg_value":2.0}' > "$VHOME/voices/ploy/voice.json"
run_keyed() {
  env \
    VOXSAY_BIN="$FAKE" \
    TTS_VOXCPM_CACHE="$TMP/cache-key" \
    TTS_VOXCPM_NO_PLAY=1 \
    TTS_THAI_ACCENT=0 \
    VOXCPM_HOME="$VHOME" \
    FAKE_VOXSAY_LOG="$ARGV_LOG" \
    FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
    "$ADAPTER" 'ข้อความเดิม' "$1"
}
BEFORE_H="$(calls)"
run_keyed "$TMP/h/one.wav"
[ "$(calls)" = "$((BEFORE_H + 1))" ] || fail "(h) first run did not call voxsay once"
run_keyed "$TMP/h/two.wav"
[ "$(calls)" = "$((BEFORE_H + 1))" ] || fail "(h) unchanged voice.json should be a cache hit"
printf '{"name":"พลอย","control_instruction":"B","cfg_value":2.0}' > "$VHOME/voices/ploy/voice.json"
run_keyed "$TMP/h/three.wav"
[ "$(calls)" = "$((BEFORE_H + 2))" ] || fail "(h) voice.json edit did not invalidate the cache"
run_keyed "$TMP/h/four.wav"
[ "$(calls)" = "$((BEFORE_H + 2))" ] || fail "(h) fourth run should hit the cache again"
echo "  ok  (h) voice.json content is part of the cache key"

# (i) clone-only: VOXCPM_MODE=design is ignored (warning on stderr, --mode clone)
OUT_I="$TMP/i/out.wav"
ERR_I="$TMP/i/err.log"
mkdir -p "$TMP/i"
BEFORE_I="$(calls)"
env \
  VOXSAY_BIN="$FAKE" \
  TTS_VOXCPM_CACHE="$TMP/cache-mode" \
  TTS_VOXCPM_NO_PLAY=1 \
  TTS_THAI_ACCENT=0 \
  VOXCPM_MODE=design \
  VOXCPM_HOME="$TMP/no-voxcpm-home" \
  FAKE_VOXSAY_LOG="$ARGV_LOG" \
  FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
  "$ADAPTER" 'ข้อความโหมดดีไซน์' "$OUT_I" 2>"$ERR_I" || fail "(i) VOXCPM_MODE=design must not fail generation"
[ -s "$OUT_I" ] || fail "(i) design-override run did not write the output wav"
[ "$(calls)" = "$((BEFORE_I + 1))" ] || fail "(i) design-override run did not call voxsay once"
LAST_ARGV="$(tail -1 "$ARGV_LOG")"
case "$LAST_ARGV" in
  *'--mode	clone'*) ;;
  *) fail "(i) VOXCPM_MODE=design leaked to voxsay: $LAST_ARGV" ;;
esac
case "$LAST_ARGV" in
  *'--mode	design'*) fail "(i) --mode design was passed to voxsay: $LAST_ARGV" ;;
esac
grep -q 'VOXCPM_MODE=design ignored' "$ERR_I" || fail "(i) missing stderr warning for ignored VOXCPM_MODE"
echo "  ok  (i) VOXCPM_MODE=design forced back to --mode clone with a warning"

# (j) default generation timeout is 240s (cold load + voxsay max-retries 3)
mkdir -p "$TMP/j"
ERR_J="$TMP/j/err.log"
env \
  VOXSAY_BIN="$FAKE" \
  TTS_VOXCPM_CACHE="$TMP/cache-timeout-default" \
  TTS_VOXCPM_NO_PLAY=1 \
  TTS_THAI_ACCENT=0 \
  TTS_VOXCPM_VERBOSE=1 \
  VOXCPM_HOME="$TMP/no-voxcpm-home" \
  FAKE_VOXSAY_LOG="$ARGV_LOG" \
  FAKE_VOXSAY_TEXT_LOG="$TEXT_LOG" \
  "$ADAPTER" 'ข้อความค่าเริ่มต้น' "$TMP/j/out.wav" 2>"$ERR_J" \
  || fail "(j) default-timeout run failed"
grep -q 'timeout=240s' "$ERR_J" || fail "(j) default TTS_VOXCPM_TIMEOUT is not 240s: $(cat "$ERR_J")"
echo "  ok  (j) default generation timeout is 240s"

echo "tts-speak-voxcpm: ok"
