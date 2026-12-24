#!/bin/bash
# swift build → build/meetingteam.app → codesign. Overwrites in place (never deletes the .app)
# so TCC keeps matching it; a stable signing identity keeps permissions across builds.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
# Sign a staging copy, then move it into place: a failed codesign (over SSH the keychain is
# locked: errSecInternalComponent) must not leave an unsigned app — TCC would treat it as a
# different app and every permission is gone.
FINAL=build/meetingteam.app
APP=build/.meetingteam-staging.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/meetingteam "$APP/Contents/MacOS/meetingteam"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns Resources/AppIcon.png "$APP/Contents/Resources/"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# First existing identity wins: $MEETINGTEAM_SIGN_ID, then meetingteam-dev. Output captured first:
# `grep -q` under pipefail can SIGPIPE `security`.
IDS=$(security find-identity -p codesigning)
ID=""
for c in "${MEETINGTEAM_SIGN_ID:-}" meetingteam-dev; do
  [[ -n "$c" ]] && grep -qF "\"$c\"" <<<"$IDS" && { ID="$c"; break; }
done
if [[ -n "$ID" ]]; then
  codesign --force --sign "$ID" "$APP"
else
  echo "UYARI: imza kimliği yok → ad-hoc imza; izinler her build'de düşebilir."
  echo "       Bir kez çalıştır: scripts/make-signing-identity.sh"
  codesign --force --sign - "$APP"
fi
codesign --verify "$APP"
# In place (never delete the .app: TCC keeps matching the same path + identity).
mkdir -p "$FINAL"
rsync -a --delete "$APP/" "$FINAL/"
rm -rf "$APP"
codesign -dv "$FINAL" 2>&1 | grep -E "^(Identifier|Authority|Signature)" || true
echo "hazır: $FINAL  (çalıştır: open $FINAL)"
