#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
python3 prepare.py
for platform in Mac Phone; do
  if [ "$platform" = Mac ]; then destination='platform=macOS'; sdk=macosx; arch=$(uname -m); else destination='generic/platform=iOS'; sdk=iphoneos; arch=arm64; fi
  echo "开始编译 $platform 开发版"
  if ! xcodebuild -project PDProbe.xcodeproj -scheme PDProbe -configuration Debug -sdk "$sdk" -destination "$destination" -derivedDataPath "$PWD/out/$platform" -allowProvisioningUpdates ARCHS="$arch" ONLY_ACTIVE_ARCH=YES build > "$platform.log" 2>&1; then
    echo "$platform 编译或开发签名失败，请在本机检查 $platform.log，勿发送完整日志。"; exit 1
  fi
done
python3 verify.py out/Phone/Build/Products/Debug-iphoneos/PDProbe.app out/Mac/Build/Products/Debug/PDProbe.app
