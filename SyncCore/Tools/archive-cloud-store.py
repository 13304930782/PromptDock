#!/usr/bin/env python3
"""Stage an independent native Mac Store candidate; save source and unsigned archive.

Run `python3 SyncCore/Tools/archive-cloud-store.py` from the AirBuild worktree.
Requires the same pinned local project as generate-cloud-direct.py. No ASC or signing.
"""
import hashlib
import plistlib
import runpy
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path
from zipfile import ZipFile

# Import staging helpers only: never call Direct's main or write to its output.
direct = runpy.run_path(str(Path(__file__).with_name('generate-cloud-direct.py')))
require = direct['require']
BUNDLE = 'com.banghequ.PromptDock'


def stage(dest):
    phone = (direct['ROOT'] / 'PromptDockMobile.xcodeproj/project.pbxproj').read_text()
    require(phone.count(f'PRODUCT_BUNDLE_IDENTIFIER = {BUNDLE};') == 2, 'Check iPhone bundle ID')
    base = direct['BASE']
    require(hashlib.sha256(direct['read'](base)).hexdigest() == direct['BASE_SHA'], 'Wrong #1373 ZIP')
    with ZipFile(base) as archive:
        archive.extractall(dest)
    app = dest / 'PromptDock Direct'
    direct['stage'](app)
    project = app / 'PromptDock.xcodeproj'
    scheme = project / 'xcshareddata/xcschemes/PromptDock Direct.xcscheme'
    # Retain the daily sync flag and private sandbox store (no widget/App Group).
    for path, old, new in [
        (project / 'project.pbxproj', BUNDLE + '.Direct', BUNDLE),
        (project / 'project.pbxproj', 'PromptDock Direct', 'PromptDock'),
        (scheme, 'PromptDock Direct', 'PromptDock'),
        (app / 'PromptDock/Services/AITemplateService.swift', BUNDLE + '.Direct.ai-api-key', BUNDLE + '.ai-api-key'),
        (app / 'PromptDock/PromptDockApp.swift', 'return "PromptDock Trial"', 'return "PromptDock"'),
    ]:
        source = path.read_text()
        require(old in source, f'Expected {old} in {path}')
        path.write_text(source.replace(old, new))
    scheme.rename(scheme.with_name('PromptDock.xcscheme'))
    return app.rename(dest / 'PromptDock Store')


