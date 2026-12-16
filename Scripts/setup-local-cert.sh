#!/usr/bin/env bash
set -euo pipefail

# Creates a persistent, self-signed Code Signing certificate ("NanoFlow Local")
# in the user's login keychain. Once trusted for code signing, every local rebuild
# of NanoFlow.app keeps the exact same code-signing identity so macOS preserves
# Accessibility and Microphone permissions across `git pull && ./Scripts/install.sh`.

CERT_NAME="NanoFlow Local"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
if [[ ! -f "$KEYCHAIN" ]]; then
  KEYCHAIN="${HOME}/Library/Keychains/login.keychain"
fi

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo "Local code-signing certificate \"${CERT_NAME}\" is already installed and trusted."
  exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nanoflow-cert.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo "Found existing untrusted \"${CERT_NAME}\" certificate in login keychain; trusting it for Code Signing..."
  security find-certificate -c "${CERT_NAME}" -p "$KEYCHAIN" > "$TMP_DIR/cert.pem"
else
  cat > "$TMP_DIR/openssl.cnf" <<EOF
[req]
distinguished_name = req_dn
prompt = no

[req_dn]
CN = ${CERT_NAME}

[codesign_ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

  P12_PASS="nanoflow-local-$(date +%s)-$$"

  echo "Generating persistent self-signed code-signing certificate \"${CERT_NAME}\"..."
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -config "$TMP_DIR/openssl.cnf" \
    -extensions codesign_ext >/dev/null 2>&1

  /usr/bin/openssl pkcs12 -export \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/cert.p12" \
    -passout "pass:${P12_PASS}" >/dev/null 2>&1

  echo "Importing \"${CERT_NAME}\" into your login keychain (allowing codesign access)..."
  security import "$TMP_DIR/cert.p12" \
    -k "$KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign >/dev/null
fi

echo "Trusting \"${CERT_NAME}\" for Code Signing only (macOS will ask for Touch ID / password once)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo ""
  echo "Success! \"${CERT_NAME}\" is ready."
  echo "Future NanoFlow rebuilds will now keep your Accessibility and Microphone permissions."
  echo ""
  echo "Important (one-time cleanup): If NanoFlow was already in System Settings ->"
  echo "Privacy & Security -> Accessibility from an older ad-hoc build, select it,"
  echo "click the '-' button to remove the old entry, then re-enable it once after installing."
else
  echo "Warning: Certificate was imported, but is not yet listed as a valid code-signing identity." >&2
  echo "Open Keychain Access -> login -> \"${CERT_NAME}\" -> Trust -> Code Signing -> Always Trust." >&2
  exit 1
fi
