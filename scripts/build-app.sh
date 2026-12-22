#!/bin/bash
# Release build of VoiceInput and assembly of dist/VoiceInput.app.
#
# Signing: uses the self-signed "VoiceInput Local Signing" certificate from the login
# keychain when it exists, so macOS keeps the Accessibility grant across builds.
# Without it the signature is ad hoc and the grant is lost with every build.
# VOICEINPUT_SIGN_IDENTITY overrides the choice ("-" means ad hoc).
# This script never creates certificates or changes the keychain.
#
# VOICEINPUT_SCRATCH: SwiftPM scratch path (default .build).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${VOICEINPUT_SCRATCH:-.build}"
LOCAL_IDENTITY="VoiceInput Local Signing"
if [[ -n "${VOICEINPUT_SIGN_IDENTITY:-}" ]]; then
    IDENTITY="$VOICEINPUT_SIGN_IDENTITY"
elif security find-identity -p codesigning | grep -qF "\"$LOCAL_IDENTITY\""; then
    IDENTITY="$LOCAL_IDENTITY"
else
    IDENTITY="-"
    echo "warning: no local signing certificate; Accessibility must be granted again after installing" >&2
fi
DIST="$ROOT/dist"
APP="$DIST/VoiceInput.app"
cd "$ROOT"

swift build -c release --scratch-path "$SCRATCH" --product VoiceInput
BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)/VoiceInput"

# Everything is assembled and verified in a staging folder; dist/ changes only at the end.
mkdir -p "$DIST"
STAGE="$(mktemp -d "$DIST/.staging.XXXXXX")"
cleanup() {
    # Restore the previous app if the final swap was interrupted.
    if [[ -d "$STAGE/previous.app" && ! -e "$APP" ]]; then mv "$STAGE/previous.app" "$APP"; fi
    rm -rf "$STAGE"
    rmdir "$DIST" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

NEW="$STAGE/VoiceInput.app"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
cp Resources/Info.plist "$NEW/Contents/Info.plist"
printf 'APPL????' > "$NEW/Contents/PkgInfo"
cp "$BIN" "$NEW/Contents/MacOS/VoiceInput"
strip -rSTx "$NEW/Contents/MacOS/VoiceInput"

swift scripts/make-icon.swift "$STAGE/AppIcon.iconset"
iconutil -c icns "$STAGE/AppIcon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"

xattr -cr "$NEW"
# Hardened runtime, microphone entitlement, no sandbox (the app starts the user's CLI).
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none \
    --entitlements Resources/VoiceInput.entitlements "$NEW"

plutil -lint "$NEW/Contents/Info.plist"
codesign --verify --strict --verbose=2 "$NEW"

if [[ -e "$APP" ]]; then mv "$APP" "$STAGE/previous.app"; fi
mv "$NEW" "$APP"
echo "Built $APP"
