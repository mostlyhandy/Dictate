#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:---install}"
if [[ $# -gt 1 || ! "$mode" =~ ^--(install|stage|personal|preview|official)$ ]]; then
    echo "Usage: scripts/build-app.sh [--stage|--personal|--preview|--official]" >&2
    exit 2
fi

identity="${DICTATE_SIGN_IDENTITY:--}"
installed="$HOME/Applications/Dictate.app"
args=(-c release --disable-automatic-resolution)
if [[ "$mode" == --official ]]; then
    args+=(--traits OfficialUpdates)
fi
if [[ "$mode" == --personal || "$mode" == --official ]]; then
    [[ "$identity" != "-" ]] || { echo "Developer ID required" >&2; exit 1; }
fi
# SwiftPM shares its product directory across traits. Keep the requested
# executable and its resources together through signing.
mkdir -p build
mkdir build/packaging.lock || { echo "Another package build is active." >&2; exit 1; }
trap 'rmdir build/packaging.lock' EXIT
bin_dir="$(swift build "${args[@]}" --show-bin-path)"
swift build "${args[@]}"
stage="$(mktemp -d "$PWD/build/stage.XXXXXX")"
app="$stage/Dictate.app"
resources="$app/Contents/Resources"
info="$app/Contents/Info.plist"
mkdir -p "$app/Contents/MacOS" "$resources"
cp scripts/Info.plist "$info"
cp "$bin_dir/Dictate" "$app/Contents/MacOS/Dictate"
libraries="$(otool -L "$app/Contents/MacOS/Dictate")"
if [[ "$mode" == --official ]]; then
    [[ "$libraries" == *"@rpath/Sparkle.framework/"* ]] || exit 1
else
    [[ "$libraries" != *"Sparkle.framework/"* ]] || exit 1
fi
cp eval/cleanup-prompt.md eval/edit-prompt.md eval/vocabulary.txt LICENSE THIRD_PARTY_NOTICES.md "$resources/"
for bundle in Dictate_DictateCore FluidAudio_FluidAudio; do
    ditto "$bin_dir/$bundle.bundle" "$resources/$bundle.bundle"
done
cp .build/checkouts/FluidAudio/LICENSE "$resources/FluidAudio-LICENSE"
ditto .build/checkouts/FluidAudio/ThirdPartyLicenses "$resources/ThirdPartyLicenses"

sign=(--force --sign "$identity")
if [[ "$identity" != "-" ]]; then
    sign+=(--keychain "$HOME/Library/Keychains/login.keychain-db" --options runtime --timestamp)
fi
if [[ "$mode" == --preview ]]; then
    plutil -replace CFBundleIdentifier -string com.mostlyhandy.dictate.preview "$info"
    plutil -replace CFBundleName -string "Dictate Preview" "$info"
    plutil -insert CFBundleDisplayName -string "Dictate Preview" "$info"
    plutil -insert CFBundleIconFile -string Preview.icns "$info"
    plutil -insert DictatePreviewRevision -string "$(git rev-parse --short=10 HEAD)" "$info"
    plutil -replace NSMicrophoneUsageDescription -string "Dictate Preview uses your microphone for dictation and conversations you choose to record." "$info"
    icons="$stage/Preview.iconset"
    mkdir "$icons"
    sips -s format png scripts/Preview.svg --out "$stage/icon.png" >/dev/null
    for size in 16 32 128 256 512; do
        sips -Z "$size" "$stage/icon.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
        sips -Z "$((size * 2))" "$stage/icon.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$icons" -o "$resources/Preview.icns"
    rm -rf "$icons" "$stage/icon.png"
elif [[ "$mode" == --personal ]]; then
    codesign --verify --deep --strict "$installed"
    id="$(plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist")"
    [[ "$id" == *.dictate && "$id" != com.mostlyhandy.dictate ]] || exit 1
    plutil -replace CFBundleIdentifier -string "$id" "$info"
    plutil -insert DictatePersonalBuild -bool YES "$info"
elif [[ "$mode" == --official ]]; then
    artifacts=(.build/artifacts/*/Sparkle)
    [[ ${#artifacts[@]} == 1 ]] || exit 1
    sparkle="${artifacts[0]}"
    public_key="${DICTATE_UPDATE_PUBLIC_KEY:?Missing Sparkle public key}"
    [[ "$public_key" =~ ^[A-Za-z0-9+/]{43}=$ ]] || exit 1
    plutil -insert SUPublicEDKey -string "$public_key" "$info"
    /usr/libexec/PlistBuddy -c "Merge scripts/Updates.plist" "$info"
    cp "$sparkle/LICENSE" "$resources/Sparkle-LICENSE"
    framework="$app/Contents/Frameworks/Sparkle.framework"
    ditto "$bin_dir/Sparkle.framework" "$framework"
    for component in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app; do
        codesign "${sign[@]}" "$framework/Versions/Current/$component"
    done
    codesign "${sign[@]}" "$framework"
fi
codesign "${sign[@]}" --entitlements scripts/Dictate.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ "$mode" == --official || "$mode" == --personal ]]; then
    codesign --verify -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
fi
# Never overlay an old app with a different build's resources or helper tools.
if [[ "$mode" == --personal || ( "$mode" == --install && -e "$installed" ) ]]; then
    requirement="$(codesign -dr - "$installed" 2>&1 | sed -n 's/^designated => //p')"
    [[ "$identity" != "-" && -n "$requirement" ]] && codesign --verify -R="$requirement" "$app" || {
        echo "Refusing to replace a different installation." >&2; exit 1;
    }
    if [[ "$mode" == --install ]] && plutil -extract SUFeedURL raw "$installed/Contents/Info.plist" >/dev/null 2>&1; then
        echo "Refusing to replace an updater-managed installation." >&2; exit 1
    fi
fi
if [[ "$mode" == --install ]]; then
    mkdir -p "$HOME/Applications"
    destination="$installed"
elif [[ "$mode" == --official ]]; then
    mkdir -p build/official
    destination="$PWD/build/official/Dictate.app"
elif [[ "$mode" == --preview ]]; then
    destination="$PWD/build/Dictate Preview.app"
else
    destination="$PWD/build/Dictate.app"
fi
if [[ -e "$destination" ]]; then mv "$destination" "$stage/previous.app"; fi
mv "$app" "$destination" || { mv "$stage/previous.app" "$destination"; exit 1; }
if [[ "$mode" != --install ]]; then rm -rf "$stage/previous.app"; fi
rmdir "$stage" 2>/dev/null || true
echo "Verified $destination"
