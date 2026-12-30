#!/bin/bash
# Signs dist/Tether-mac.zip with the release key (the Android one, so there is one key to back up).
# Tether only installs updates whose signature matches the public key in UpdatePackage.swift.
set -euo pipefail
cd "$(dirname "$0")/../.."
zip=${1:-dist/Tether-mac.zip}; version=${2:-$(sed -n 's/^version=//p' version.properties)}
[ -f android/keystore.properties ] || { echo "No release key, so $zip is not signed. Installed copies will not update to it"; exit 0; }
export PW; PW=$(sed -n 's/^password=//p' android/keystore.properties)
key() { openssl pkcs12 -in android/tether.keystore -passin env:PW "$@" 2>/dev/null; }
msg=$(mktemp); trap 'rm -f "$msg"' EXIT
printf 'tether-mac-update %s %s' "$version" "$(shasum -a 256 "$zip" | cut -d' ' -f1)" > "$msg"
openssl dgst -sha256 -sign <(key -nocerts -nodes | openssl pkey) -out "$zip.sig" "$msg"
grep -q "$(key -nokeys | openssl x509 -noout -pubkey | openssl rsa -pubin -RSAPublicKey_out -outform DER 2>/dev/null | base64 | tr -d '\n')" macos/Sources/TetherCore/UpdatePackage.swift \
  || { echo "The release key does not match the public key in UpdatePackage.swift"; rm "$zip.sig"; exit 1; }
echo "Signed $zip for version $version"
