#!/usr/bin/env bash
# Run from a macOS checkout or via runmacos PROJECT --command 'bash SyncCore/Tools/daily-mac-check.sh'.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcodebuild -version
sw_vers
# Match the Direct generator's Swift sources except for the app entry point.
sources=(Mobile/Cloud*.swift SyncCore/Tools/daily-mac-check.swift)
while IFS= read -r -d '' file; do sources+=("$file"); done < <(
    find PromptDock -name '*.swift' ! -name PromptDockApp.swift -print0
)
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -O -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" -module-name PromptDock \
    -D PROMPTDOCK_CLOUD_DIRECT -D PROMPTDOCK_AD_HOC_TRIAL \
    "${sources[@]}" -o "$work/check"
# Keep synthetic stores and the exported copy under the cleanup trap even on assertion failure.
TMPDIR="$work/" "$work/check"