REMOTE = r'''set -eo pipefail
xcodebuild -version
args=(-project PromptDock.xcodeproj -scheme PromptDock -configuration Release -destination generic/platform=macOS CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO ONLY_ACTIVE_ARCH=NO ARCHS='arm64 x86_64')
xcodebuild -showBuildSettings "${args[@]}" -json > settings.json
python3 - <<'PYTHON'
import json, plistlib
from pathlib import Path
target, = json.loads(Path('settings.json').read_text())
s = target['buildSettings']
for key, value in dict(CONFIGURATION='Release', PLATFORM_NAME='macosx', PRODUCT_NAME='PromptDock',
        PRODUCT_BUNDLE_IDENTIFIER='com.banghequ.PromptDock', DEVELOPMENT_TEAM='DRTX2F64JT',
        ENABLE_APP_SANDBOX='YES', ENABLE_HARDENED_RUNTIME='YES', CODE_SIGNING_ALLOWED='NO',
        CODE_SIGN_ENTITLEMENTS='PromptDock/PromptDockCloud.entitlements',
        PROMPTDOCK_CLOUD_ENV='Production', PROMPTDOCK_APS_ENV='production').items():
    assert s.get(key) == value, (key, s.get(key))
flags = s['SWIFT_ACTIVE_COMPILATION_CONDITIONS'].split()
assert sorted(flags) == ['PROMPTDOCK_AD_HOC_TRIAL', 'PROMPTDOCK_CLOUD_DIRECT'], flags
ent = plistlib.loads(Path(s['CODE_SIGN_ENTITLEMENTS']).read_bytes())
assert ent == {
    'com.apple.security.app-sandbox': True,
    'com.apple.security.files.user-selected.read-write': True,
    'com.apple.security.network.client': True,
    'com.apple.developer.aps-environment': '$(PROMPTDOCK_APS_ENV)',
    'com.apple.developer.icloud-services': ['CloudKit'],
    'com.apple.developer.icloud-container-identifiers': ['iCloud.com.banghequ.PromptDock'],
    'com.apple.developer.icloud-container-environment': '$(PROMPTDOCK_CLOUD_ENV)',
}, ent
assert 'static let shared = LibrarySync(daily: true)' in Path('Mobile/CloudCoordinator.swift').read_text()
# Swift may encode short literals inline rather than as contiguous Mach-O strings.
assert 'type = "PDDailyRowV1"' in Path('Mobile/CloudSixBridge.swift').read_text()
print('Release settings and requested entitlements verified:', flags, ent)
PYTHON
airbuild-xcode archive "${args[@]}" -archivePath "$PWD/Store.xcarchive" -quiet
python3 - <<'PYTHON'
import plistlib, subprocess
from pathlib import Path
archive = Path('Store.xcarchive')
app, = (archive/'Products/Applications').glob('*.app')
assert app.name == 'PromptDock.app'
contents = app/'Contents'
info = plistlib.loads((contents/'Info.plist').read_bytes())
for key, value in dict(CFBundleIdentifier='com.banghequ.PromptDock', CFBundleExecutable='PromptDock',
        CFBundleDisplayName='PromptDock', CFBundleSupportedPlatforms=['MacOSX'],
        CFBundleVersion='6', CFBundleShortVersionString='1.2.0', LSMinimumSystemVersion='14.0').items():
    assert info.get(key) == value, (key, info.get(key))
assert 'PromptDockAppGroupIdentifier' not in info and not list(app.rglob('*.appex'))
assert not (contents/'embedded.provisionprofile').exists() and not (contents/'_CodeSignature').exists()
exe = contents/'MacOS/PromptDock'
slices = subprocess.check_output(['lipo','-archs',exe], text=True).split()
assert sorted(slices) == ['arm64','x86_64'], slices
for arch in slices:
    subprocess.run(['lipo',exe,'-thin',arch,'-output',arch],check=True)
    data = Path(arch).read_bytes()
    for marker in [b'CKSyncEngineDelegate', b'nextRecordZoneChangeBatch', b'fetchChanges', b'sendChanges',
                   b'ProbeJournal', b'BackupTree', b'DailyRows', b'SixBridge',
                   b'iCloud.com.banghequ.PromptDock', b'com.banghequ.PromptDock.ai-api-key']:
        assert marker in data, (arch, marker)
    for marker in [b'PDBackupPairV5', b'PDMainLabV4', b'BackupRehearsal', b'PDSixRowV1',
                   b'PD-Offline-Six-Samples-v1', b'com.banghequ.PromptDock.SyncLab', b'com.banghequ.PromptDock.Direct']:
        assert marker not in data, (arch, marker)
print('Verified unsigned native Mac archive:', info['CFBundleIdentifier'], slices)
PYTHON
ditto -c -k --keepParent Store.xcarchive Store.xcarchive.zip
'''


def verify_metadata(path):
    with ZipFile(path) as archive:
        info = plistlib.loads(archive.read('Store.xcarchive/Info.plist'))
    props = info['ApplicationProperties']
    require(props['CFBundleIdentifier'] == BUNDLE, 'Wrong archived app ID')
    print(f"Expected project team DRTX2F64JT; archive Team={props.get('Team')!r}, "
          f"SigningIdentity={props.get('SigningIdentity')!r}")
    require(not props.get('Team') and not props.get('SigningIdentity'), 'Expected unsigned metadata')
    print('Not distribution-ready: re-archive with team signing and a matching Mac profile.')


if __name__ == '__main__':
    out = direct['ARTIFACTS'] / 'cloud-store'
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        app = stage(Path(tmp))
        name = 'Store.xcarchive.zip'
        source = shutil.make_archive(str(Path(tmp) / 'Store-source'), 'zip', tmp, app.name)
        command = ['runmacos', '--source', '.', '--output', name, '--command', REMOTE]
        artifact = None
        with subprocess.Popen(command, cwd=app, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
            for line in proc.stdout:
                print(line, end='', flush=True)
                if line.strip().startswith('Artifact: '):
                    artifact = line.split('Artifact: ', 1)[1].strip()
        require(proc.returncode == 0 and artifact, 'Mac Store archive or verification failed')
        with tarfile.open(artifact) as result, (app / name).open('wb') as output:
            shutil.copyfileobj(result.extractfile('command-output/' + name), output)
        verify_metadata(app / name)
        Path(source).replace(out / 'Store-source.zip')
        (app / name).replace(out / name)
        print('Unsigned only; no provisioning, runtime sandbox or CloudKit access verified:', out / name)
