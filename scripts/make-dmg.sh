#!/usr/bin/env bash
# Packs Burrow.app into a compressed disk image with an Applications shortcut.
#
# Usage: scripts/make-dmg.sh <Burrow.app> <output.dmg>
# With SIGN_IDENTITY set (a Developer ID Application identity), the image is
# signed too, which notarizing the DMG expects.
set -euo pipefail

APP="$1"
OUT="$2"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

ditto "$APP" "$STAGING/Burrow.app"
ln -s /Applications "$STAGING/Applications"
rm -f "$OUT"
hdiutil create -volname "Burrow" -srcfolder "$STAGING" -fs HFS+ -format UDZO -imagekey zlib-level=9 \
    -ov "$OUT" >/dev/null

if [[ -n "${SIGN_IDENTITY:-}" && "${SIGN_IDENTITY}" != "-" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$OUT"
fi
echo "$OUT"
