#!/usr/bin/env bash
# Disposable Builder only: runmacos --source . --command 'bash SyncCore/Tools/AppLab/upgrade.sh mac' --output output
set -euo pipefail
cd "$(dirname "$0")/../../.."
umask 077
[[ $# -ge 1 && $# -le 2 && ( $1 == mac || $1 == phone ) ]] || { echo 'Usage: upgrade.sh mac|phone [Control|Legacy|Edit]' >&2; exit 2; }
actor=$1
cases=(Control Legacy Edit)
if [[ $# == 2 ]]; then
    [[ $2 == Control || $2 == Legacy || $2 == Edit ]] || exit 2
    cases=("$2")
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
    for file in "$folder"/{events.txt,cloud.json,trace.json,probe-*,PrivateSync-v1.json}; do
        file=${file##*/}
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

lab=SyncCore/Tools/AppLab
# Prepare oldsrc locally: git archive --prefix=oldsrc/ 8af6159 Mobile PromptDock SyncCore | tar xf -
python3 "$lab/upgrade.py" prepare "$work"
if [[ ${LIVE:-0} == 1 ]]; then python3 "$lab/live.py" seed "$work";fi

build() {
    local side=$1 id=invalid.offline.$1 app="$work/$2/$1/Offline.app"
    pushd "$work/$2" >/dev/null
    local flags sources sdk plist exe file
    flags=(-swift-version 5 -parse-as-library -whole-module-optimization -D OFFLINE_APP -D PAIR_LAB)
    flags+=(-D REOPEN_LAB)
    if [[ $2 == new ]]; then flags+=(-D REVIEW_LAB); fi
    sources=(SyncCore/Tools/Offline/Boundary.swift)
    for file in SyncCore/Tools/AppLab/*.swift; do
        [[ ${file##*/} == Review*.swift ]] || sources+=("$file")
    done
    if [[ ${LIVE:-0} == 1 && $2 == new ]]; then
        flags+=(-D REVIEW_PANEL -D REVIEW_LIVE)
        sources+=(SyncCore/Tools/AppLab/Review{Model,Pages,List,Data,Plan,Vault}.swift)
    fi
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
    python3 - "$plist" "$id" "$side" "$2" <<'PY'
import plistlib, sys
_, path, identifier, side, generation = sys.argv
info = dict(CFBundleIdentifier=identifier, CFBundleName='Offline', CFBundleExecutable='Offline',
            CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0')
if generation == 'new': info.update(CFBundleVersion='2', CFBundleShortVersionString='2.0')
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
    shasum -a 256 "$exe" >> "$root/output/binaries.txt"
    popd >/dev/null
}
root=$PWD
if [[ ${COMPILE:-0} == 1 ]];then build "$actor" new;exit;fi
build mac old
build phone old
build "$actor" new

# Use an available device only as a template. Never install into an existing simulator.
template=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [(runtime, d["deviceTypeIdentifier"]) for runtime, devices in json.load(sys.stdin)["devices"].items()
      if ".iOS-" in runtime for d in devices if ".iPhone-" in d.get("deviceTypeIdentifier", "") and "duo" not in d["name"].lower() and "fold" not in d["name"].lower()]
runtime, model = max(phones, key=lambda pair: (pair[0],pair[1].endswith("iPhone-17-Pro"),pair[1]))
print(model, runtime)')
read -r model runtime <<< "$template"
fail() {
    echo "${archive:-pair}: $*" >&2
    exit 1
}

step() {
    [[ $# == 2 && ( $1 == mac || $1 == phone ) && $2 =~ ^[A-Za-z0-9_.-]+$ ]] || fail 'expected step mac|phone NAME'
    side=$1
    local name=$2 events deadline status=timeout
    if [[ $side == mac ]]; then folder=$macRoot; else folder=$phoneRoot; fi
    number=$((number + 1))
    printf -v archive '%s/%03d-%s-%s' "$out" "$number" "$side" "$name"
    echo "=== $archive ==="
    mkdir "$archive"
    events="$folder/events.txt"
    rm -f "$events" "$folder/cloud.json"
    rm -f "$folder/trace.json" "$folder"/probe-*
    : > "$events"
    if (( number > 1 )); then
        [[ -f "$out/cloud.json" && -s "$out/cloud.json" && ! -L "$out/cloud.json" ]] || fail 'missing prior cloud'
        cp "$out/cloud.json" "$folder/cloud.json"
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
        if grep -qx DONE "$events"; then status=done; break; fi
        if [[ $side == mac ]] && ! kill -0 "$pid" 2>/dev/null; then status=exited; break; fi
        sleep .2
    done
    stop_app || fail 'termination failed'
    save_evidence || fail 'could not archive step'
    cat "$archive/events.txt"
    [[ $status == done ]] || fail "$status"
    grep -qx DONE "$archive/events.txt" || fail 'missing DONE'
    if grep -Eq '^(FAIL|forbidden|refused)' "$archive/events.txt"; then fail 'failure recorded'; fi
    [[ -s $archive/cloud.json ]] || fail 'missing cloud after step'
    if (( number <= 16 )); then
        cp "$archive/cloud.json" "$out/cloud.json"
    else
        cmp "$archive/cloud.json" "$out/cloud.json" || fail 'mock cloud changed'
        if grep -Eq '^(pair.send|pair.receive|mock\.|confirmed\.|audit.network)' "$events"; then fail 'unexpected transfer'; fi
    fi
    archive=
}

inspect_disk() {
    python3 - "$data/Library/Preferences/invalid.offline.phone.pair.plist" "$out/prefs-$1.txt" <<'PY2'
import sys,plistlib,pathlib
p=pathlib.Path(sys.argv[1]); flag=plistlib.loads(p.read_bytes()).get('cloudSync.optIn.v1') if p.exists() else 'absent'
print(sys.argv[2],flag); pathlib.Path(sys.argv[2]).write_text(str(flag))
PY2
}
run_case() {
    echo "=== $actor $mode ==="
    number=0
    macExe="$work/old/mac/Offline.app/Contents/MacOS/Offline"
    udid=$(xcrun simctl create Offline "$model" "$runtime")
    [[ -n $udid ]]
    xcrun simctl bootstatus "$udid" -b
    xcrun simctl install "$udid" "$work/old/phone/Offline.app"
    data=$(xcrun simctl get_app_container "$udid" "$phoneID" data)
    [[ $data == /* && -d $data ]]
    macRoot="$HOME/Library/Application Support/OfflineRun/pair"
    phoneRoot="$data/Library/Application Support/OfflineRun/pair"
    mkdir -p "${macRoot%/*}" "${phoneRoot%/*}"
    mkdir "$macRoot"
    ownedMacRoot=$macRoot
    mkdir "$phoneRoot"
    step "$actor" seed
    step "$actor" first
    step "$peer" join
    step "$actor" respond
    step "$peer" confirm
    step "$actor" offlineRestore
    step "$peer" changes
    step "$actor" offlineUndo
    step "$actor" reconnect
    step "$peer" lost
    step "$actor" readLost
    step "$peer" retry
    step "$actor" finalActor
    step "$peer" finalPeer
    step "$actor" disable
    step "$peer" whileOff
    step "$actor" "$mode"
    cp "$folder/isolated-$actor/instance" "$out/instance"
    cp "$folder/isolated-$actor/identity" "$out/identity"
    if [[ $actor == phone ]]; then
        inspect_disk before
        if [[ ${REQUIRE_SAVED:-0} == 1 ]]; then
            # Observe the original preference file only. Never force a value or
            # infer a restore from time. Stop if the expected setup isn't durable.
            python3 - "$data/Library/Preferences/invalid.offline.phone.pair.plist" <<'PY2'
import sys,plistlib,pathlib,time
p=pathlib.Path(sys.argv[1]); deadline=time.monotonic()+45
while time.monotonic()<deadline:
    if p.exists() and plistlib.loads(p.read_bytes()).get('cloudSync.optIn.v1') is False: break
    time.sleep(.25)
else: raise RuntimeError('disabled preference was not persisted; installation stopped')
PY2
            inspect_disk durable
        fi
        if [[ ${COLD:-1} == 1 ]]; then
            xcrun simctl shutdown "$udid"
            inspect_disk shutdown
            xcrun simctl bootstatus "$udid" -b
            inspect_disk boot
        fi
        # Update the installed app. Never uninstall or reconstruct the store.
        xcrun simctl install "$udid" "$work/new/phone/Offline.app"
        data=$(xcrun simctl get_app_container "$udid" "$phoneID" data)
        [[ $data == /* && -d $data ]]
        phoneRoot="$data/Library/Application Support/OfflineRun/pair"
        folder=$phoneRoot
        inspect_disk installed
    else
        macExe="$work/new/mac/Offline.app/Contents/MacOS/Offline"
    fi
    cmp "$out/instance" "$folder/isolated-$actor/instance"
    cmp "$out/identity" "$folder/isolated-$actor/identity"
    if [[ ${LIVE:-0} == 1 ]]; then
        source "$lab/live.sh"
        return
    fi
    step "$actor" probe
    [[ ! -e $folder/isolated-$actor/sync-off.v1 ]] || fail 'unexpected startup write'
    step "$actor" veto
    cmp "$out/instance" "$folder/isolated-$actor/sync-off.v1"
    step "$actor" relaunch
    cp "$folder/isolated-$actor/sync-off.v1" "$out/veto"
    cmp "$out/instance" "$out/veto"
    python3 "$lab/upgrade.py" summarize "$out" "$mode"
    xcrun simctl delete "$udid"
    udid=
    rm -rf "$ownedMacRoot"
    ownedMacRoot=
    defaults delete invalid.offline.mac.pair
}
for mode in "${cases[@]}"; do
    out=output/$mode
    mkdir "$out"
    run_case
done
