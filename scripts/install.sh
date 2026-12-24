#!/bin/bash
# meetingteam installer. Idempotent. Run in a Terminal on this Mac's own screen: the signing
# step may ask for the login-keychain password and the permission prompts show up here.
#   1. local speech-to-text (Whisper) on 127.0.0.1:5057, own launchd job
#   2. a code-signing identity of its own (so permissions survive rebuilds)
#   3. build, sign, start
# Everything is namespaced "meetingteam": it never touches an existing "meetingd" install.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
LABEL=com.eliq.meetingteam.stt
PORT=5057
D="$HOME/Library/Application Support/meetingteam/stt"
P="$HOME/Library/LaunchAgents/$LABEL.plist"

echo "== 0/3 prerequisites"
xcode-select -p >/dev/null 2>&1 || { echo "   missing Xcode Command Line Tools: xcode-select --install"; exit 1; }
command -v swift >/dev/null || { echo "   swift not found (Command Line Tools)"; exit 1; }
command -v brew  >/dev/null || { echo "   Homebrew missing: https://brew.sh"; exit 1; }
command -v uv    >/dev/null || brew install uv
command -v claude >/dev/null || echo "   note: 'claude' CLI not found; live assistant cards stay off until it is installed and logged in"

echo "== 1/3 speech recognition (:$PORT)"
mkdir -p "$D/logs"
cat > "$P" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$PWD/scripts/meetingteam-stt</string></array>
  <key>EnvironmentVariables</key><dict><key>STT_PORT</key><string>$PORT</string></dict>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$D/logs/stt.log</string>
  <key>StandardErrorPath</key><string>$D/logs/stt.log</string>
</dict></plist>
PL
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$P"
echo "   first start downloads the model (~0.5 GB); waiting…"
for i in $(seq 1 120); do nc -z -G 2 127.0.0.1 $PORT && break; sleep 5; done
nc -z -G 2 127.0.0.1 $PORT && echo "   ready" || echo "   WARNING: no answer yet, see $D/logs/stt.log"

echo "== 2/3 signing identity"
if grep -qF '"meetingteam-dev"' <<<"$(security find-identity -p codesigning)" || [ -n "${MEETINGTEAM_SIGN_ID:-}" ]; then echo "   present"
else scripts/make-signing-identity.sh; fi

echo "== 3/3 build, sign, start"
scripts/bundle.sh
pkill -x meetingteam 2>/dev/null || true        # exact name: never matches a personal "meetingd"
for i in $(seq 1 30); do pgrep -x meetingteam >/dev/null || break; sleep 0.5; done
open build/meetingteam.app
sleep 4
tail -3 "$HOME/Library/Logs/meetingteam.log" || true
echo "Done. Approve Microphone, Screen & System Audio Recording, Accessibility, Calendar and"
echo "Notifications; the menu-bar item shows which one is still missing."
