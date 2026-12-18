#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${APPLE_ID:?}" "${APPLE_APP_SPECIFIC_PASSWORD:?}" "${APPLE_TEAM_ID:?}"
app=".build/DownEcho.app"
tmp=$(mktemp -d "$PWD/.build/notarize.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

# Submit a temporary ZIP. Only package the release after stapling the ticket.
ditto -c -k --keepParent "$app" "$tmp/submission.zip"
auth=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD")
xcrun notarytool submit "$tmp/submission.zip" "${auth[@]}" --output-format json > "$tmp/submission.json"
id=$(plutil -extract id raw "$tmp/submission.json")
echo "Notarization submission $id"
xcrun notarytool wait "$id" "${auth[@]}" --output-format json > "$tmp/result.json"
status=$(plutil -extract status raw "$tmp/result.json")
if [[ "$status" != Accepted ]]; then
    echo "Notarization failed ($status)" >&2
    xcrun notarytool log "$id" "${auth[@]}"
    exit 1
fi
xcrun stapler staple "$app"
