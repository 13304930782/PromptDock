"""Build the unsigned Round device pair on a macOS runner, from the repo root."""

from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import tempfile


HERE = Path('SyncCore/LiveProbe/Round')
OUTPUT = Path('.airbuild/artifacts/Round')
SHARED = [
    HERE / 'RoundApp.swift',
    'Mobile/CloudSixApply.swift',
    'Mobile/CloudSixStore.swift',
    'Mobile/CloudSixBridge.swift',
    'Mobile/CloudMerge.swift',
    'Mobile/CloudLegacyProjection.swift',
    'Mobile/CloudPromptOutbox.swift',
    'Mobile/CloudPromptDelta.swift',
    'Mobile/CloudEditorCommit.swift',
    'PromptDock/Services/BackupService.swift',
    *sorted(Path('PromptDock/Models').glob('*.swift')),
    'PromptDock/Shared/PromptTemplate.swift',
    'PromptDock/Services/DataSafety.swift',
    'PromptDock/Shared/WidgetPromptSnapshot.swift',
]
MAC_ONLY = [
    'PromptDock/Services/CategoryImageProcessor.swift',
    'PromptDock/ViewModels/PromptViewModel.swift',
    'PromptDock/Services/PromptSearchService.swift',
]


def phone_image_limit(work):
    # BackupService needs only this constant, not the mobile organization UI.
    source = Path('Mobile/Organization.swift').read_text(encoding='utf-8')
    match = re.search(r'enum CategoryImageProcessor\s*\{\s*'
                      r'(static let maximumSourceByteCount = [0-9_* ]+)$', source, re.M)
    if not match:
        raise ValueError('Cannot extract CategoryImageProcessor.maximumSourceByteCount')
    path = work / 'CategoryImageProcessor.swift'
    path.write_text('enum CategoryImageProcessor {\n    ' + match[1] + '\n}\n')
    return path


def compile_slice(sdk, target, module, extra_sources, output):
    sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
    subprocess.run([
        'xcrun', 'swiftc', '-parse-as-library', '-module-name', module,
        '-D', 'DEBUG', '-D', 'PD_ROUND', '-D', 'PROMPTDOCK_CLOUD_DIRECT',
        '-sdk', sdk_path, '-target', target,
        # Apple silicon linkers otherwise add an ad hoc signature by default.
        '-Xlinker', '-no_adhoc_codesign',
        *SHARED, *extra_sources, '-o', output,
    ], check=True)


def bundle(name, identifier, run):
    phone = name == 'Phone'
    executable = 'Round' + name
    root = OUTPUT / (name + '.app')
    if not phone:
        root /= 'Contents'
    bin_dir = root if phone else root / 'MacOS'
    bin_dir.mkdir(parents=True)
    info = dict(
        CFBundleDisplayName='PD 开发验证', CFBundleName=executable,
        CFBundleExecutable=executable, CFBundleIdentifier=identifier,
        CFBundlePackageType='APPL', CFBundleVersion='1',
        CFBundleShortVersionString='1.0', CFBundleInfoDictionaryVersion='6.0',
        PDRun=run,
    )
    entitlements = {
        'com.apple.developer.icloud-container-identifiers': ['iCloud.com.banghequ.PromptDock'],
        'com.apple.developer.icloud-services': ['CloudKit'],
        'com.apple.developer.icloud-container-environment': 'Development',
    }
    if phone:
        entitlements['aps-environment'] = 'development'
        info.update(
            MinimumOSVersion='17.0', CFBundleSupportedPlatforms=['iPhoneOS'],
            LSRequiresIPhoneOS=True, UIDeviceFamily=[1],
            UIBackgroundModes=['remote-notification'], UILaunchScreen={},
            UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False},
            UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait'],
        )
    else:
        entitlements.update({
            'com.apple.developer.aps-environment': 'development',
            'com.apple.security.app-sandbox': True,
            'com.apple.security.network.client': True,
        })
        info.update(NSPrincipalClass='NSApplication', LSMinimumSystemVersion='14.0')
    (root / 'Info.plist').write_bytes(plistlib.dumps(info))
    (OUTPUT / (name + '.entitlements')).write_bytes(plistlib.dumps(entitlements))
    return bin_dir / executable


def main():
    # Never carry forward old profiles, signatures or a previous run identifier.
    if OUTPUT.exists():
        shutil.rmtree(OUTPUT)
    OUTPUT.mkdir(parents=True)
    shutil.copy2(HERE.parent / 'verify.py', OUTPUT)
    shutil.copy2(HERE / 'sign_verify.py', OUTPUT)
    shutil.copy2(HERE / "签名前请读.txt", OUTPUT)
    run = secrets.token_hex(16)
    phone = bundle('Phone', 'com.banghequ.PromptDock.SyncLab', run)
    mac = bundle('Mac', 'com.banghequ.PromptDock.Direct', run)
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        compile_slice('iphoneos', 'arm64-apple-ios17.0', phone.name,
                      [phone_image_limit(work)], phone)
        slices = []
        for arch in ('arm64', 'x86_64'):
            binary = work / (mac.name + '-' + arch)
            compile_slice('macosx', arch + '-apple-macosx14.0', mac.name, MAC_ONLY, binary)
            slices.append(binary)
        subprocess.run(['xcrun', 'lipo', '-create', *slices, '-output', mac], check=True)
    print('Unsigned Round pair:', OUTPUT)


if __name__ == '__main__':
    main()
