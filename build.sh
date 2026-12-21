#!/bin/bash
# Usage: ./build.sh [app|distribution|unit|test|translation] [build-directory] [app-path or test flags]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-app}"
WORK="${2:-$ROOT/.build}"
case "$MODE" in
    app|distribution|unit|test|translation) ;;
    *) echo "Usage: ./build.sh [app|distribution|unit|test|translation] [build-directory] [app-path or test flags]" >&2; exit 2 ;;
esac
if [[ "$(uname -sm)" != "Darwin arm64" ]]; then
    echo "An Apple silicon Mac running macOS 15 or later is required." >&2
    exit 1
fi
mkdir -p "$WORK/cache" "$WORK/models"
WORK="$(cd "$WORK" && pwd)"
APP="${3:-$WORK/DownEcho.app}"
if [[ "$MODE" == app || "$MODE" == distribution ]]; then
    [[ "$APP" == /* ]] || APP="$PWD/$APP"
    [[ "$APP" == */DownEcho.app ]] || { echo "Expected a path ending in DownEcho.app" >&2; exit 2; }
fi
cd "$ROOT"
temp="$(mktemp -d "$WORK/build.XXXXXXXX")"
trap 'rm -rf "$temp"' EXIT

verify() {
    local digest
    digest="$(shasum -a 256 < "$1")"
    if [[ "${digest%% *}" != "$2" ]]; then
        echo "SHA-256 mismatch: $1" >&2
        return 1
    fi
    echo "Verified $(basename "$1")"
}
fetch() {
    local path="$1" sha="$2" url="$3"
    if [[ -f "$path" ]]; then
        verify "$path" "$sha"
        return
    fi
    local part="$temp/download.part"
    curl --proto '=https' --proto-redir '=https' -fL --retry 3 --progress-bar "$url" -o "$part"
    verify "$part" "$sha"
    mv "$part" "$path"
}

models=()
runtime=""
while read -r kind name sha url bytes; do
    case "$kind" in
        \#*|"") continue ;;
        runtime) runtime="$WORK/$name"; fetch "$runtime" "$sha" "$url" ;;
        translation-runtime) llama="$WORK/$name"; fetch "$llama" "$sha" "$url" ;;
        haas-runtime)
            if [[ "$MODE" != translation ]]; then
                haas="$WORK/$name"
                fetch "$haas" "$sha" "$url"
            fi ;;
        audio-runtime)
            if [[ "$MODE" != translation ]]; then
                audio="$WORK/$name"
                fetch "$audio" "$sha" "$url"
            fi ;;
        model)
            if [[ "$MODE" == app || "$MODE" == test ]]; then
                fetch "$WORK/models/$name" "$sha" "$url"
                models+=("$name")
            fi ;;
        *) echo "Unexpected dependency type: $kind" >&2; exit 1 ;;
    esac
done < Dependencies.lock

