#!/usr/bin/env bash
# runmacos --source . --command 'bash SyncCore/Tools/AppLab/review.sh mac' --output output
set -euo pipefail
cd "$(dirname "$0")/../../.."
umask 077
[[ $# == 1 && ( $1 == mac || $1 == phone ) ]] || { echo 'Usage: review.sh mac|phone' >&2; exit 2; }
[[ $(uname -s) == Darwin && ${HOME:-} == /* ]]
command -v airbuild-cache >/dev/null || { echo 'Requires disposable runmacos Builder' >&2; exit 1; }
actor=$1
id=invalid.offline.review.$actor
lab=SyncCore/Tools/AppLab
mkdir output
work=$(mktemp -d)
app=$work/Review.app
udid= pid= root=

stop_app() {
    local i
    [[ -n $pid ]] || return 0
    if [[ $actor == phone ]]; then
        xcrun simctl terminate "$udid" "$id" || ! kill -0 "$pid" 2>/dev/null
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
}
cleanup() {
    local status=$?
    set +e
    stop_app
    if [[ -n $root ]]; then
        ditto "$root" output/Review3068 || status=1
        if (( status != 0 )); then cat "$root/events.txt" >&2; fi
    fi
    if [[ -n $udid ]]; then xcrun simctl delete "$udid"; fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

if [[ $actor == mac ]]; then
    sdk=macosx
    target=$(uname -m)-apple-macosx14.0
    plist=$app/Contents/Info.plist
    exe=$app/Contents/MacOS/Review
    resources=$app/Contents/Resources
    # Separate capture helper, never linked into the mock. Prefer the app's own
    # frame; only try Accessibility resizing when the window isn't already sized.
    cat > "$work/window.swift" <<'SWIFT'
import AppKit
import ApplicationServices
let pid = pid_t(CommandLine.arguments[1])!
guard let app = NSRunningApplication(processIdentifier: pid) else { exit(1) }
var size = CGSize(width: 1050, height: 740)
for _ in 0..<30 {
    if !app.isActive { app.activate(options: [.activateIgnoringOtherApps]) }
    Thread.sleep(forTimeInterval: 0.1)
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in windows where w[kCGWindowOwnerPID as String] as? Int == Int(pid) && w[kCGWindowLayer as String] as? Int == 0 {
        guard let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
              bounds["Width"] == size.width, bounds["Height"] == size.height,
              let id = w[kCGWindowNumber as String] as? Int, id > 0 else { continue }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            print(id); exit(0)
        }
    }
    var main: CFTypeRef?
    if AXIsProcessTrusted(), AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXMainWindowAttribute as CFString, &main) == .success,
       let main, let value = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(main as! AXUIElement, kAXSizeAttribute as CFString, value)
    }
}
fputs("No frontmost 1050x740 Review window\n", stderr)
exit(1)
SWIFT
    xcrun --sdk macosx swiftc -swift-version 5 "$work/window.swift" -o "$work/window"
else
    sdk=iphonesimulator
    target=$(uname -m)-apple-ios17.0-simulator
    plist=$app/Info.plist
    exe=$app/Review
    resources=$app
fi
mkdir -p "$(dirname "$exe")" "$resources"
cp "$lab"/Examples/*.json "$resources/"
python3 - "$plist" "$id" "$actor" <<'PY'
import plistlib, sys
_, path, identifier, actor = sys.argv
info = dict(CFBundleIdentifier=identifier, CFBundleName='Review', CFBundleExecutable='Review',
            CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0')
if actor == 'phone':
    info.update(MinimumOSVersion='17.0', UIDeviceFamily=[1], UILaunchScreen={},
                CFBundleSupportedPlatforms=['iPhoneSimulator'], LSRequiresIPhoneOS=True)
else:
    info.update(LSMinimumSystemVersion='14.0', NSPrincipalClass='NSApplication')
with open(path, 'xb') as stream: plistlib.dump(info, stream)
PY
xcrun --sdk "$sdk" swiftc -target "$target" -swift-version 5 -whole-module-optimization -parse-as-library -D REVIEW_PANEL \
    "$lab"/Review*.swift -o "$exe" 2>&1 | tee output/build.log
codesign --force --sign - --timestamp=none "$app"
codesign --verify "$app"
codesign -d --entitlements :- "$app" > "$work/entitlements"
[[ ! -s $work/entitlements ]]

data=$HOME
if [[ $actor == phone ]]; then
    template=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [(runtime, d["deviceTypeIdentifier"]) for runtime, devices in json.load(sys.stdin)["devices"].items()
          if ".iOS-" in runtime for d in devices if ".iPhone-" in d.get("deviceTypeIdentifier", "")
          and not any(word in d["name"].lower() for word in ("duo", "fold"))]
runtime, model = max(phones, key=lambda p: (p[0], p[1].endswith("iPhone-17-Pro"), p[1]))
print(model, runtime)')
    read -r model runtime <<< "$template"
    udid=$(xcrun simctl create Review3068 "$model" "$runtime")
    [[ -n $udid ]]
    xcrun simctl bootstatus "$udid" -b
    xcrun simctl install "$udid" "$app"
    data=$(xcrun simctl get_app_container "$udid" "$id" data)
    [[ $data == /* && -d $data ]]
fi
support="$data/Library/Application Support"
mkdir -p "$support"
mkdir "$support/Review3068"
root=$support/Review3068
events=$root/events.txt

capture() {
    local name=$1 target=output/$1.png window
    [[ ! -e $target ]] || { echo "Duplicate shot: $name" >&2; exit 1; }
    if [[ $actor == mac ]]; then
        window=$("$work/window" "$pid")
        sleep .8
        screencapture -x -o -l "$window" "$target"
    else
        sleep .8
        xcrun simctl io "$udid" screenshot "$target"
    fi
    test -s "$target"
    touch "$root/$name.ok"
}

exercise() {
    local phase=$1 launch deadline line count=0 seen=0
    : > "$events"
    if [[ $actor == mac ]]; then
        "$exe" -exercise "$phase" > "output/$phase.log" 2>&1 &
        pid=$!
    else
        launch=$(xcrun simctl launch --stdout="$PWD/output/$phase.log" --stderr="$PWD/output/$phase.err" \
            "$udid" "$id" -exercise "$phase")
        pid=${launch##* }
        [[ $pid =~ ^[0-9]+$ ]]
    fi
    deadline=$((SECONDS + 90))
    while (( SECONDS < deadline )); do
        count=0
        while IFS= read -r line; do
            count=$((count + 1))
            (( count > seen )) || continue
            seen=$count
            echo "$phase: $line"
            case $line in
                shot.cancel|shot.list|shot.detail|shot.summary|shot.partial|shot.reopened|shot.restore|shot.result)
                    capture "${line#shot.}" ;;
                DONE)
                    stop_app
                    cp "$events" "output/$phase.events.txt"
                    return 0 ;;
                FAIL|FAIL\ *|shot.*) exit 1 ;;
            esac
        done < "$events"
        kill -0 "$pid" 2>/dev/null || { echo "$phase: exited before DONE" >&2; exit 1; }
        sleep .15
    done
    echo "$phase: timed out" >&2
    exit 1
}
exercise first
exercise second
ditto -c -k --keepParent "$app" "output/Review-$actor.zip"
