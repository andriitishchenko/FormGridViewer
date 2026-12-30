#!/bin/bash
# Makes build/release/FormGridViewer.app: universal, signed with Developer ID, Hardened Runtime on. Uploads nothing.
# The certificate: Tools/identity.sh.
set -euo pipefail
fail() { echo "error: $1" >&2; exit 1; }
cd "$(dirname "$0")/.."
if [ -f .env ]; then . ./.env; fi

app=build/release/FormGridViewer.app
# First of all: after a failed check, Tools/notarize-mac.sh must not find an older app.
rm -rf "$app"

export RELEASE_KEYS=${RELEASE_KEYS:-}
identity=$(Tools/identity.sh application)

# Read before the build, so that a change during it is noticed later.
commit=$(git rev-parse HEAD)
sources=(App/macOS Config Packages FormGridViewer.xcodeproj Tools/pkg)
[ -z "$(git status --porcelain -- "${sources[@]}")" ] || commit=$commit-changed

rm -rf build/release
mkdir -p build/release

# Without the base entitlements: get-task-allow would fail notarization.
xcodebuild -project FormGridViewer.xcodeproj -scheme FormGridViewer -configuration Release \
	-destination 'generic/platform=macOS' -derivedDataPath build/DerivedData -quiet \
	ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
	CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
	CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp \
	clean build
built=build/DerivedData/Build/Products/Release/FormGridViewer.app
ditto "$built" "$app"

# What Apple's check would refuse, found before the upload.
codesign --verify --deep --strict "$app"
details=$(codesign -dvv "$app" 2>&1)
grep -q '^Authority=Developer ID Application' <<<"$details" || fail "not signed with Developer ID"
grep -q 'flags=.*runtime' <<<"$details" || fail "Hardened Runtime is off"
grep -q '^Timestamp=' <<<"$details" || fail "the signature has no secure timestamp"
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null)
if grep -q 'get-task-allow' <<<"$entitlements"; then fail "the app has the get-task-allow entitlement"; fi

# Tools/notarize-mac.sh compares it.
echo "$commit" >build/release/commit.txt
echo "$app: $(lipo -archs "$app/Contents/MacOS/FormGridViewer")"
