#!/bin/bash
# Builds the prebuilt, signed app of a tag and publishes it as a GitHub release: scripts/release.sh v1.2.3
# Tag first (its commit has that version in Info.plist), then this, then the formula (see README, Release).
# One fixed identity signs every release: macOS ties the granted permissions to it, so they survive upgrades. Losing the
# key means everybody grants them again: back up the keychain and its password file.
set -euo pipefail
TAG="${1:?usage: scripts/release.sh vX.Y.Z}"; V="${TAG#v}"
LEAF=93F38BB4503303AFBD0D011C6DC49E00901B10AE        # SHA-1 of the release certificate; any other key must fail
KC=~/Library/Keychains/meetingteam-release.keychain-db
REPO=tbelbek/homebrew-meetingteam
cd "$(dirname "$0")/.."
OUT="$PWD/build/release"; ZIP="$OUT/meetingteam-$V.zip"; mkdir -p "$OUT"
SRC="$(mktemp -d)/src"
git worktree add -q --detach "$SRC" "$TAG"           # exactly the tag, nothing uncommitted
trap 'git worktree remove --force "$SRC"' EXIT
[ "$(plutil -extract CFBundleShortVersionString raw "$SRC/Resources/Info.plist")" = "$V" ] || { echo "Info.plist is not $V"; exit 1; }

(cd "$SRC" && swift build -c release --quiet && .build/release/meetingteam --selftest | tail -1 | grep -x "selftest OK")
if strings -a "$SRC/.build/release/meetingteam" | grep -m1 "/Users/"; then echo "a build path is in the binary"; exit 1; fi

APP="$SRC/meetingteam.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC/.build/release/meetingteam" "$APP/Contents/MacOS/"
cp "$SRC/Resources/Info.plist" "$APP/Contents/"
cp "$SRC/Resources/AppIcon.icns" "$SRC/Resources/AppIcon.png" "$APP/Contents/Resources/"
security unlock-keychain -p "$(cat ~/.config/meetingteam-release/keychain-password)" "$KC"
codesign --force --keychain "$KC" --sign "$LEAF" "$APP"
codesign --verify --strict -R="certificate leaf = H\"$LEAF\"" "$APP"
rm -f "$ZIP"; ditto -c -k --norsrc --keepParent "$APP" "$ZIP"
shasum -a 256 "$ZIP"
[ "${2:-}" = --local ] && exit 0

gh release create "$TAG" "$ZIP" -R "$REPO" --verify-tag --title "meetingteam $V" --notes-file "$SRC/RELEASE_NOTES.md"
curl -fsSL "https://github.com/$REPO/releases/download/$TAG/meetingteam-$V.zip" | shasum -a 256
