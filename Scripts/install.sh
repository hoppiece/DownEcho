#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Prefer the existing copy. Never install over the iOS simulator or a different bundle.
directory="${INSTALL_DIR:-}"
if [[ -z "$directory" ]]; then
    directory=/Applications
    if [[ -d "$HOME/Applications/DownEcho.app" && ! -d /Applications/DownEcho.app ]]; then
        directory="$HOME/Applications"
    elif [[ ! -d /Applications/DownEcho.app && ! -w /Applications ]]; then
        directory="$HOME/Applications"
    fi
fi
mkdir -p "$directory"
directory="$(cd "$directory" && pwd -P)"
target="$directory/DownEcho.app"
stage="$(mktemp -d "$directory/.DownEcho-install.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
identity="${DOWNECHO_SIGN_IDENTITY:-}"
original=absent

if [[ -e "$target" || -L "$target" ]]; then
    if [[ -L "$target" || ! -d "$target" ]] ||
       [[ "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" 2>/dev/null || true)" != local.downecho.app ]]; then
        echo "Refusing to replace an unrelated destination: $target" >&2
        exit 1
    fi
    original="$(stat -f '%d:%i' "$target")"
    # Match the exact public signing certificate, never an arbitrary keychain identity.
    if [[ -z "$identity" ]]; then
        signature="$(codesign -dv "$target" 2>&1)"
        if ! grep -q '^Signature=adhoc$' <<< "$signature"; then
            codesign --verify --deep --strict "$target"
            codesign -d --extract-certificates="$stage/cert" "$target"
            if [[ -f "$stage/cert0" ]]; then
                identity="$(shasum -a 1 "$stage/cert0" | awk '{print toupper($1)}')"
            fi
            if [[ -z "$identity" ]] || ! security find-identity -v -p codesigning | grep -F " $identity " > /dev/null; then
                echo 'Matching signing identity unavailable. Set DOWNECHO_SIGN_IDENTITY explicitly (- for ad hoc).' >&2
                exit 1
            fi
        fi
    fi
fi

# Reuse downloaded models in Application Support. Keep the old bundle in place
# until the whole new bundle has been built and its signature verified.
export DOWNECHO_SIGN_IDENTITY="${identity:--}"
./build.sh distribution "${BUILD_DIR:-.build}" "$stage/DownEcho.app"
codesign --verify --deep --strict "$stage/DownEcho.app"
xcrun swift Scripts/Install.swift "$target" "$stage/DownEcho.app" "$original" || {
    result=$?
    # App Management may let a terminal create a new app but refuse to
    # update an existing one. Leave a verified copy for a Finder install.
    if [[ $result == 77 ]]; then
        fallback="$(mktemp -d "${BUILD_DIR:-.build}/install.XXXXXXXX")"
        ditto "$stage/DownEcho.app" "$fallback/DownEcho.app"
        codesign --verify --deep --strict "$fallback/DownEcho.app"
        ln -s "$directory" "$fallback/Applications"
        echo "Open this folder in Finder and drag DownEcho onto Applications:" >&2
        echo "$(cd "$fallback" && pwd -P)" >&2
    fi
    exit "$result"
}
