#!/usr/bin/env bash
# Run locally from the AirBuild worktree. Only the freshly extracted project is uploaded.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
out="${root%/.airbuild/worktree/*}/.airbuild/artifacts/cloud-direct"
zip="$out/PromptDock-Direct-Cloud-1.2.0-6.zip"
tmp=$(mktemp -d "$out/verify.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
python3 - "$zip" "$tmp" "$root" <<'PY'
from pathlib import Path
from zipfile import ZipFile
import hashlib, sys
archive, dest, root = map(Path, sys.argv[1:])
print('SHA256', hashlib.sha256(archive.read_bytes()).hexdigest(), archive)
with ZipFile(archive) as z:
    names = z.namelist()
    assert len(names) == len(set(n.casefold() for n in names))
    assert all(n.startswith('PromptDock Direct/') and '..' not in Path(n).parts for n in names)
    z.extractall(dest)
app = dest / 'PromptDock Direct'
assert 'NSApplication.shared.registerForRemoteNotifications()' in (app/'PromptDock/PromptDockApp.swift').read_text()
shared = sorted((root / 'Mobile').glob('Cloud*.swift'))
assert shared and {p.name for p in shared} == {p.name for p in (app/'Mobile').iterdir()}
for path in shared + [root/'PromptDock/Views/MainView.swift', root/'PromptDock/Views/SettingsView.swift']:
    assert path.read_bytes() == (app/path.relative_to(root)).read_bytes(), f'Stale source: {path}'
    print('Matched', path.relative_to(root))
PY
runmacos --source "$tmp/PromptDock Direct" --command "$(cat <<'REMOTE'
set -eo pipefail
xcodebuild -version
sw_vers
args=(-project PromptDock.xcodeproj -scheme 'PromptDock Direct' -destination 'generic/platform=macOS')
xcodebuild -list -project PromptDock.xcodeproj -json > project.json
for cfg in Debug Release; do
    xcodebuild -showBuildSettings "${args[@]}" -configuration "$cfg" -json > "$cfg.json"
done
python3 - <<'PY'
import json, plistlib
from pathlib import Path
project = json.load(open('project.json'))['project']
print(project)
assert project['targets'] == project['schemes'] == ['PromptDock Direct']
for config, env in [('Debug', 'Development'), ('Release', 'Production')]:
    target, = json.load(open(config + '.json'))
    settings = target['buildSettings']
    print(config)
    for k, v in dict(DEVELOPMENT_TEAM='DRTX2F64JT', CODE_SIGN_STYLE='Automatic',
                     CODE_SIGNING_ALLOWED='YES', CODE_SIGN_IDENTITY='Apple Development',
                     CODE_SIGN_ENTITLEMENTS='PromptDock/PromptDockCloud.entitlements',
                     ENABLE_APP_SANDBOX='YES', ENABLE_HARDENED_RUNTIME='YES',
                     PRODUCT_BUNDLE_IDENTIFIER='com.banghequ.PromptDock.Direct',
                     PRODUCT_NAME='PromptDock Direct', PROMPTDOCK_CLOUD_ENV=env, PROMPTDOCK_APS_ENV=env.lower(),
                     MARKETING_VERSION='1.2.0', CURRENT_PROJECT_VERSION='6').items():
        print(k, settings.get(k))
        assert settings.get(k) == v, k
    flags = settings['SWIFT_ACTIVE_COMPILATION_CONDITIONS'].split()
    print(flags)
    assert {'PROMPTDOCK_AD_HOC_TRIAL', 'PROMPTDOCK_CLOUD_DIRECT'} <= set(flags)
    ent = plistlib.loads(Path(settings['CODE_SIGN_ENTITLEMENTS']).read_bytes())
    assert ent == {
        'com.apple.developer.aps-environment': '$(PROMPTDOCK_APS_ENV)',
        'com.apple.security.app-sandbox': True,
        'com.apple.security.files.user-selected.read-write': True,
        'com.apple.security.network.client': True,
        'com.apple.developer.icloud-services': ['CloudKit'],
        'com.apple.developer.icloud-container-identifiers': ['iCloud.com.banghequ.PromptDock'],
        'com.apple.developer.icloud-container-environment': '$(PROMPTDOCK_CLOUD_ENV)',
    }
    print(ent)
PY
# The Builder forces arm64 by default; use the helper to exercise both Mac slices.
airbuild-xcode archive "${args[@]}" -configuration Release -archivePath "$PWD/Direct.xcarchive" \
    ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO -quiet
plutil -p Direct.xcarchive/Info.plist
python3 - <<'PY'
import plistlib, subprocess
from pathlib import Path
contents = Path('Direct.xcarchive/Products/Applications/PromptDock Direct.app/Contents')
info = plistlib.loads((contents/'Info.plist').read_bytes())
for k, v in dict(CFBundleName='PromptDock Direct', CFBundleDisplayName='PromptDock Direct',
                 CFBundleExecutable='PromptDock Direct', CFBundleIdentifier='com.banghequ.PromptDock.Direct',
                 CFBundleShortVersionString='1.2.0', CFBundleVersion='6', LSMinimumSystemVersion='14.0').items():
    print(k, info.get(k))
    assert info.get(k) == v, k
assert 'PromptDockAppGroupIdentifier' not in info and not (contents/'PlugIns').exists()
assert not list(contents.rglob('*.appex'))
exe = contents/'MacOS/PromptDock Direct'
slices = subprocess.check_output(['lipo', '-archs', str(exe)], text=True).split()
print('Architectures', slices)
assert sorted(slices) == ['arm64', 'x86_64']
binary = exe.read_bytes()
for marker in [b"CKSyncEngine", b"nextRecordZoneChangeBatch", b"fetchChanges", b"sendChanges", b"DailyRows", b"SixBridge", b"ProbeJournal", b"BackupTree"]: assert marker in binary, marker
for marker in [b"BackupRehearsal", b"PDMainLabV4", b"PDSixRowV1", b"PDBackupPairV5"]: assert marker not in binary, marker
assert b'com.banghequ.PromptDock.Direct.ai-api-key' in binary
assert b'iCloud.com.banghequ.PromptDock' in binary
print('Verified unsigned Cloud Direct archive. Signing and live iCloud access not tested.')
PY
REMOTE
)" 2>&1 | tee "$out/runmacos.log"
