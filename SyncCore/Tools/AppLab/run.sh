#!/usr/bin/env bash
# Disposable Builder only: runmacos --source . --command 'bash SyncCore/Tools/AppLab/run.sh mac' --output output
set -euo pipefail
cd "$(dirname "$0")/../../.."
umask 077
[[ $# == 1 && ( $1 == mac || $1 == phone ) ]] || { echo 'Usage: run.sh mac|phone' >&2; exit 2; }
side=$1
id=invalid.offline.$side
[[ $(uname -s) == Darwin && ${HOME:-} == /* ]]
command -v airbuild-cache >/dev/null || { echo 'Requires disposable runmacos Builder' >&2; exit 1; }
mkdir output
work=$(mktemp -d)
udid= pid=
stop_app() {
    if [[ -n $pid ]]; then
        if [[ $side == phone ]]; then
            xcrun simctl terminate "$udid" "$id"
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
cleanup() {
    stop_app || true
    if [[ -n $udid ]]; then xcrun simctl delete "$udid" || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
app="$work/Offline.app"
flags=(-swift-version 5 -parse-as-library -whole-module-optimization -D OFFLINE_APP)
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
    data=$HOME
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
if [[ $side == phone ]]; then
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
    xcrun simctl install "$udid" "$app"
    data=$(xcrun simctl get_app_container "$udid" "$id" data)
    [[ $data == /* && -d $data ]]
fi
root="$data/Library/Application Support/OfflineRun"
mkdir -p "$(dirname "$root")"
mkdir "$root"

capture() {
    local target="output/$scenario.png" window
    if [[ $side == phone ]]; then
        xcrun simctl io "$udid" screenshot "$target" || return 1
    else
        window=$("$work/window" "$pid") || return 1
        screencapture -x -o -l "$window" "$target" || return 1
    fi
    test -s "$target"
}
failed=0
for scenario in badContainer badGroup badOwner fresh auto live late local failUndo undo reopen; do
    echo "=== $side $scenario ==="
    folder="$root/$scenario"
    events="$folder/events.txt"
    log="output/$scenario.txt"
    if [[ $scenario == failUndo || $scenario == undo || $scenario == reopen ]]; then
        folder="$root/local"
        events="$folder/events.txt"
        [[ -d $folder && ! -L $folder ]]
        rm -f "$events" "$folder/start"
    else
        [[ ! -e $folder && ! -L $folder ]]
    fi
    : > "$log"
    if [[ $side == mac ]]; then
        "$exe" -scenario "$scenario" &
        pid=$!
    else
        pid=$(xcrun simctl launch "$udid" "$id" -scenario "$scenario")
    fi
    sent=no; cycle=no
    deadline=$((SECONDS + 60))
    while (( SECONDS < deadline )); do
        if [[ -f $events ]]; then
            case $(tail -n 1 "$events") in DONE|FAIL|FAIL\ *) break ;; esac
            if [[ $side == phone && $scenario == fresh && $cycle == no ]] && grep -qx WAIT_CYCLE "$events"; then
                xcrun simctl launch "$udid" com.apple.Preferences
                sleep 1
                xcrun simctl launch "$udid" "$id" -scenario fresh
                cycle=yes
            fi
            case $scenario in
                fresh|auto|live|late|local|failUndo|undo|reopen)
                    if [[ $sent == no ]] && grep -qx WAIT_START "$events"; then
                        touch "$folder/start"
                        sent=yes
                    fi ;;
            esac
        fi
        if [[ $side == mac ]] && ! kill -0 "$pid" 2>/dev/null; then break; fi
        sleep .2
    done
    case $scenario in
        fresh|badContainer|local|failUndo|reopen) sleep .5; capture || { echo "$scenario screenshot failed" >&2; failed=1; } ;;
    esac
    sleep .35
    stop_app
    if [[ -f $events ]]; then cp "$events" "$log"; fi
    cat "$log"
    if ! grep -qx DONE "$log" || grep -Eq "^(FAIL|forbidden|refused)" "$log"; then
        echo "$scenario failed or did not finish" >&2
        failed=1
    fi
    case $scenario in
        fresh|auto|live|late|local|failUndo|undo|reopen) if [[ $sent != yes ]]; then echo "$scenario missing WAIT_START" >&2; failed=1; fi ;;
    esac
done
exit "$failed"
