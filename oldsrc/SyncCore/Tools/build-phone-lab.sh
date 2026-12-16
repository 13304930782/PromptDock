#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/.airbuild/PhoneMain7"
if [[ -e "$out/Phone.app" || -L "$out/Phone.app" ]]; then
    echo "Refusing to replace $out/Phone.app" >&2
    exit 1
fi
mkdir -p "$out"
cat > "$out/MainLab.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>PDMainLab</key><string>PDBackupPhoneV7</string></dict></plist>
PLIST
xcodebuild build -quiet -project PromptDockMobile.xcodeproj -scheme PromptDockMobile -configuration Release -destination generic/platform=iOS -derivedDataPath "$out/Derived" PRODUCT_BUNDLE_IDENTIFIER=com.banghequ.PromptDock.SyncLab SWIFT_ACTIVE_COMPILATION_CONDITIONS='PD_MAIN_LAB PD_BACKUP_PAIR PD_FRESH_PHONE_V7' INFOPLIST_FILE=.airbuild/PhoneMain7/MainLab.plist INFOPLIST_KEY_CFBundleDisplayName='PD 主应用测试' MARKETING_VERSION=1.2.0 CURRENT_PROJECT_VERSION=7 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO OTHER_LDFLAGS=-Wl,-no_adhoc_codesign
app="$out/Derived/Build/Products/Release-iphoneos/PromptDockMobile.app"
test -x "$app/PromptDockMobile"
if xcrun otool -l "$app/PromptDockMobile" | grep 'LC_CODE_SIGNATURE'; then exit 1; fi
python3 - "$out" "$app" <<'PY'
import sys,plistlib,shutil
from pathlib import Path
out,app=map(Path,sys.argv[1:]); info=plistlib.loads((app/'Info.plist').read_bytes());assert info['CFBundleVersion']=='7' and info['PDMainLab']=='PDBackupPhoneV7' and info['CFBundleIdentifier']=='com.banghequ.PromptDock.SyncLab'
target=out/'Phone.app'
shutil.copytree(app,target)
e=plistlib.loads(Path('MobileResources/Cloud.entitlements').read_bytes()); e['com.apple.developer.icloud-container-environment']='Development';e['aps-environment']='development';(out/'Phone.entitlements').write_bytes(plistlib.dumps(e));print('Verified Phone.app')
PY
