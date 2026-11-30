#!/usr/bin/env bash
# Sends a signed app (zipped on the way) or DMG to Apple's notary service,
# waits for the verdict, and staples the ticket so Gatekeeper can check it
# offline.
#
# Usage: scripts/notarize.sh <Burrow.app | file.dmg>
#
# Environment (an App Store Connect API key with the Developer role):
#   NOTARY_KEY_PATH   the AuthKey_XXXXXXXXXX.p8 file
#   NOTARY_KEY_ID     its key ID
#   NOTARY_ISSUER_ID  the issuer ID shown above the list of keys
set -euo pipefail

TARGET="$1"
: "${NOTARY_KEY_PATH:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"
AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")

SUBMISSION="$TARGET"
if [[ "$TARGET" == *.app ]]; then
    SUBMISSION="$(mktemp -d)/$(basename "$TARGET" .app).zip"
    ditto -c -k --keepParent "$TARGET" "$SUBMISSION"
fi

RESULT="$(mktemp)"
xcrun notarytool submit "$SUBMISSION" "${AUTH[@]}" --wait --timeout 30m --output-format json | tee "$RESULT"
echo
field() { /usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$RESULT" "$1"; }
if [[ "$(field status)" != "Accepted" ]]; then
    echo "Notarization ended with status '$(field status)'. Apple's log:" >&2
    xcrun notarytool log "$(field id)" "${AUTH[@]}" >&2 || true
    exit 1
fi

xcrun stapler staple "$TARGET"
xcrun stapler validate "$TARGET"
