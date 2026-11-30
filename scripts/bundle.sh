#!/usr/bin/env bash
# Builds the Burrow executable with SwiftPM and assembles build/Burrow.app.
# Usage: scripts/bundle.sh [debug|release]   (default: release)
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

swift build -c "$CONFIG" --product Burrow
swift build -c "$CONFIG" --product burrow-askpass
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="$ROOT/build/Burrow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Burrow" "$APP/Contents/MacOS/Burrow"
# ssh runs this as SSH_ASKPASS to ask for passwords, passphrases and 2FA codes.
cp "$BIN_DIR/burrow-askpass" "$APP/Contents/MacOS/burrow-askpass"
cp "$ROOT/Support/Info.plist" "$APP/Contents/Info.plist"

# Ad-hoc signature so the bundle launches locally. Developer ID signing and
# notarization are added in the release milestone.
codesign --force --sign - "$APP/Contents/MacOS/burrow-askpass"
codesign --force --sign - "$APP"

echo "$APP"
