#!/bin/bash
# One-time: create a private self-signed code-signing identity for ScribeIt in its OWN keychain file
# (your login keychain is not touched). A stable signing identity is what lets macOS keep the
# Screen & System Audio Recording permission across rebuilds.
set -euo pipefail
DIR="$HOME/.scribeit-signing"; KC="$DIR/signing.keychain-db"; NAME="ScribeIt Local Signing"
[ -f "$KC" ] && { echo "already set up"; exit 0; }
mkdir -p "$DIR"; chmod 700 "$DIR"; cd "$DIR"
cat > openssl.cnf <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config openssl.cnf 2>/dev/null
openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem -out id.p12 -passout pass:scribeit -name "$NAME" 2>/dev/null || openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:scribeit -name "$NAME" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
security create-keychain -p "" "$KC"
security set-keychain-settings "$KC"            # never auto-lock
security unlock-keychain -p "" "$KC"
security import id.p12 -k "$KC" -P scribeit -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "" "$KC" >/dev/null
rm -f key.pem id.p12 openssl.cnf
echo "created $NAME"
