#!/bin/bash
# Build a local ad-hoc trial. This does not change the regular Xcode scheme,
# request managed signing, or publish anything.
set -euo pipefail
cd "$(dirname "$0")/.."

output=${1:-build/trial}
mkdir -p "$output"
output=$(cd "$output" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/promptdock-trial.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
name='PromptDock Trial'
bundle_id=com.promptdock.PromptDock.Trial
entitlements="$PWD/PromptDock/PromptDockTrial.entitlements"

# The extension target can still be built as a dependency, but the embed
# phase must not copy it into the trial. Check this before signing.
builder=(xcodebuild install)
if command -v airbuild-xcode >/dev/null 2>&1; then
    # AirBuild pins the default Mac architecture; this wrapper honours ARCHS.
    builder=(airbuild-xcode install)
fi
"${builder[@]}" -project PromptDock.xcodeproj -scheme PromptDock -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
    DSTROOT="$work/install" ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" PROMPTDOCK_DISPLAY_NAME_SUFFIX=' Trial' \
    PROMPTDOCK_APP_GROUP_IDENTIFIER= \
    PROMPTDOCK_EXTRA_EXCLUDED_SOURCE_FILE_NAMES=PromptDockWidget.appex \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PROMPTDOCK_AD_HOC_TRIAL' \
    -quiet

app="$work/$name.app"
ditto "$work/install/Applications/PromptDock.app" "$app"
test ! -e "$app/Contents/PlugIns"
codesign --force --sign - --options runtime --entitlements "$entitlements" "$app"

verify_bundle() {
    local app=$1 plist="$1/Contents/Info.plist" arch archs
    test ! -e "$app/Contents/PlugIns"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = "$bundle_id"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$plist")" = "$name"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$plist")" = "$name"
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")" = '14.0'
    test -z "$(/usr/libexec/PlistBuddy -c 'Print :PromptDockAppGroupIdentifier' "$plist" 2>/dev/null || true)"
    archs=$(lipo -archs "$app/Contents/MacOS/PromptDock")
    case "$archs" in
        'arm64 x86_64'|'x86_64 arm64') printf 'Trial architectures: %s\n' "$archs" ;;
        *) printf 'Unexpected trial architectures: %s\n' "$archs" >&2; return 1 ;;
    esac
    codesign --verify --deep --strict --all-architectures --verbose=2 "$app"
    for arch in arm64 x86_64; do
        codesign -d --arch "$arch" --verbose=4 "$app" 2> "$work/signature"
        grep -qx 'Signature=adhoc' "$work/signature"
        grep -qx 'TeamIdentifier=not set' "$work/signature"
        codesign -d --arch "$arch" --entitlements :- "$app" > "$work/signed-entitlements"
        plutil -convert xml1 -o "$work/expected.plist" "$entitlements"
        plutil -convert xml1 -o "$work/actual.plist" "$work/signed-entitlements"
        diff -u "$work/expected.plist" "$work/actual.plist"
    done
}

verify_bundle "$app"
zip="$work/PromptDock-Trial.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
mkdir "$work/roundtrip"
ditto -x -k "$zip" "$work/roundtrip"
verify_bundle "$work/roundtrip/$name.app"
cp "$zip" "$output/PromptDock-Trial.zip"
printf 'Verified trial ZIP: %s\n' "$output/PromptDock-Trial.zip"
