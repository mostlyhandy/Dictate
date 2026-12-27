#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --stage ) ]]; then
    echo "Usage: scripts/build-app.sh [--stage]" >&2
    exit 2
fi

swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
app="$PWD/build/Dictate.app"
identity="${DICTATE_SIGN_IDENTITY:--}"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/Dictate" "$app/Contents/MacOS/Dictate"
cp eval/cleanup-prompt.md eval/edit-prompt.md eval/vocabulary.txt "$app/Contents/Resources/"
# SwiftPM dependency resources must travel with the app too.
for bundle in "$bin_dir/Dictate_DictateCore.bundle" "$bin_dir/FluidAudio_FluidAudio.bundle"; do
    [ -d "$bundle" ] || continue
    ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>Dictate</string>
    <key>CFBundleIdentifier</key><string>com.mostlyhandy.dictate</string>
    <key>CFBundleName</key><string>Dictate</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Dictate uses your microphone for Fn dictation and conversations you choose to record.</string>
</dict></plist>
PLIST

# Use the login keychain explicitly. Unrelated locked build keychains earlier in
# the user's search list can otherwise leave codesign waiting for authentication.
if [[ "$identity" == "-" ]]; then
    codesign --force --sign - --entitlements scripts/Dictate.entitlements "$app"
else
    codesign --force --keychain "$HOME/Library/Keychains/login.keychain-db" --options runtime --timestamp --entitlements scripts/Dictate.entitlements --sign "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
if [[ ${1:-} == --stage ]]; then
    echo "Verified $app"
    exit 0
fi
if [[ -d "$HOME/Applications/Dictate.app" ]] && { [[ "$identity" == "-" ]] || ! /usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$HOME/Applications/Dictate.app/Contents/Info.plist" | grep -qxF com.mostlyhandy.dictate; }; then
    echo "Staged only. Refusing to overwrite an existing installation with an ad hoc or differently identified build." >&2
    exit 1
fi
mkdir -p "$HOME/Applications"
ditto "$app" "$HOME/Applications/Dictate.app"
echo "Installed $HOME/Applications/Dictate.app"
