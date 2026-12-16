# Sourced only from upgrade.sh in a disposable runmacos environment, after install in place.
[[ $mode == Legacy && $LIVE == 1 ]]
python3 "$lab/live.py" birth "$folder"
if [[ $actor == mac ]];then
    xcrun --sdk macosx swiftc -swift-version 5 "$lab/Input/Native.swift" -o "$work/native"
    rm -rf "$work/old/mac/Offline.app"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$work/new/mac/Offline.app" || true
fi
cp "$folder/cloud.json" "$out/live-start.json"
ditto -c -k --keepParent "$work/new/$actor/Offline.app" "$out/$actor.zip"
live_launch(){
    local name=$1
    side=$actor
    archive="$out/$name";mkdir "$archive"
    : > "$folder/events.txt"
    if [[ $actor == mac ]];then
        "$macExe" -scenario pair -step "$name" >"$archive/app.log" 2>&1 & pid=$!
    else
        launch=$(xcrun simctl launch --stdout="$PWD/$archive/app.log" --stderr="$PWD/$archive/app.err" "$udid" "$phoneID" -scenario pair -step "$name");pid=${launch##* }
    fi
    local deadline=$((SECONDS+35))
    until grep -qx DONE "$folder/events.txt";do
        if grep -q '^FAIL' "$folder/events.txt" || ((SECONDS>=deadline)) || ! kill -0 "$pid";then cat "$folder/events.txt";fail 'startup';fi
        sleep .2
    done
    grep -qx live.noTransfer "$folder/events.txt"
    cat "$folder/events.txt"
}
live_press(){
    cp "$folder"/disk-*.json "$archive/"
    cat > "$archive/script"
    if [[ $actor == mac && $archive == */liveCancel ]];then
        python3 - "$archive/script" <<'NAV'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);p.write_text(p.read_text().replace('shot preview','''shot preview
tap category
key end
key return
shot filtered
tap category
key home
key return
shot reset'''))
NAV
    fi
    local rc=0
    if [[ $actor == mac ]];then
        "$work/native" "$pid" "$archive/script" "$archive/ui" >"$archive/input.log" 2>&1 || rc=$?
    else
        bash "$lab/input.sh" "$actor" "$udid" "$pid" "$archive/script" "$archive/ui" >"$archive/input.log" 2>&1 || rc=$?
    fi
    cat "$folder/events.txt"
    if ((rc!=0));then tail -30 "$archive/input.log";fail "interaction $rc";fi
    if grep -Eq '^(FAIL|forbidden|pair.send|pair.receive|mock\.|audit.network)' "$folder/events.txt";then fail 'transport';fi
}
live_save(){
    grep -qx "$1" "$folder/events.txt" || fail "missing $1"
    if [[ $1 == live.cut || $1 == live.restoreCut ]];then kill -KILL "$pid";pid=;else stop_app;fi
    cp "$folder"/{cloud.json,events.txt,disk-*.json} "$archive/"
    for f in "$folder"/proof-*.json "$folder"/live-*.json; do if [[ -f $f ]];then cp "$f" "$archive/";fi;done
    if [[ -d $folder/live-vault ]];then ditto "$folder/live-vault" "$archive/vault";fi
    archive=
}
# First deny, then cancel after assigning a direction. No live transaction files should exist.
live_launch liveCancel
live_press <<'A'
tap settings
wait compare
shot settings
tap compare
tap deny
sleep 0.8
tap compare
tap allow
wait check.A
shot preview
tap check.A
tap check.C
tap directions
shot batch
tap keepLocal
sleep 0.8
tap summary
shot plan
tap cancel
sleep 1
A
live_save live.page.gate
[[ ! -e $folder/live-vault/journal.json ]];cmp "$folder/cloud.json" "$out/live-start.json"
touch "$folder/live-cut"
live_launch liveCut
live_press <<'A'
tap settings
tap compare
tap allow
tap check.A
tap check.C
tap directions
tap keepLocal
sleep 0.8
tap summary
tap execute
sleep 2
shot interrupted
A
live_save live.cut
rm "$folder/live-cut";touch "$folder/restore-cut"
live_launch liveReview
live_press <<'A'
tap settings
tap compare
tap allow
wait restorePreview
shot reconciled
tap restorePreview
tap restore.晨间计划
tap restoreNext
shot deletion
tap approve.晨间计划
tap execute
sleep 2
A
live_save live.restoreCut
rm "$folder/restore-cut"
live_launch liveDelete
live_press <<'A'
tap settings
tap compare
tap allow
wait resumeRestore
shot pending
tap resumeRestore
shot reconfirm
tap approve.晨间计划
tap execute
sleep 2
wait close
shot removed
A
live_save live.page.result
live_launch livePush
live_press <<'A'
tap settings
tap compare
tap allow
tap check.A
tap check.C
tap directions
tap keepLocal
sleep 0.8
tap summary
shot outbound
tap execute
sleep 3
wait again
shot pushed
A
live_save live.page.result
live_launch liveReopen
live_press <<'A'
background once
tap settings
tap compare
tap allow
wait cancelPreview
shot remaining
tap cancelPreview
sleep 0.7
A
live_save live.page.gate
live_launch liveFence
live_press <<'A'
tap settings
tap compare
wait deny
shot protected
tap deny
A
live_save live.request.blocked=true
xcrun simctl delete "$udid";udid=
rm -rf "$ownedMacRoot";ownedMacRoot=
