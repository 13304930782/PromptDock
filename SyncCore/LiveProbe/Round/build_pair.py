"""Build the unsigned Round device pair on a macOS runner, from the repo root."""

from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


HERE = Path('SyncCore/LiveProbe/Round')
OUTPUT = Path('.airbuild/artifacts/NativePrompt3')
SHARED = [HERE / name for name in ('RoundApp.swift', 'DevelopmentGate.swift', 'SingleStore.swift',
                                    'SingleWire.swift', 'OnlineEngine.swift', 'NativeLibrary.swift')]
SHARED += [*sorted(Path('PromptDock/Models').glob('*.swift')), Path('Mobile/CloudEditorCommit.swift'),
           Path('PromptDock/Services/DataSafety.swift'), Path('PromptDock/Shared/PromptTemplate.swift'),
           Path('PromptDock/Shared/WidgetPromptSnapshot.swift')]
PHONE = ['Mobile/PromptEditor.swift', 'Mobile/LibraryRow.swift', 'Mobile/CloudInlinePromptText.swift']
MAC = ['PromptDock/ViewModels/PromptViewModel.swift', 'PromptDock/Services/PromptSearchService.swift',
       'PromptDock/Views/EditorView.swift', 'PromptDock/Views/PromptListView.swift',
       'PromptDock/Views/SearchHighlightedText.swift']


def compile_slice(sdk, target, module, output):
    sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
    subprocess.run([
        'xcrun', 'swiftc', '-parse-as-library', '-module-name', module,
        '-D', 'DEBUG', '-D', 'PD_ROUND',
        '-sdk', sdk_path, '-target', target,
        # Apple silicon linkers otherwise add an ad hoc signature by default.
        '-Xlinker', '-no_adhoc_codesign',
        *SHARED, *(PHONE if sdk == 'iphoneos' else MAC), '-o', output,
    ], check=True)


def bundle(name, identifier):
    phone = name == 'Phone'
    executable = 'Round' + name
    root = OUTPUT / (name + '.app')
    if not phone:
        root /= 'Contents'
    bin_dir = root if phone else root / 'MacOS'
    bin_dir.mkdir(parents=True)
    info = dict(
        CFBundleDisplayName='PD 独立资料库', CFBundleName=executable,
        CFBundleExecutable=executable, CFBundleIdentifier=identifier,
        CFBundlePackageType='APPL', CFBundleVersion='3',
        CFBundleShortVersionString='1.0', CFBundleInfoDictionaryVersion='6.0',
        PDOnlineZone='PDNativePromptV1',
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
    # Never remove or reuse an existing output, signed or unsigned.
    OUTPUT.mkdir(parents=True)
    shutil.copy2(HERE.parent / 'verify.py', OUTPUT)
    shutil.copy2(HERE / 'sign_verify.py', OUTPUT)
    shutil.copy2(HERE / "签名前请读.txt", OUTPUT)
    phone = bundle('Phone', 'com.banghequ.PromptDock.SyncLab')
    mac = bundle('Mac', 'com.banghequ.PromptDock.Direct')
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        compile_slice('iphoneos', 'arm64-apple-ios17.0', phone.name, phone)
        slices = []
        for arch in ('arm64', 'x86_64'):
            binary = work / (mac.name + '-' + arch)
            compile_slice('macosx', arch + '-apple-macosx14.0', mac.name, binary)
            slices.append(binary)
        subprocess.run(['xcrun', 'lipo', '-create', *slices, '-output', mac], check=True)
    print('Unsigned Round pair:', OUTPUT)


if __name__ == '__main__':
    main()
