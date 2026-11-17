#!/bin/sh
# Creates a self-signed code-signing identity in its own keychain, once.
# Builds signed with it keep the same designated requirement, so macOS privacy grants
# (Full Disk Access, folder prompts) survive rebuilds. Ad-hoc signing ties them to a
# cdhash that changes on every build.
set -eu
NAME="TrueSweep Local Signing"
KC="$HOME/Library/Keychains/truesweep-signing.keychain-db"
if [ -f "$KC" ] && security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then
    echo "Identity already exists in $KC"
    exit 0
fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
    -out "$TMP/id.p12" -passout pass:truesweep 2>/dev/null
[ -f "$KC" ] || security create-keychain -p "" "$KC"
security unlock-keychain -p "" "$KC"
security set-keychain-settings "$KC"  # no auto-lock
security import "$TMP/id.p12" -k "$KC" -P truesweep -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "" "$KC" >/dev/null
echo "Created \"$NAME\" in $KC"
