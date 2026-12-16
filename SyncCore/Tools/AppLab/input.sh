#!/usr/bin/env bash
# input.sh mac|phone UDID PID COMMANDS OUTPUT_DIR (UDID empty on Mac)
# Lines: tap ID | wait ID | shot NAME | sleep SECONDS
# Batch all commands for one PID together. A second Mac XCTest runner may
# no longer see the same live PID. Never retry or relaunch on failed input.
# Use a fresh output directory per batch. Each shot and the implicit finished
# capture produce NAME.png and NAME.txt; failure is reserved for diagnostics.
set -euo pipefail
umask 077
[[ $# == 5 && $(uname -s) == Darwin ]]
command -v airbuild-cache >/dev/null
actor=$1 udid=$2 pid=$3 commands=$4 out=$5
[[ $pid =~ ^[1-9][0-9]*$ ]]
kill -0 "$pid"
case $actor in
 mac) sdk=macosx; dest=platform=macOS,arch=arm64 ;;
 phone) sdk=iphoneos; [[ $udid =~ ^[A-Fa-f0-9-]{36}$ ]]; dest="platform=iOS Simulator,id=$udid"
   app=$(xcrun simctl get_app_container "$udid" invalid.offline.phone app)
   [[ $(ps -p "$pid" -o command=) == "$app/"* ]] || { ps -p "$pid"; echo "$app"; exit 1; } ;;
 *) exit 2;;
esac
src=$(dirname "$0")/Input
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Input.xcodeproj"
sed "s/PLATFORM_SDK/$sdk/g" "$src/Input.pbxproj" > "$work/Input.xcodeproj/project.pbxproj"
cp "$src/Input.swift" "$work/Input.swift"
python3 - "$commands" "$actor" "$pid" "$out" <<'PY' >> "$work/Input.swift"
import base64, pathlib, re, sys
_, file, actor, pid, out = sys.argv
text = pathlib.Path(file).read_text().strip()
if not text:
    sys.exit('Empty input script')
names = {'failure', 'finished'}
for line in text.splitlines():
    if not re.fullmatch(r'(?:(?:tap|wait) .+|background once|shot [\w.-]+|sleep [0-9]{1,2}(?:\.[0-9]+)?)', line):
        sys.exit(f'Invalid input: {line}')
    if line.startswith('shot '):
        name = line[5:]
        if name.casefold() in names:
            sys.exit(f'Repeated or reserved capture: {name}')
        names.add(name.casefold())
for name in names:
    for ext in ('txt', 'png'):
        path = pathlib.Path(out) / f'{name}.{ext}'
        if path.exists():
            sys.exit(f'Existing capture: {path}')
print('private let encoded = "'+base64.b64encode(text.encode()).decode()+'"')
print(f'private let bundle = "invalid.offline.{actor}"')
print(f'private let pid: Int32 = {pid}')
PY
result=$work/Input.xcresult
status=0
airbuild-xcode test -project "$work/Input.xcodeproj" -scheme Input -destination "$dest" \
    -parallel-testing-enabled NO -derivedDataPath "$work/build" -resultBundlePath "$result" -quiet || status=$?
kill -0 "$pid"
if (( status != 0 )); then xcrun xcresulttool get test-results summary --path "$result" >&2 || true; fi
xcrun xcresulttool export attachments --path "$result" --output-path "$work/export"
python3 - "$work/export" "$out" "$commands" "$status" <<'PY'
import json, re, sys
from pathlib import Path
src, dst, commands = map(Path, sys.argv[1:4])
saved = set()
for case in json.loads((src / 'manifest.json').read_text()):
    for item in case['attachments']:
        name = item['suggestedHumanReadableName']
        data = src / item['exportedFileName']
        match = re.fullmatch(r'input-([\w.-]+)_\d+_[0-9A-Fa-f-]+\.(png|txt)', name)
        if not match:
            if item['isAssociatedWithFailure'] and name.endswith('.txt'):
                print(data.read_text()[:1000], file=sys.stderr)
            continue
        base, ext = match.groups()
        file = f'{base}.{ext}'
        content = data.read_bytes()
        if not content or (ext == 'png' and not content.startswith(b'\x89PNG\r\n\x1a\n')):
            sys.exit(f'Invalid capture: {file}')
        with (dst / file).open('xb') as stream:
            stream.write(content)
        saved.add(file)
if sys.argv[4] == '0':
    for name in ['finished'] + re.findall(r'^shot (.+)$', commands.read_text(), re.M):
        for ext in ['png', 'txt']:
            if f'{name}.{ext}' not in saved:
                sys.exit(f'Missing capture: {name}.{ext}')
PY
exit "$status"
