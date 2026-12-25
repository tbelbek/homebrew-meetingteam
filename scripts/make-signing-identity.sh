#!/bin/bash
# Creates a self-signed Code Signing identity in the login keychain (no Xcode needed).
# A stable identity = stable designated requirement = TCC permissions survive rebuilds.
# Run again to repair codesign's access to the key.
set -euo pipefail
NAME="${1:-meetingteam-dev}"

KC=~/Library/Keychains/login.keychain-db

IDS=$(security find-identity -p codesigning)
if grep -qF "\"$NAME\"" <<<"$IDS"; then
  echo "'$NAME' already exists"
else
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  cat > "$T/cfg" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

  # /usr/bin/openssl (LibreSSL) writes a PKCS#12 that `security import` accepts.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$T/key.pem" -out "$T/cert.pem" -config "$T/cfg" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" \
    -out "$T/id.p12" -name "$NAME" -passout pass:meetingteam
  security import "$T/id.p12" -k "$KC" \
    -P meetingteam -T /usr/bin/codesign
fi

# Without a partition list codesign prompts for the key on first use; with a locked keychain it fails
# (errSecInternalComponent). -l: only this key, never the user's other signing keys.
if [ -t 0 ]; then
  for try in 1 2 3; do
    IFS= read -rsp "Your Mac login password (lets codesign use the key; nothing shows while you type): " KCPW || { echo; exit 1; }
    echo
    if security unlock-keychain -p "$KCPW" "$KC"; then
      security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "$NAME" -k "$KCPW" "$KC" >/dev/null
      exit 0
    fi
    echo "That password doesn't open your login keychain. If you changed your Mac password, try the old one."
  done
  exit 1
fi
echo "no terminal: skipping. The first build will show a keychain prompt: click 'Always Allow'."
