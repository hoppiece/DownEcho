#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-local}
[[ "$mode" == local || "$mode" == release ]] || exit 2
mkdir -p .build/dist
temp="$(mktemp -d "$PWD/.build/package.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
zip=DownEcho-macOS-arm64.zip
ditto -c -k --sequesterRsrc --keepParent ".build/DownEcho.app" "$temp/$zip"

# Validate the consumer's copy, including the framework symlinks and signed manifest.
cd "$temp"
ditto -x -k "$zip" unpacked
app="unpacked/DownEcho.app"
codesign --verify --strict --deep "$app"
service="$app/Contents/XPCServices/Translation.xpc"
test "$(lipo -archs "$service/Contents/MacOS/Translation")" = arm64
for key in CFBundleShortVersionString CFBundleVersion; do
    test "$(plutil -extract "$key" raw "$app/Contents/Info.plist")" = "$(plutil -extract "$key" raw "$service/Contents/Info.plist")"
done
codesign -d --entitlements - --xml "$service" > service.plist
/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' service.plist | grep -x true
if grep -q 'com.apple.security.network' service.plist; then exit 1; fi
test -s "$app/Contents/Resources/Licenses/LICENSE-llama.txt"
test -s "$app/Contents/Resources/Licenses/LICENSE-haas.txt"
test -s "$app/Contents/Resources/PrivacyInfo.xcprivacy"
test -z "$(find "$app" \( -name '*.mlpackage' -o -name '*.mlmodelc' -o -name decoder.bin \) -print -quit)"
test -s "$app/Contents/Resources/Licenses/LICENSE-speexdsp.txt"
test "$(lipo -archs "$app/Contents/MacOS/DownEcho")" = arm64
test -z "$(find "$app" -iname '*.gguf' -print -quit)"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
cmp "$app/Contents/Resources/Models.lock" <(grep '^model ' ../../Dependencies.lock)
test -s "$app/Contents/Resources/Licenses/Models.txt"
test -s "$app/Contents/Resources/DownEcho.icns"
for locale in en ja; do
    plutil -lint "$app/Contents/Resources/$locale.lproj/"{Localizable,InfoPlist}.strings
done
if [[ "$mode" == release ]]; then
    [[ "${APPLE_TEAM_ID:?}" =~ ^[A-Z0-9]{10}$ ]]
    [[ "${GITHUB_REF_NAME:?}" == "v$version" ]]
    for component in "$app" "$service" "$app/Contents/Frameworks/"{CTranscribe,llama}.framework; do
        codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$component"
    done
    codesign -d --entitlements - --xml "$app" > entitlements.plist
    /usr/libexec/PlistBuddy -c "Print :com.apple.security.device.audio-input" entitlements.plist | grep -x true
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=4 "$app"
fi
shasum -a 256 "$zip" > "$zip.sha256"
shasum -a 256 -c "$zip.sha256"
mv "$zip" "$zip.sha256" ../dist/
printf 'Packaged DownEcho %s in .build/dist/%s\n' "$version" "$zip"
