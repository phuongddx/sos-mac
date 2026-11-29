#!/usr/bin/env bash
# One-time setup of the `mas-release` GitHub environment secrets.
#
# Why this script exists: `security export` cannot select a single identity
# from the login keychain, and exporting private keys triggers keychain
# access prompts that only Phương may approve ("Always Allow"). An agent
# must never click that dialog, so this runs interactively:
#
#   Scripts/mas-secrets.sh [path/to/profile.mobileprovision]
#
# What it does:
#   1. Generates random passwords for the two p12s and the CI keychain.
#   2. Exports ALL identities from the login keychain into a temporary p12
#      (macOS has no per-item export). Approve each prompt with "Always
#      Allow". The file lives in a mktemp directory, never leaves this
#      machine, and is deleted at the end.
#   3. Extracts only the Apple Distribution identity expiring 18/06/2027
#      (serial 1149A6CA…, team K2TYLYAWMK) into its own p12, and builds the
#      Mac Installer p12 from the CSR files in ../certs/mac-installer/.
#   4. Sets the six mas-release secrets with gh (values piped via stdin;
#      only the secret NAMES are printed).
#   5. Deletes every temporary file.
#
# Requires: gh authenticated with admin access to phuongddx/sos-mac.

set -euo pipefail
cd "$(dirname "$0")/.."

REPO="phuongddx/sos-mac"
ENV_NAME="mas-release"
TEAM="K2TYLYAWMK"
DIST_CN="Apple Distribution: Doan Duy Phuong ($TEAM)"
# The Apple Distribution certificate expiring 2027-06-18 (not the 11/06 one).
DIST_SERIAL="1149A6CAF794B9CFEDF2EE47629DCBCD"
INSTALLER_KEY="../certs/mac-installer/mac-installer.key"
INSTALLER_CER="../certs/mac-installer/mac-installer.cer"

[[ -f "$INSTALLER_KEY" && -f "$INSTALLER_CER" ]] || {
  echo "Missing $INSTALLER_KEY / $INSTALLER_CER (Mac Installer CSR files)" >&2
  exit 1
}

EXPORT_PASS="$(openssl rand -base64 24)"
DIST_PASS="$(openssl rand -base64 24)"
INSTALLER_PASS="$(openssl rand -base64 24)"
KEYCHAIN_PASS="$(openssl rand -base64 24)"

# `openssl pkcs12 -export` on OpenSSL 3+/4 defaults to MAC SHA-256 + PBES2
# (AES-256), which macOS `security import` cannot verify: it fails with
# "MAC verification failed ... (wrong password?)" even with the right
# password (this broke MAS Release run 46253512394). `-legacy` produces the
# 3DES/SHA-1 p12 that `security import` reads. LibreSSL (/usr/bin/openssl)
# has no -legacy flag and already emits that format, so fall back to plain.
p12_export() {
  openssl pkcs12 -export -legacy "$@" 2>/dev/null || openssl pkcs12 -export "$@"
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mas-secrets.XXXXXX")"
trap 'rm -f "$WORK"/* 2>/dev/null || true; rmdir "$WORK" 2>/dev/null || true' EXIT
chmod 700 "$WORK"

echo "== 1/4 Export identities from the login keychain =="
echo "   Approve every keychain prompt with Always Allow."
security export -k login.keychain -t identities -f pkcs12 \
  -P "$EXPORT_PASS" -o "$WORK/all.p12"

echo "== 2/4 Extract the Apple Distribution identity (expires 2027-06-18) =="
# Split the multi-identity p12 into unencrypted PEM blocks (temp only),
# pick the certificate by serial, and match the private key by public key.
openssl pkcs12 -in "$WORK/all.p12" -passin "pass:$EXPORT_PASS" -nodes \
  -out "$WORK/all.pem" 2>/dev/null \
  || openssl pkcs12 -legacy -in "$WORK/all.p12" -passin "pass:$EXPORT_PASS" \
    -nodes -out "$WORK/all.pem" 2>/dev/null
# The fallback: `security export` encrypts its p12 with RC2-40-CBC, which
# OpenSSL 3+ can only read through the legacy provider (-legacy). LibreSSL
# has no -legacy flag, so try the plain read first.
python3 - "$WORK/all.pem" "$WORK" "$DIST_SERIAL" <<'PY'
import pathlib, re, subprocess, sys

src, work, serial = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
text = src.read_text()
certs = re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----',
                   text, re.S)
