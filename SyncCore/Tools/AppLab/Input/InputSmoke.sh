# Disposable smoke test only. From AppLab: runmacos --source . --command 'bash Input/InputSmoke.sh mac'
# The prototype is never part of either app or the input driver.
set -euo pipefail
command -v airbuild-cache >/dev/null
[[ $# == 1 && ( $1 == mac || $1 == phone ) ]]
actor=$1
work=$(mktemp -d)
app=$work/Offline.app
id=invalid.offline.$actor
cat > "$work/Probe.swift" <<'SWIFT'
import SwiftUI
@main struct Probe: App {
 @State var n = 0
 var body: some Scene { WindowGroup { Button("Tap \(n)") { n += 1 }.accessibilityIdentifier("btn\(n)").padding(60) } }
}
SWIFT
udid=
if [[ $actor == phone ]]; then
  udid=$(xcrun simctl create InputProbe com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro)
  trap 'xcrun simctl delete "$udid"' EXIT
  xcrun simctl bootstatus "$udid" -b > /dev/null & boot=$!
  exe=$app/Offline; plist=$app/Info.plist; sdk=iphonesimulator; target=arm64-apple-ios17.0-simulator
else
  exe=$app/Contents/MacOS/Offline; plist=$app/Contents/Info.plist; sdk=macosx; target=arm64-apple-macosx14.0
fi
mkdir -p "$(dirname "$exe")"
python3 - "$plist" "$id" "$actor" <<'PY'
import plistlib,sys
_,path,id,actor=sys.argv
i=dict(CFBundleIdentifier=id,CFBundleName='Offline',CFBundleExecutable='Offline',CFBundlePackageType='APPL',CFBundleVersion='1',CFBundleShortVersionString='1.0')
if actor=='phone': i.update(MinimumOSVersion='17.0',UIDeviceFamily=[1],UILaunchScreen={},CFBundleSupportedPlatforms=['iPhoneSimulator'],LSRequiresIPhoneOS=True)
else: i.update(LSMinimumSystemVersion='14.0',NSPrincipalClass='NSApplication')
plistlib.dump(i,open(path,'wb'))
PY
xcrun --sdk "$sdk" swiftc -parse-as-library -target "$target" "$work/Probe.swift" -o "$exe"
codesign -fs - "$app"
if [[ $actor == phone ]]; then
 wait "$boot"; xcrun simctl install "$udid" "$app"; launch=$(xcrun simctl launch "$udid" "$id"); pid=${launch##* }
else
 "$exe" & pid=$!
fi
printf 'shot before\ntap btn0\ntap btn1\nwait btn2\nshot after\n' > "$work/script"
bash input.sh "$actor" "$udid" "$pid" "$work/script" out
ls -l out; kill -0 "$pid"; grep btn2 out/after.txt
