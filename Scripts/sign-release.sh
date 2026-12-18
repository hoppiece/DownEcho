#!/bin/bash
# Run only on a disposable macOS runner, after the build is complete.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${APPLE_CERTIFICATE_P12:?}" "${APPLE_CERTIFICATE_PASSWORD:?}" "${APPLE_TEAM_ID:?}"
[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]
umask 077
original=()
while IFS= read -r path; do
    original+=("$path")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.+)"$/\1/')
[[ ${#original[@]} -gt 0 ]]
tmp=$(mktemp -d "$RUNNER_TEMP/sign.XXXXXXXX")
keychain="$tmp/release.keychain-db"
cleanup() {
    security list-keychains -d user -s "${original[@]}"
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$tmp"
}
trap cleanup EXIT

password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
# codesign also searches the user keychain list for intermediate certificates.
security list-keychains -d user -s "$keychain" "${original[@]}"
# A PKCS#12 exported from Keychain may omit the intermediate.
curl --fail --silent --show-error --retry 3 https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$tmp/g2.cer"
echo "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a  $tmp/g2.cer" | shasum -a 256 -c -
security import "$tmp/g2.cer" -k "$keychain"
printf '%s' "$APPLE_CERTIFICATE_P12" | base64 -D > "$tmp/signing.p12"
security import "$tmp/signing.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
unset APPLE_CERTIFICATE_P12 APPLE_CERTIFICATE_PASSWORD
rm -f "$tmp/signing.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
identity=$(security find-identity -v -p codesigning "$keychain" |
    awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0, team) {print $2}')
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || { echo 'Expected exactly one valid Developer ID Application identity.' >&2; exit 1; }

app=".build/DownEcho.app"
sign=(codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp)
"${sign[@]}" "$app/Contents/Frameworks/CTranscribe.framework"
"${sign[@]}" "$app/Contents/Frameworks/llama.framework"
"${sign[@]}" --entitlements Resources/Translation.entitlements "$app/Contents/XPCServices/Translation.xpc"
"${sign[@]}" --entitlements Resources/DownEcho.entitlements "$app"
codesign --verify --deep --strict "$app"
