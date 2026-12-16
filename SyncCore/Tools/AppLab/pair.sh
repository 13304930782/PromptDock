#!/usr/bin/env bash
# Disposable Builder only: runmacos --source . --command 'bash SyncCore/Tools/AppLab/pair.sh mac' --output output
set -euo pipefail
cd "$(dirname "$0")/../../.."
umask 077
[[ $# == 1 && ( $1 == mac || $1 == phone ) ]] || { echo 'Usage: pair.sh mac|phone' >&2; exit 2; }
actor=$1
if [[ -n ${REOPEN_CASE:-} ]]; then
    [[ $REOPEN_CASE == Control || $REOPEN_CASE == Restore || $REOPEN_CASE == Undo || $REOPEN_CASE == Edits ]]
    [[ ${MOCK_ONLY:-} == approved3043 ]]
fi
if [[ $actor == mac ]]; then peer=phone; else peer=mac; fi
[[ $(uname -s) == Darwin && ${HOME:-} == /* ]]
command -v airbuild-cache >/dev/null || { echo 'Requires disposable runmacos Builder' >&2; exit 1; }
mkdir output
work=$(mktemp -d)
udid= pid= side= folder= archive= ownedMacRoot=
phoneID=invalid.offline.phone
stop_app() {
    local i
    if [[ -n $pid ]]; then
        if [[ $side == phone ]]; then
            xcrun simctl terminate "$udid" "$phoneID" || return 1
        else
            kill "$pid" 2>/dev/null || true
            for ((i=0; i<30; i++)); do
                kill -0 "$pid" 2>/dev/null || break
                sleep .1
            done
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
        pid=
    fi
}
save_evidence() {
    local file
    for file in events.txt cloud.json trace.json; do
        if [[ -f $folder/$file && ! -L $folder/$file ]]; then
            cp "$folder/$file" "$archive/$file" || return 1
        fi
    done
}
cleanup() {
    set +e
    stop_app
    if [[ -n $archive ]]; then save_evidence; fi
    if [[ -n $udid ]]; then xcrun simctl delete "$udid"; fi
    if [[ -n $ownedMacRoot ]]; then rm -rf "$ownedMacRoot"; fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# Keep the two bundles and source lists independent, as in run.sh.
build() {
    local side=$1 id=invalid.offline.$1 app="$work/$1/Offline.app"
    local flags sources sdk plist exe file
    flags=(-swift-version 5 -parse-as-library -whole-module-optimization -D OFFLINE_APP -D PAIR_LAB)
    if [[ -n ${REOPEN_CASE:-} ]]; then flags+=(-D REOPEN_LAB); fi
    sources=(SyncCore/Tools/Offline/Boundary.swift SyncCore/Tools/AppLab/*.swift)
    test -s SyncCore/Tools/AppLab/Lab.swift
    if [[ $side == mac ]]; then
        grep -q OFFLINE_APP PromptDock/PromptDockApp.swift
        grep -q OFFLINE_APP PromptDock/Services/AppBootstrapController.swift
        sdk=macosx
        flags+=(-target "$(uname -m)-apple-macosx14.0" -module-name PromptDock -D PROMPTDOCK_CLOUD_DIRECT -D PROMPTDOCK_AD_HOC_TRIAL)
        sources+=(Mobile/Cloud*.swift)
        find PromptDock -name '*.swift' -print0 > "$work/files"
        while IFS= read -r -d '' file; do sources+=("$file"); done < "$work/files"
        plist="$app/Contents/Info.plist"
        exe="$app/Contents/MacOS/Offline"
        command -v screencapture >/dev/null
        cat > "$work/window.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let pid = Int(CommandLine.arguments[1])!
for window in windows where window[kCGWindowOwnerPID as String] as? Int == pid && window[kCGWindowLayer as String] as? Int == 0 {
    if let id = window[kCGWindowNumber as String] as? Int, id > 0 { print(id); exit(0) }
}
exit(1)
SWIFT
        xcrun --sdk macosx swiftc "$work/window.swift" -o "$work/window"
    else
        grep -q OFFLINE_APP Mobile/PromptDockMobileApp.swift
        sdk=iphonesimulator
        flags+=(-target "$(uname -m)-apple-ios17.0-simulator" -module-name PromptDockMobile)
        sources+=(Mobile/*.swift PromptDock/Models/*.swift PromptDock/Shared/*.swift
            PromptDock/Services/{AppLanguage,AirCrashReports,AirDeviceProof,AppFeedback,BackupService,BackupPanel,BackupArchive,LocalSafetyCopy,PortableBackup,DataSafety,PromptSearchService}.swift)
        plist="$app/Info.plist"
        exe="$app/Offline"
    fi
    mkdir -p "$(dirname "$exe")"
    python3 - "$plist" "$id" "$side" <<'PY'
import plistlib, sys
_, path, identifier, side = sys.argv
info = dict(CFBundleIdentifier=identifier, CFBundleName='Offline', CFBundleExecutable='Offline',
            CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0')
if side == 'phone':
    info.update(MinimumOSVersion='17.0', UIDeviceFamily=[1], UILaunchScreen={},
                CFBundleSupportedPlatforms=['iPhoneSimulator'], LSRequiresIPhoneOS=True)
else:
    info.update(LSMinimumSystemVersion='14.0', NSPrincipalClass='NSApplication')
with open(path, 'xb') as stream: plistlib.dump(info, stream)
PY
    xcrun --sdk "$sdk" swiftc "${flags[@]}" "${sources[@]}" -o "$exe"
    codesign --force --sign - --timestamp=none "$app"
    codesign --verify "$app"
    codesign -d --entitlements :- "$app" > "$work/entitlements"
    [[ ! -s $work/entitlements ]]
}
build mac
build phone
macExe="$work/mac/Offline.app/Contents/MacOS/Offline"

# Use an available device only as a template. Never install into an existing simulator.
template=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [(runtime, d["deviceTypeIdentifier"]) for runtime, devices in json.load(sys.stdin)["devices"].items()
      if ".iOS-" in runtime for d in devices if ".iPhone-" in d.get("deviceTypeIdentifier", "") and "duo" not in d["name"].lower() and "fold" not in d["name"].lower()]
runtime, model = max(phones, key=lambda pair: (pair[0],pair[1].endswith("iPhone-17-Pro"),pair[1]))
print(model, runtime)')
read -r model runtime <<< "$template"
udid=$(xcrun simctl create Offline "$model" "$runtime")
[[ -n $udid ]]
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$work/phone/Offline.app"
data=$(xcrun simctl get_app_container "$udid" "$phoneID" data)
[[ $data == /* && -d $data ]]
macRoot="$HOME/Library/Application Support/OfflineRun/pair"
phoneRoot="$data/Library/Application Support/OfflineRun/pair"
mkdir -p "${macRoot%/*}" "${phoneRoot%/*}"
mkdir "$macRoot"
ownedMacRoot=$macRoot
mkdir "$phoneRoot"

capture() {
    local target="$archive/$side.png" window
    if [[ $side == phone ]]; then
        xcrun simctl io "$udid" screenshot "$target" || return 1
    else
        window=$("$work/window" "$pid") || return 1
        screencapture -x -o -l "$window" "$target" || return 1
    fi
    test -s "$target"
}
fail() {
    echo "${archive:-pair}: $*" >&2
    exit 1
}

number=0
step() {
    [[ $# == 2 && ( $1 == mac || $1 == phone ) && $2 =~ ^[A-Za-z0-9_.-]+$ ]] || fail 'expected step mac|phone NAME'
    side=$1
    local name=$2 events deadline status=timeout
    if [[ $side == mac ]]; then folder=$macRoot; else folder=$phoneRoot; fi
    number=$((number + 1))
    printf -v archive 'output/%03d-%s-%s' "$number" "$side" "$name"
    echo "=== $archive ==="
    mkdir "$archive"
    events="$folder/events.txt"
    rm -f "$events" "$folder/cloud.json"
    rm -f "$folder/trace.json" "$folder/approve-mock"
    : > "$events"
    if (( number > 1 )); then
        [[ -f output/cloud.json && -s output/cloud.json && ! -L output/cloud.json ]] || fail 'missing prior cloud'
        cp output/cloud.json "$folder/cloud.json"
    fi

    if [[ $side == mac ]]; then
        "$macExe" -scenario pair -step "$name" &
        pid=$!
    else
        pid=$(xcrun simctl launch "$udid" "$phoneID" -scenario pair -step "$name")
        [[ -n $pid ]] || fail 'launch failed'
    fi
    deadline=$((SECONDS + 60))
    while (( SECONDS < deadline )); do
        [[ -f $events && ! -L $events ]] || fail 'missing events'
        if grep -Eq '^(FAIL|forbidden|refused)' "$events"; then status=failed; break; fi
        if [[ $name == merge* && ! -e $folder/approve-mock ]] && grep -qx alert.presented "$events"; then
            sleep .8
            capture || fail 'confirmation screenshot failed'
            mv "$archive/$side.png" "$archive/confirm.png"
            printf '%s' "approved3043-$side-$REOPEN_CASE" > "$folder/approve-mock"
        fi
        if grep -qx DONE "$events"; then status=done; break; fi
        if [[ $side == mac ]] && ! kill -0 "$pid" 2>/dev/null; then status=exited; break; fi
        sleep .2
    done
    if [[ $name == finalRe* || $name == merge* || ( -z ${REOPEN_CASE:-} && $name == final* ) ]]; then
        sleep .5
        capture || fail 'screenshot failed'
    fi
    stop_app || fail 'termination failed'
    save_evidence || fail 'could not archive step'
    cat "$archive/events.txt"
    [[ $status == done ]] || fail "$status"
    grep -qx DONE "$archive/events.txt" || fail 'missing DONE'
    if grep -Eq '^(FAIL|forbidden|refused)' "$archive/events.txt"; then fail 'failure recorded'; fi
    [[ -s $archive/cloud.json ]] || fail 'missing cloud after step'
    cp "$archive/cloud.json" output/cloud.json
    archive=
}

source SyncCore/Tools/AppLab/sequence.sh
(( number > 0 )) || fail 'empty sequence'
