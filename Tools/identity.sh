#!/bin/bash
# Prints the SHA-1 hash of the certificate to sign with: Tools/identity.sh <application|installer>
# It is $RELEASE_KEYS/<kind>.cer (see .env.example); its private key must be in the keychain. By hash, not by name: the keychain
# may hold several certificates of the same name. Without RELEASE_KEYS, the only Developer ID of this kind in the keychain.
set -euo pipefail
fail() { echo "error: $1" >&2; exit 1; }
case ${1:-} in
application) kind="Developer ID Application" ;;
installer) kind="Developer ID Installer" ;;
*) fail "which certificate? $0 <application|installer>" ;;
esac
known=$(security find-identity -v | grep "\"$kind: " | sed -E 's/.*\) ([0-9A-F]{40}) .*/\1/' | sort -u) || known=
if [ -n "${RELEASE_KEYS:-}" ]; then
	cert=$RELEASE_KEYS/$1.cer
	[ -f "$cert" ] || fail "RELEASE_KEYS has no $1.cer"
	hash=$(shasum -a 1 "$cert" | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]')
	grep -qx "$hash" <<<"$known" || fail "$1.cer is not a valid $kind certificate with its private key in the keychain"
else
	hash=$known
	[ "$(grep -c . <<<"$hash")" = 1 ] || fail "the keychain must hold exactly one $kind certificate, or set RELEASE_KEYS (see .env.example)"
fi
echo "$hash"
