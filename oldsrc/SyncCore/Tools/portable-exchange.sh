#!/usr/bin/env bash
# From a checkout with history: bash SyncCore/Tools/portable-exchange.sh --cloud PROJECT
# On a local Mac omit --cloud PROJECT.
set -euo pipefail
cd "$(dirname "$0")/../.."
v1=e6e039451b0dc09d12daf9cc8e291e902ea0968e
v2=6d189c849152893e1584dad602b288da53dbefb6
archive() {
    git archive --format=tar.gz "$1" PromptDock/Models \
        PromptDock/Services/{BackupService,CategoryImageProcessor,DataSafety}.swift "${@:2}"
}
# AirBuild omits .git. Pass only the pinned source subsets to the disposable Mac,
# without modifying the checkout or relying on network access from the builder.
if [[ ${1:-} == --cloud ]]; then
    old1=$(archive "$v1" | base64 | tr -d '\n')
    old2=$(archive "$v2" PromptDock/Shared/PromptTemplate.swift Mobile/Organization.swift | base64 | tr -d '\n')
    exec runmacos "${2:?project ID required}" --command "bash SyncCore/Tools/portable-exchange.sh --archives '$old1' '$old2'"
fi
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
mkdir "$work/v1" "$work/v2"
if [[ ${1:-} == --archives ]]; then
    printf %s "$2" | base64 -D | tar -xz -C "$work/v1"
    printf %s "$3" | base64 -D | tar -xz -C "$work/v2"
else
    archive "$v1" | tar -xz -C "$work/v1"
    archive "$v2" PromptDock/Shared/PromptTemplate.swift Mobile/Organization.swift | tar -xz -C "$work/v2"
fi
xcodebuild -version
sw_vers
arch=$(uname -m)

# Use an available Builder iPhone, not the shared preview or a Mac fallback.
udid=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [(device["state"] == "Booted", runtime, device["udid"])
          for runtime, devices in json.load(sys.stdin)["devices"].items() if ".iOS-" in runtime
          for device in devices if device["name"].startswith("iPhone")]
if not phones: sys.exit("An iOS Simulator runtime with an available iPhone is required")
print(max(phones)[2])')
xcrun simctl bootstatus "$udid" -b

# Build only the production model + file services, without app entry points or sync.
flags=(-swift-version 5 -parse-as-library -O -whole-module-optimization)
compile() {
    local root=$1 suffix=$2
    local -a files
    files=(SyncCore/Tools/portable-exchange.swift "$root"/PromptDock/Models/*.swift
        "$root"/PromptDock/Services/{DataSafety,BackupService}.swift)
    if [[ $suffix != v1 ]]; then files+=("$root/PromptDock/Shared/PromptTemplate.swift"); fi
    case "$suffix" in
        v1) files+=(-D LEGACY_V1) ;;
        v2) files+=(-D LEGACY_V2) ;;
        *) files+=(PromptDock/Services/{AppLanguage,BackupArchive,LocalSafetyCopy,PortableBackup}.swift) ;;
    esac
    xcrun --sdk macosx swiftc "${flags[@]}" -target "$arch-apple-macosx14.0" \
        -module-name PromptDock "${files[@]}" "$root/PromptDock/Services/CategoryImageProcessor.swift" -o "$work/mac$suffix"
    if [[ $suffix == v1 ]]; then return; fi # No iOS app in this revision.
    # The mobile image validator lives in the same file as the organization UI.
    sed -n '/^import /p; /^enum CategoryImageProcessor {$/,/^}$/p' "$root/Mobile/Organization.swift" > "$work/CategoryImageProcessor.swift"
    xcrun --sdk iphonesimulator swiftc "${flags[@]}" -target "$arch-apple-ios17.0-simulator" \
        -module-name PromptDockMobile "${files[@]}" "$work/CategoryImageProcessor.swift" -o "$work/phone$suffix"
}

# Exchange only the files. Delete each sender store before launching a fresh receiver.
mkdir "$work/from-mac" "$work/from-phone"
echo "Historical v1: $v1 (Mac only); v2: $v2 (Mac + iOS)"
compile "$work/v1" v1
"$work/macv1" historical "$work/from-mac"
cp "$work/from-mac/v1.json" "$work/from-phone/v1.json"
compile "$work/v2" v2
"$work/macv2" historical "$work/from-mac"
xcrun simctl spawn "$udid" "$work/phonev2" historical "$work/from-phone"
compile . ''
"$work/mac" send "$work/from-mac"
xcrun simctl spawn "$udid" "$work/phone" send "$work/from-phone"
"$work/mac" receive "$work/from-phone"
xcrun simctl spawn "$udid" "$work/phone" receive "$work/from-mac"
echo 'PASS: iOS Simulator → native macOS and native macOS → iOS Simulator'
