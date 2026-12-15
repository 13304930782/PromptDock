#!/usr/bin/env bash
# runmacos --source . --command 'bash SyncCore/Tools/portable-preview-mac.sh' --output portable-mac
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcodebuild -version
sw_vers
# Match daily-mac-check.sh, replacing only its entry point.
sources=(Mobile/Cloud*.swift SyncCore/Tools/portable-preview-mac.swift)
while IFS= read -r -d '' file; do sources+=("$file"); done < <(
    find PromptDock -name '*.swift' ! -name PromptDockApp.swift -print0
)
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" -module-name PromptDock \
    -D PROMPTDOCK_CLOUD_DIRECT -D PROMPTDOCK_AD_HOC_TRIAL \
    "${sources[@]}" -o "$work/preview"
mkdir -p portable-mac
TMPDIR="$work/" "$work/preview" -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
