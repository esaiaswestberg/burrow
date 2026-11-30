#!/usr/bin/env bash
# Builds Burrow with SwiftPM and assembles build/Burrow.app.
#
# Usage: scripts/bundle.sh [debug|release]   (default: release)
#
# Environment:
#   VERSION        Marketing version, e.g. 1.2.0. Set for releases: it also
#                  keeps Sparkle's feed and key, which dev builds leave out.
#   BUILD_NUMBER   CFBundleVersion, which Sparkle compares. Defaults to the
#                  number of commits, so every release is higher than the last.
#   UNIVERSAL=1    Build for both arm64 and x86_64.
#   SIGN_IDENTITY  A "Developer ID Application: …" identity, which also turns on
#                  the hardened runtime and secure timestamps notarization needs.
#                  Defaults to "-", an ad-hoc signature for local use.
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${VERSION:-}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 0)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

STAGE="$ROOT/build/stage"
rm -rf "$STAGE"

# build <name> [extra swift build args…]: builds both executables and copies
# them, with Sparkle.framework, to build/stage/<name>. Copying right away
# matters: some toolchains use one output folder for every architecture.
build() {
    local name="$1"; shift
    swift build -c "$CONFIG" --product Burrow "$@"
    swift build -c "$CONFIG" --product burrow-askpass "$@"
    local bin
    bin="$(swift build -c "$CONFIG" --show-bin-path "$@")"
    mkdir -p "$STAGE/$name"
    cp "$bin/Burrow" "$bin/burrow-askpass" "$STAGE/$name/"
    ditto "$bin/Sparkle.framework" "$STAGE/$name/Sparkle.framework"
}

APP="$ROOT/build/Burrow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

if [[ "${UNIVERSAL:-}" == 1 ]]; then
    build arm64 --triple arm64-apple-macosx14.0
    build x86_64 --triple x86_64-apple-macosx14.0
    for tool in Burrow burrow-askpass; do
        lipo -create "$STAGE/arm64/$tool" "$STAGE/x86_64/$tool" -output "$APP/Contents/MacOS/$tool"
    done
    BUILT="$STAGE/arm64" # Sparkle.framework is universal already.
else
    build native
    BUILT="$STAGE/native"
    cp "$BUILT/Burrow" "$BUILT/burrow-askpass" "$APP/Contents/MacOS/"
fi
# burrow-askpass: ssh runs it as SSH_ASKPASS for passwords, passphrases and 2FA codes.

cp "$ROOT/Support/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Support/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION:-0.0.0-dev}" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PLIST"
if [[ -z "$VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :SUFeedURL" -c "Delete :SUPublicEDKey" "$PLIST"
fi

# Sparkle. Its XPC services are only needed by sandboxed apps; Burrow isn't one.
ditto "$BUILT/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" \
       "$APP/Contents/Frameworks/Sparkle.framework/XPCServices"
if ! otool -l "$APP/Contents/MacOS/Burrow" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Burrow"
fi

# Sign from the inside out.
SIGN=(codesign --force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    SIGN+=(--options runtime --timestamp)
fi
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
"${SIGN[@]}" "$SPARKLE/Versions/B/Autoupdate"
"${SIGN[@]}" "$SPARKLE/Versions/B/Updater.app"
"${SIGN[@]}" "$SPARKLE"
"${SIGN[@]}" "$APP/Contents/MacOS/burrow-askpass"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict "$APP"
rm -rf "$STAGE"

echo "$APP"
