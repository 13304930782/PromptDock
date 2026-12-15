#!/bin/bash
cd "$(dirname "$0")" || exit 1
set -e
test -f Run.plist || { echo "请回到原有 Mac 编译目录，不新建轮次"; exit 1; }
test -f PDProbe.xcodeproj/project.pbxproj
test -f verify_xml.py
xcodebuild -project PDProbe.xcodeproj -scheme PDProbe -configuration Debug -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$PWD/out/Phone" -allowProvisioningUpdates ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='Apple Development' PROVISIONING_PROFILE_SPECIFIER='PromptDock iOS Development Probe 20261214' build > Phone.log 2>&1
python3 - <<'PY'
from pathlib import Path
import verify_xml as verify
try:
    verify.verify(Path('out/Phone/Build/Products/Debug-iphoneos/PDProbe.app'),verify.PHONE_ID)
except verify.Rejected as error:
    raise SystemExit('iPhone 检查失败：'+str(error))
except Exception:
    raise SystemExit('iPhone 检查工具或输入异常')
print('iPhone 开发签名和权限检查通过；未安装、未启动。')
PY