keys = re.findall(r'-----BEGIN (?:RSA )?PRIVATE KEY-----.*?-----END (?:RSA )?PRIVATE KEY-----',
                  text, re.S)

def run_text(args, data):
    return subprocess.run(args, input=data, capture_output=True,
                          text=True).stdout

def run_binary(args, data):
    return subprocess.run(args, input=data.encode(), capture_output=True).stdout

def sha256(data: bytes):
    out = subprocess.run(['shasum', '-a', '256'], input=data,
                         capture_output=True).stdout.decode()
    return out.split()[0]

def pubkey_fingerprint(openssl_args, pem):
    der = run_binary(['openssl', *openssl_args], pem + '\n')
    return sha256(der) if der else None

cert = None
for c in certs:
    info = run_text(['openssl', 'x509', '-noout', '-subject', '-serial'], c + '\n')
    if serial in info and 'Apple Distribution' in info:
        cert = c
        print(run_text(['openssl', 'x509', '-noout', '-subject', '-serial',
                        '-enddate'], c + '\n').strip())
if cert is None:
    sys.exit(f'Apple Distribution certificate with serial {serial} not found')

cert_fp = sha256(run_binary(['openssl', 'pkey', '-pubin', '-outform', 'DER'],
                            run_text(['openssl', 'x509', '-noout', '-pubkey'],
                                     cert + '\n')))
key = next((k for k in keys
            if pubkey_fingerprint(['pkey', '-pubout', '-outform', 'DER'], k) == cert_fp),
           None)
if key is None:
    sys.exit('private key matching the Apple Distribution certificate not found')

(work / 'dist.crt').write_text(cert + '\n')
(work / 'dist.key').write_text(key + '\n')
PY
p12_export -inkey "$WORK/dist.key" -in "$WORK/dist.crt" \
  -name "$DIST_CN" -passout "pass:$DIST_PASS" -out "$WORK/AppleDistribution.p12"

echo "== 3/4 Build the Mac Installer p12 from the CSR files =="
p12_export -inkey "$INSTALLER_KEY" -in "$INSTALLER_CER" \
  -name "3rd Party Mac Developer Installer: Doan Duy Phuong ($TEAM)" \
  -passout "pass:$INSTALLER_PASS" -out "$WORK/MacInstaller.p12"

echo "== 4/4 Set the mas-release secrets =="
set_secret() { gh secret set "$1" --repo "$REPO" --env "$ENV_NAME"; }
base64 -i "$WORK/AppleDistribution.p12" | set_secret MAS_CERTIFICATE_APPLE_DISTRIBUTION
printf '%s' "$DIST_PASS" | set_secret MAS_CERTIFICATE_APPLE_DISTRIBUTION_PASSWORD
base64 -i "$WORK/MacInstaller.p12" | set_secret MAS_CERTIFICATE_MAC_INSTALLER
printf '%s' "$INSTALLER_PASS" | set_secret MAS_CERTIFICATE_MAC_INSTALLER_PASSWORD
printf '%s' "$KEYCHAIN_PASS" | set_secret MAS_KEYCHAIN_PASSWORD
NAMES="MAS_CERTIFICATE_APPLE_DISTRIBUTION, MAS_CERTIFICATE_APPLE_DISTRIBUTION_PASSWORD, MAS_CERTIFICATE_MAC_INSTALLER, MAS_CERTIFICATE_MAC_INSTALLER_PASSWORD, MAS_KEYCHAIN_PASSWORD"
if [[ $# -ge 1 && -f "$1" ]]; then
  base64 -i "$1" | set_secret MAS_PROVISIONING_PROFILE
  NAMES="$NAMES, MAS_PROVISIONING_PROFILE (from $1)"
fi

echo "Set: $NAMES"
echo "Temporary p12 files deleted. Done."