# Only use files unpacked from the verified archive for this build.
unzip -oq "$runtime" -d "$temp"
FW="$temp/TranscribeCpp.xcframework/macos-arm64_x86_64"
unzip -oq "$llama" 'build-apple/llama.xcframework/macos-arm64_x86_64/*' -d "$temp"
LLAMA="$temp/build-apple/llama.xcframework/macos-arm64_x86_64"
FLAGS=(-swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$WORK/cache")
# Some CLT installations contain a duplicate SwiftBridging module.
# Supply a build-local overlay without modifying the toolchain.
INC="$(dirname "$(xcrun --find swiftc)")/../include/swift"
if grep -qs 'module SwiftBridging' "$INC/module.modulemap" && grep -qs 'module SwiftBridging' "$INC/bridging.modulemap"; then
    INC="$(cd "$INC" && pwd)"
    touch "$temp/empty.map"
    cat > "$temp/overlay.yaml" <<MAP
version: 0
roots:
  - type: file
    name: '$INC/module.modulemap'
    external-contents: '$temp/empty.map'
MAP
    FLAGS+=(-vfsoverlay "$temp/overlay.yaml")
fi
compileSwift() {
    xcrun swiftc "${FLAGS[@]}" "$@"
}
if [[ "$MODE" != translation ]]; then
    bash Scripts/build-audio.sh "$audio" "$temp/dsp"
    mkdir "$temp/haas"
    tar -xzf "$haas" -C "$temp/haas" --strip-components=1
    swift="$temp/haas/ondevice/coreml/swift/Sources/HaasCoreML"
    patch -d "$swift" -p1 < Scripts/haas-timing.patch
    compileSwift -O -whole-module-optimization -parse-as-library -module-name HaasCoreML \
        -emit-library -static -emit-module -emit-module-path "$temp/haas/HaasCoreML.swiftmodule" \
        "$swift"/*.swift -o "$temp/haas/libHaasCoreML.a"
    FLAGS+=(-I "$temp/dsp/include" -I "$temp/haas")
fi
plutil -lint Info.plist Resources/{ja,en}.lproj/{Localizable,InfoPlist}.strings
if [[ "$MODE" == unit || "$MODE" == test ]]; then
    compileSwift -F "$FW" -typecheck Sources/*.swift
    compileSwift -F "$LLAMA" -typecheck Sources/TranslationProtocol.swift Sources/TranslationService/*.swift
    optimization="-Onone"
    if [[ "$MODE" == test ]]; then optimization="-O"; fi
    compileSwift "$optimization" -F "$FW" -framework CTranscribe -Xlinker -rpath -Xlinker "$FW" \
        Sources/{Problem,Localization,Models,TranslationModels,TranslationProtocol,TranslationQueue,Capture,Haas,Engine,PlaybackReference,MicrophoneProcessing,Speakers,Pipeline,TranscriptLayout,Recording,History,Subtitles,Dictation}.swift Tests/*.swift "$temp/dsp/libspeexdsp.a" "$temp/haas/libHaasCoreML.a" -o "$temp/tests"
    if [[ "$MODE" == unit ]]; then
        "$temp/tests" --unit
    else
        say -v Kyoko -o "$temp/speech.aiff" 'こんにちは。今日は日本語の音声認識をテストします。明日の会議は、午前十時からです。'
        say -v Daniel -o "$temp/male.aiff" 'I would like to give you a quick update on the meeting. We will start tomorrow morning at ten and then we will have a short break.'
        "$temp/tests" "$WORK/models" "$temp/speech.aiff" "$temp/male.aiff" "${@:3}"
    fi
    exit 0
fi

bundle="$temp/DownEcho.app"
resources="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/"{MacOS,Frameworks} "$resources/Models" "$temp/DownEcho.iconset"
identity="${DOWNECHO_SIGN_IDENTITY:--}"
xpc="$bundle/Contents/XPCServices/Translation.xpc"
mkdir -p "$xpc/Contents/MacOS"
cp Info.plist "$bundle/Contents/"
cp Resources/Translation-Info.plist "$xpc/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
    plutil -insert "$key" -string "$(plutil -extract "$key" raw Info.plist)" "$xpc/Contents/Info.plist"
done
if [[ "$MODE" == translation ]]; then
    FLAGS+=(-DTRANSLATION_TESTS)
    plutil -replace CFBundleIdentifier -string local.downecho.TranslationTests "$bundle/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string local.downecho.TranslationTests.Translation "$xpc/Contents/Info.plist"
fi
ditto "$LLAMA/llama.framework" "$bundle/Contents/Frameworks/llama.framework"
compileSwift -O -F "$LLAMA" -framework llama -Xlinker -rpath -Xlinker @executable_path/../../../../Frameworks \
    Sources/TranslationProtocol.swift Sources/TranslationService/*.swift -o "$xpc/Contents/MacOS/Translation"
codesign --force --timestamp=none --sign "$identity" "$bundle/Contents/Frameworks/llama.framework"
codesign --force --timestamp=none --sign "$identity" --entitlements Resources/Translation.entitlements "$xpc"
if [[ "$MODE" == translation ]]; then
    compileSwift Sources/{Problem,Localization,Models,TranslationProtocol,TranslationModels}.swift Tests/XPC/Client.swift -o "$bundle/Contents/MacOS/DownEcho"
    codesign --force --timestamp=none --sign "$identity" "$bundle"
    "$bundle/Contents/MacOS/DownEcho" "${@:3}"
    exit 0
fi
compileSwift -O -whole-module-optimization -F "$FW" -framework CTranscribe \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks Sources/*.swift "$temp/dsp/libspeexdsp.a" "$temp/haas/libHaasCoreML.a" -o "$bundle/Contents/MacOS/DownEcho"
compileSwift Icon.swift -o "$temp/icon"
"$temp/icon" "$temp/DownEcho.iconset"
iconutil -c icns "$temp/DownEcho.iconset" -o "$resources/DownEcho.icns"
for locale in ja en; do
    mkdir -p "$resources/$locale.lproj"
    cp "Resources/$locale.lproj/"{Localizable,InfoPlist}.strings "$resources/$locale.lproj/"
done
mkdir -p "$resources/Licenses"
for name in LICENSE-Apache-2 LICENSE-ggml LICENSE-nemotron LICENSE-silero \
            LICENSE-transcribe LICENSE-llama Models NOTICE-nemotron NOTICE-silero; do
    cp "Resources/Licenses/$name.txt" "$resources/Licenses/"
done
cp "$temp/dsp/LICENSE-speexdsp.txt" "$resources/Licenses/LICENSE-speexdsp.txt"
cp "$temp/haas/LICENSE" "$resources/Licenses/LICENSE-haas.txt"
cp "$swift/PrivacyInfo.xcprivacy" "$resources/"
cp LICENSE NOTICE "$resources/"
ditto "$FW/CTranscribe.framework" "$bundle/Contents/Frameworks/CTranscribe.framework"
if [[ "$MODE" == distribution ]]; then
    grep '^model ' Dependencies.lock > "$resources/Models.lock"
else
    for name in "${models[@]}"; do
        cp -c "$WORK/models/$name" "$resources/Models/" || cp "$WORK/models/$name" "$resources/Models/"
    done
fi
# A consistent identity can preserve macOS permission grants across updates.
# The default is ad hoc. No timestamp service or notarization is used.
codesign --force --timestamp=none --sign "$identity" "$bundle/Contents/Frameworks/CTranscribe.framework"
codesign --force --timestamp=none --sign "$identity" "$bundle"
codesign --verify --deep --strict "$bundle"

mkdir -p "$(dirname "$APP")"
if [[ -e "$APP" || -L "$APP" ]]; then
    id="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -L "$APP" || "$id" != "local.downecho.app" ]]; then
        echo "Refusing to replace an unrelated destination: $APP" >&2
        exit 1
    fi
    # Install only after a complete, signed build. Keep a recoverable copy
    # outside the temp directory until the replacement succeeds.
    backup="$(mktemp -d "$(dirname "$APP")/.downEcho-previous.XXXXXXXX")"
    mv "$APP" "$backup/"
    if ! mv "$bundle" "$APP"; then
        mv "$backup/DownEcho.app" "$APP"
        exit 1
    fi
    rm -rf "$backup"
else
    mv "$bundle" "$APP"
fi
echo "Built $APP"
