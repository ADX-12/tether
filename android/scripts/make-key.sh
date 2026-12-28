#!/bin/bash
# Creates your private signing key once. Back up tether.keystore and keystore.properties:
# Android only installs updates signed with the same key.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f keystore.properties ] && { echo "A key already exists"; exit 0; }
umask 077
pw=$(openssl rand -hex 24)
KEYPASS="$pw" "${JAVA_HOME:?Set JAVA_HOME to a JDK 17 or newer}/bin/keytool" -genkeypair -keystore tether.keystore -alias tether -keyalg RSA -keysize 4096 \
  -validity 10950 -storepass:env KEYPASS -dname "CN=Tether personal build" 2>/dev/null
printf 'storeFile=tether.keystore\npassword=%s\n' "$pw" > keystore.properties
echo "Created tether.keystore"
