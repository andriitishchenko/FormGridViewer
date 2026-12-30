#!/bin/bash
# Makes build/release/FormGrid-<version>.pkg, the installer for Releases, Homebrew and updates: it and the app in it are notarized and stapled.
# Uploads the app made by Tools/build-mac.sh, then the installer, to Apple's notary service. Settings: .env (see .env.example).
set -euo pipefail
fail() { echo "error: $1" >&2; exit 1; }
cd "$(dirname "$0")/.."
if [ -f .env ]; then . ./.env; fi

for name in ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID; do
	[ -n "${!name:-}" ] || fail "$name is not set: copy .env.example to .env and fill it in"
done
[ -f "$ASC_KEY_PATH" ] || fail "ASC_KEY_PATH is not a file"
auth=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")

app=build/release/FormGridViewer.app
[ -d "$app" ] || fail "no $app: run Tools/build-mac.sh first"
# Only an app made from the committed sources as they are now goes to users.
sources=(App/macOS Config Packages FormGridViewer.xcodeproj Tools/pkg)
commit=$(cat build/release/commit.txt 2>/dev/null) || fail "it is not known what $app was built from: run Tools/build-mac.sh again"
case $commit in *-changed) fail "$app was built with uncommitted changes: commit them and run Tools/build-mac.sh again" ;; esac
[ -z "$(git status --porcelain -- "${sources[@]}")" ] && git diff --quiet "$commit" HEAD -- "${sources[@]}" ||
	fail "the sources changed after $app was built: run Tools/build-mac.sh again"
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$PWD/$app/Contents/Info.plist")
id=$(plutil -extract CFBundleIdentifier raw "$PWD/$app/Contents/Info.plist")
system=$(plutil -extract LSMinimumSystemVersion raw "$PWD/$app/Contents/Info.plist")
export RELEASE_KEYS=${RELEASE_KEYS:-}
identity=$(Tools/identity.sh installer)
result=build/release/FormGrid-$version.pkg
rm -f "$result"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Gets its final place only when it is ready.
pkg=$work/FormGrid-$version.pkg

# Submits a file and waits. Shows Apple's log if it is not accepted.
notarize() {
	local result=$work/result.json status id
	echo "Notarizing $(basename "$1")…"
	xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json >"$result" || true
	status=$(plutil -extract status raw "$result" 2>/dev/null) || status=
	[ "$status" = Accepted ] && return
	id=$(plutil -extract id raw "$result" 2>/dev/null) || id=
	if [ -n "$id" ]; then xcrun notarytool log "$id" "${auth[@]}" >&2 || true; else cat "$result" >&2; fi
	fail "$(basename "$1") was not notarized (status: ${status:-unknown})"
}

ditto -c -k --keepParent "$app" "$work/FormGridViewer.zip"
notarize "$work/FormGridViewer.zip"
xcrun stapler staple "$app"

mkdir -p "$work/root/Applications"
ditto "$app" "$work/root/Applications/FormGridViewer.app"
# Not relocatable: otherwise the installer updates any other copy of the app it finds, and leaves /Applications empty.
pkgbuild --analyze --root "$work/root" "$work/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$work/components.plist"
pkgbuild --root "$work/root" --component-plist "$work/components.plist" --scripts Tools/pkg --identifier "$id.pkg" --version "$version" \
	--install-location / "$work/app.pkg"
# Without the architectures the installer asks for Rosetta on Apple silicon.
plutil -create xml1 "$work/product.plist"
plutil -insert os -json "[\"$system\"]" "$work/product.plist"
plutil -insert arch -json '["arm64", "x86_64"]' "$work/product.plist"
productbuild --product "$work/product.plist" --package "$work/app.pkg" --identifier "$id.installer" --version "$version" \
	--sign "$identity" --timestamp "$pkg"
notarize "$pkg"
xcrun stapler staple "$pkg"

# The same questions Gatekeeper asks on the Mac of a user.
spctl --assess --type execute --verbose "$app"
spctl --assess --type install --verbose "$pkg"
mv "$pkg" "$result"
echo "Ready: $result"
echo "SHA-256: $(shasum -a 256 "$result" | cut -d' ' -f1)"
