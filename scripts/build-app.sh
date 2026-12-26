#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
transport="Resources/.local-transport/primary"
if [[ ! -s "$transport" ]]; then
    echo "Missing local transport configuration: $transport (see README.md)" >&2
    exit 1
fi
swift build -j 4 -c release --product PinLink
binary="$(swift build -c release --show-bin-path)/PinLink"
app="dist/Plaud Plus.app"
if [[ "${1:-}" == "--voice-preview" ]]; then
    app="dist/preview/Plaud Plus 0.8.0 Speech.app"
    if [[ -e "$app" ]]; then
        echo "Preview exists: $app. Choose a new build number." >&2
        exit 1
    fi
elif [[ "${1:-}" == "--preview" ]]; then
    version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
    app="dist/preview/Plaud Plus $version.app"
fi
icons=".build/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icons"
swift scripts/icon.swift "$icons"
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
install -m 755 "$binary" "$app/Contents/MacOS/PinLink"
install -m 644 "$transport" "$app/Contents/Resources/transport.txt"
plutil -lint Resources/Info.plist
cp Resources/Info.plist "$app/Contents/Info.plist"
if [[ "${1:-}" == "--voice-preview" ]]; then
    plutil -replace CFBundleVersion -string 14 "$app/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "Plaud Plus 0.8.0 Speech" "$app/Contents/Info.plist"
    worker="$app/Contents/Resources/speech-worker"
    mkdir -p "$worker/scripts" "$worker/src/plaud_speech/engines"
    install -m 755 speech-worker/scripts/run_worker.sh "$worker/scripts/"
    install -m 644 speech-worker/src/plaud_speech/*.py "$worker/src/plaud_speech/"
    install -m 644 speech-worker/src/plaud_speech/engines/*.py "$worker/src/plaud_speech/engines/"
fi
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
codesign --verify --strict --verbose=2 "$app"
echo "$PWD/$app"
