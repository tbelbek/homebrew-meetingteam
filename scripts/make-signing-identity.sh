#!/bin/bash
# Creates a self-signed Code Signing identity in the login keychain (no Xcode needed).
# A stable identity = stable designated requirement = TCC permissions survive rebuilds.
# Run once, by hand. macOS may ask for the login keychain password.
set -euo pipefail
NAME="${1:-meetingteam-dev}"

IDS=$(security find-identity -p codesigning)
if grep -qF "\"$NAME\"" <<<"$IDS"; then
  echo "'$NAME' already exists"; exit 0
fi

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
security import "$T/id.p12" -k ~/Library/Keychains/login.keychain-db \
  -P meetingteam -T /usr/bin/codesign

# Without a partition list codesign prompts for the key on first use (and fails over SSH).
if [ -t 0 ]; then
  read -rsp "login keychain password (lets codesign use the key without a prompt): " KCPW; echo
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KCPW" \
    ~/Library/Keychains/login.keychain-db >/dev/null
else
  echo "no terminal: skipping. The first build will show a keychain prompt: click 'Always Allow'."
fi
security find-identity -p codesigning | grep "\"$NAME\""
echo "done. Next: scripts/bundle.sh"
