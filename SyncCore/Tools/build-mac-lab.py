#!/usr/bin/env python3
"""Assemble the unsigned arm64 Mac main-app lab; never sign or run it."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
MAC = ROOT / 'PromptDock'
OUT = ROOT / '.airbuild/MacMain7'
BUNDLE_ID = 'com.banghequ.PromptDock.SyncLab'
DISPLAY_NAME = 'PD 主应用测试'
MIN_OS = '14.0'
SERVICE = BUNDLE_ID + '.PDBackupPairV5.ai-api-key'


def run(*args):
    subprocess.run(['xcrun', '--sdk', 'macosx', *args], check=True)


def resources(contents):
    src = MAC / 'Resources'
    dest = contents / 'Resources'
    dest.mkdir(parents=True)
    partial = contents.parents[1] / 'assets.plist'
    run('actool', '--platform', 'macosx', '--target-device', 'mac',
        '--minimum-deployment-target', MIN_OS, '--app-icon', 'AppIcon',
        '--accent-color', 'AccentColor', '--output-partial-info-plist', partial,
        '--compile', dest, src / 'Assets.xcassets', src / 'AppIcon.icon')
    run('xcstringstool', 'compile', src / 'Localizable.xcstrings', '--output-directory', dest)
    shutil.copyfile(src / 'PrivacyInfo.xcprivacy', dest / 'PrivacyInfo.xcprivacy')
    info = plistlib.loads((MAC / 'Info.plist').read_bytes())
    info.pop('PromptDockAppGroupIdentifier', None)
    info.update(plistlib.loads(partial.read_bytes()))
    info.update(CFBundleDevelopmentRegion='en', CFBundleDisplayName=DISPLAY_NAME,
                CFBundleName=DISPLAY_NAME, CFBundleExecutable='Mac', CFBundleIdentifier=BUNDLE_ID,
                CFBundleShortVersionString='1.2.0', CFBundleVersion='7',
                LSMinimumSystemVersion=MIN_OS, PDMainLab='PDBackupPairV5')
    data = plistlib.dumps(info)
    if b'$(' in data:
        raise ValueError('Unresolved build setting in Info.plist')
    (contents / 'Info.plist').write_bytes(data)


def compile_app(stage, contents):
    shared = sorted((ROOT / 'Mobile').glob('Cloud*.swift'))
    if not shared:
        raise ValueError('Missing shared Cloud sources')
    sources = sorted(MAC.rglob('*.swift')) + shared
    ai = MAC / 'Services/AITemplateService.swift'
    text = ai.read_text()
    trial = 'com.promptdock.PromptDock.Trial.ai-api-key'
    if text.count(trial) != 1:
        raise ValueError('Expected one trial AI service')
    staged = stage / ai.name
    staged.write_text(text.replace(trial, SERVICE))
    sources[sources.index(ai)] = staged
    exe = contents / 'MacOS/Mac'
    exe.parent.mkdir()
    run('swiftc', '-parse-as-library', '-target', 'arm64-apple-macosx' + MIN_OS,
        '-module-name', 'PromptDock', '-D', 'PROMPTDOCK_AD_HOC_TRIAL',
        '-D', 'PROMPTDOCK_CLOUD_DIRECT', '-D', 'PD_MAIN_LAB', '-D', 'PD_BACKUP_PAIR', *sources,
        '-Xlinker', '-no_adhoc_codesign', '-o', exe)
    loads = subprocess.check_output(['xcrun', 'otool', '-l', exe])
    if b'LC_CODE_SIGNATURE' in loads or SERVICE.encode() not in exe.read_bytes():
        raise ValueError('Expected unsigned executable with isolated lab AI service')


def write_entitlements():
    # A sidecar only; unsigned executables cannot enforce sandbox permissions.
    entitlements = {
        'com.apple.security.app-sandbox': True,
        'com.apple.security.network.client': True,
        'com.apple.developer.aps-environment': 'development',
        'com.apple.developer.icloud-container-environment': 'Development',
        'com.apple.developer.icloud-container-identifiers': ['iCloud.com.banghequ.PromptDock'],
        'com.apple.developer.icloud-services': ['CloudKit'],
    }
    (OUT / 'Mac.entitlements').write_bytes(plistlib.dumps(entitlements))


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    target = OUT / 'Mac.app'
    if target.exists() or target.is_symlink():
        raise FileExistsError(target)
    with tempfile.TemporaryDirectory(dir=OUT) as temp:
        stage = Path(temp)
        app = stage / 'Mac.app'
        resources(app / 'Contents')
        compile_app(stage, app / 'Contents')
        write_entitlements()
        app.rename(target)
        print(target)


if __name__ == '__main__':
    main()
