#!/usr/bin/env bash
set -euo pipefail

# One-shot Siri Remote dictation.
#
# Capture Remote mic audio with PacketLogger, decode the Remote Opus stream,
# transcribe locally with Hex (`hex transcribe`), then optionally paste the text
# into the currently focused app. This never uses the Mac microphone.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Default to /Applications/; users on Apple Silicon typically drop
# Apple's "Additional Tools for Xcode" → PacketLogger.app there.
# Override with PACKETLOGGER=... before invocation if it's installed
# elsewhere.
PACKETLOGGER="${PACKETLOGGER:-/Applications/PacketLogger.app/Contents/Resources/packetlogger}"
PACKETLOGGER_EXTRA_ARGS="${PACKETLOGGER_EXTRA_ARGS:--b}"
DURATION="${DURATION:-8}"
RUN_ID="${RUN_ID:-$(date +%s)}"
WORK_DIR="${WORK_DIR:-/tmp/iremote-dictate-$RUN_ID}"
PKLG="$WORK_DIR/remote.pklg"
OPUS_BIN="$WORK_DIR/remote-opus.bin"
RAW_HID_BIN="$WORK_DIR/remote-hid.bin"
WAV="$WORK_DIR/remote.wav"
VOICE_WAV="$WORK_DIR/remote-voice.wav"
WAV_FALLBACK="$WORK_DIR/remote-fallback.wav"
TRANSCRIPT_RAW="$WORK_DIR/transcript.raw.txt"
HEX_STDERR="$WORK_DIR/hex.stderr.txt"
SWIFT_CACHE="${SWIFT_CACHE:-/private/tmp/iremote-swift-cache}"
EXTRACTOR="${EXTRACTOR:-/tmp/extract-remote-opus}"
DECODER="${DECODER:-/tmp/decode-remote-opus}"
FFMPEG="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"
if [[ -z "${HEX_CLI:-}" ]]; then
  for candidate in /opt/homebrew/bin/hex /usr/local/bin/hex "$HOME/.local/bin/hex" /Applications/Hex.app/Contents/MacOS/hex "$HOME/Applications/Hex.app/Contents/MacOS/hex"; do
    if [[ -x "$candidate" ]]; then
      HEX_CLI="$candidate"
      break
    fi
  done
  HEX_CLI="${HEX_CLI:-/Applications/Hex.app/Contents/MacOS/hex}"
fi
HEX_MODEL="${HEX_MODEL:-}"
HEX_LANG="${HEX_LANG:-}"
INJECT="${INJECT:-1}"
INJECT_DELAY="${INJECT_DELAY:-3}"

if [[ ! -x "$PACKETLOGGER" ]]; then
  echo "PacketLogger CLI not found: $PACKETLOGGER" >&2
  exit 1
fi
if [[ ! -x "$HEX_CLI" ]]; then
  echo "Missing Hex CLI: $HEX_CLI (install with: brew install --cask anomalyco/tap/hex)" >&2
  exit 1
fi

mkdir -p "$WORK_DIR" "$SWIFT_CACHE"
swiftc -module-cache-path "$SWIFT_CACHE" "$ROOT_DIR/Tools/extract-remote-opus.swift" -o "$EXTRACTOR"
clang "$ROOT_DIR/Tools/decode-remote-opus.c" -lopus -I/opt/homebrew/include -L/opt/homebrew/lib -o "$DECODER"

echo "Remote dictation."
echo "Hold the Siri/mic button on the remote and speak into the remote."
echo "Capture duration: ${DURATION}s"
echo "PacketLogger extra args: ${PACKETLOGGER_EXTRA_ARGS:-<none>}"
echo

sudo -v
packetlogger_extra_args=()
if [[ -n "$PACKETLOGGER_EXTRA_ARGS" ]]; then
  read -r -a packetlogger_extra_args <<< "$PACKETLOGGER_EXTRA_ARGS"
fi
sudo "$PACKETLOGGER" convert "${packetlogger_extra_args[@]}" -o "$PKLG" &
capture_pid=$!

sleep "$DURATION"
kill -INT "$capture_pid" 2>/dev/null || true
wait "$capture_pid" 2>/dev/null || true

sudo chown "$(id -un)":staff "$PKLG" 2>/dev/null || true

"$EXTRACTOR" "$PKLG" --out "$OPUS_BIN" --raw-hid-out "$RAW_HID_BIN"
"$DECODER" "$OPUS_BIN" "$WAV"

transcribe_wav="$WAV"
if [[ -x "$FFMPEG" ]]; then
  if "$FFMPEG" -y -hide_banner -loglevel error -i "$WAV" -af "adeclip=t=8,highpass=f=100:p=2,lowpass=f=7600:p=1,afftdn=nr=7:nf=-46:tn=1:rf=-32:ad=0.35:gs=6,speechnorm=p=0.88:e=1.2:c=1.6:r=0.0005:f=0.001:m=0.05,volume=2.4,alimiter=limit=0.92:attack=2:release=60,aresample=16000" -ac 1 -ar 16000 "$VOICE_WAV"; then
    transcribe_wav="$VOICE_WAV"
  else
    "$FFMPEG" -y -hide_banner -loglevel error -i "$WAV" -af "highpass=f=80,alimiter=limit=0.96,aresample=16000" -ac 1 -ar 16000 "$WAV_FALLBACK"
    transcribe_wav="$WAV_FALLBACK"
  fi
fi

hex_args=(transcribe)
if [[ -n "$HEX_MODEL" ]]; then
  hex_args+=(--model "$HEX_MODEL")
fi
if [[ -n "$HEX_LANG" ]]; then
  hex_args+=(--language "$HEX_LANG")
fi
hex_args+=("$transcribe_wav")

if ! "$HEX_CLI" "${hex_args[@]}" >"$TRANSCRIPT_RAW" 2>"$HEX_STDERR"; then
  echo "Hex transcription failed for $transcribe_wav" >&2
  sed -n '1,120p' "$HEX_STDERR" >&2
  exit 1
fi

transcript="$(tr '\n' ' ' < "$TRANSCRIPT_RAW" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"

echo
echo "Transcript: $transcript"
echo "WAV: $WAV"
echo "Voice WAV: $transcribe_wav"

if [[ -z "$transcript" ]]; then
  echo "No transcript produced." >&2
  exit 1
fi

if [[ "$INJECT" == "1" ]]; then
  echo "Focus the target text field now. Injecting in ${INJECT_DELAY}s..."
  sleep "$INJECT_DELAY"
  osascript - "$transcript" <<'APPLESCRIPT'
on run argv
  set the clipboard to item 1 of argv
  tell application "System Events"
    keystroke "v" using command down
  end tell
end run
APPLESCRIPT
fi
