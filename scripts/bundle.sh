#!/usr/bin/env bash
# Builds the Burrow executable with SwiftPM and assembles build/Burrow.app.
# Usage: scripts/bundle.sh [debug|release]   (default: release)
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

swift build -c "$CONFIG" --product Burrow
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="$ROOT/build/Burrow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Burrow" "$APP/Contents/MacOS/Burrow"
cp "$ROOT/Support/Info.plist" "$APP/Contents/Info.plist"

# Ad-hoc signature so the bundle launches locally. Developer ID signing and
# notarization are added in the release milestone.
codesign --force --sign - "$APP"

echo "$APP"
