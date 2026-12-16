#!/usr/bin/env python3
"""Export the current Mac + shared Cloud sources using the pinned #1373 project."""
import hashlib
import json
import plistlib
import re
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
ARTIFACTS = next(p for p in ROOT.parents if p.name == '.airbuild') / 'artifacts'
BASE = ARTIFACTS / 'direct-owner/redelivery/PromptDock-Direct-113c154.zip'
BASE_SHA = 'a3e3e8ac7a1f79a2f83ba0e3382435d87a392c9ed8a0ec8594bb2e1c6a156f0d'
OUTPUT = ARTIFACTS / 'cloud-direct/PromptDock-Direct-Cloud-1.2.0-6.zip'
CONTAINER = 'iCloud.com.banghequ.PromptDock'


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def read(path):
    require(path.is_file() and path.resolve() == path, f'Missing or symlinked input: {path}')
    return path.read_bytes()


def update_project(project, added):
    text = project.read_text()
    for src, dst, count in [
        ('CURRENT_PROJECT_VERSION = 4;', 'CURRENT_PROJECT_VERSION = 6;', 2),
        ('MARKETING_VERSION = 1.1.0;', 'MARKETING_VERSION = 1.2.0;', 2),
        ('PROMPTDOCK_AD_HOC_TRIAL', 'PROMPTDOCK_AD_HOC_TRIAL PROMPTDOCK_CLOUD_DIRECT', 2),
        ('ProvisioningStyle = Automatic;', 'ProvisioningStyle = Automatic; SystemCapabilities = { com.apple.Push = { enabled = 1; }; com.apple.iCloud = { enabled = 1; }; };', 1),
    ]:
        require(text.count(src) == count, f'Unexpected project: {src}')
        text = text.replace(src, dst)
    # The pinned project places the target Debug block before Release.
    for environment in ('Development', 'Production'):
        text = text.replace('CODE_SIGN_ENTITLEMENTS = PromptDock/PromptDockTrial.entitlements;',
                            f'PROMPTDOCK_CLOUD_ENV = {environment};\n\t\t\t\tPROMPTDOCK_APS_ENV = {environment.lower()};\n\t\t\t\tCODE_SIGN_ENTITLEMENTS = PromptDock/PromptDockCloud.entitlements;', 1)
    text = text.replace('PromptDockTrial.entitlements', 'PromptDockCloud.entitlements')
    refs, builds, objects = [], [], []
    for index, path in enumerate(added):
        require(re.fullmatch(r'[A-Za-z0-9_./+-]+', path), f'Unexpected Swift path: {path}')
        ref, build = f'C{2*index:023X}', f'C{2*index+1:023X}'
        refs.append(ref)
        builds.append(build)
        objects.extend([
            f'\t\t{ref} = {{ isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{path}"; sourceTree = SOURCE_ROOT; }};',
            f'\t\t{build} = {{ isa = PBXBuildFile; fileRef = {ref}; }};',
        ])
    # Insert new file references into the root navigator and the sole compile phase.
    for marker, ids in [('D0000000000000000000005E = { isa = PBXGroup; children = (', refs),
                        ('isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (', builds)]:
        require(text.count(marker) == 1, f'Missing {marker}')
        text = text.replace(marker, marker + ', '.join(ids) + ', ')
    project.write_text(text.replace('objects = {\n', 'objects = {\n' + '\n'.join(objects) + '\n', 1))


def stage(app):
    mac = app / 'PromptDock'
    base_swift = {p.relative_to(app) for p in mac.rglob('*.swift')}
    shared = sorted((ROOT / 'Mobile').glob('Cloud*.swift'))
    require(shared, 'No Mobile/Cloud*.swift files yet; refusing to export.')
    print('Mobile/Cloud*.swift:', ', '.join(p.name for p in shared))
    sources = sorted((ROOT / 'PromptDock').rglob('*.swift')) + shared
    paths = [p.relative_to(ROOT) for p in sources]
    require(base_swift <= set(paths), f'Missing Mac files: {base_swift - set(paths)}')
    require(len({p.name.casefold() for p in sources}) == len(paths), 'Duplicate Swift filename')
    for path in paths:
        data = read(ROOT / path)
        require(data.strip() and not path.name.endswith('Tests.swift'), f'Unexpected source: {path}')
        (app / path).parent.mkdir(exist_ok=True, parents=True)
        (app / path).write_bytes(data)
    # Refresh the original resource allowlist, reusing identical 1x/2x pixels.
    for path in (mac / 'Resources').rglob('*'):
        if path.is_file():
            path.write_bytes(read(ROOT / path.relative_to(app)))
    catalog = mac / 'Resources/Assets.xcassets/AppIcon.appiconset/Contents.json'
    icons = json.loads(catalog.read_bytes())
    seen = {}
    for entry in icons['images']:
        icon = catalog.parent / entry['filename']
        data = read(ROOT / icon.relative_to(app))
        entry['filename'] = seen.setdefault(data, icon.name)
        (catalog.parent / entry['filename']).write_bytes(data)
    catalog.write_text(json.dumps(icons, indent=2) + '\n')
    info = plistlib.loads(read(ROOT / 'PromptDock/Info.plist'))
    info.pop('PromptDockAppGroupIdentifier', None)
    for key in ('CFBundleName', 'CFBundleDisplayName'):
        info[key] = '$(PRODUCT_NAME)'
    (mac / 'Info.plist').write_bytes(plistlib.dumps(info))
    # Only the exported Direct app registers for silent CloudKit notifications.
    entry = mac / 'PromptDockApp.swift'
    source = entry.read_text()
    launch = '    func applicationDidFinishLaunching(_ notification: Notification) {'
    require(source.count(launch) == 1, 'Missing unique Direct app launch hook')
    entry.write_text(source.replace(launch, launch + '\n        NSApplication.shared.registerForRemoteNotifications()'))
    ai = mac / 'Services/AITemplateService.swift'
    service = 'com.banghequ.PromptDock.Direct.ai-api-key'
    ai.write_text(ai.read_text().replace('com.promptdock.PromptDock.Trial.ai-api-key', service))
    require(service in ai.read_text(), 'Missing Direct keychain service')
    trial = mac / 'PromptDockTrial.entitlements'
    entitlements = plistlib.loads(trial.read_bytes())
    trial.unlink()
    entitlements.update({
        'com.apple.developer.aps-environment': '$(PROMPTDOCK_APS_ENV)',
        'com.apple.developer.icloud-services': ['CloudKit'],
        'com.apple.developer.icloud-container-identifiers': [CONTAINER],
        'com.apple.developer.icloud-container-environment': '$(PROMPTDOCK_CLOUD_ENV)',
    })
    (mac / 'PromptDockCloud.entitlements').write_bytes(plistlib.dumps(entitlements))
    update_project(app / 'PromptDock.xcodeproj/project.pbxproj', sorted(str(p) for p in set(paths) - base_swift))


def main():
    require(hashlib.sha256(read(BASE)).hexdigest() == BASE_SHA, 'Wrong #1373 ZIP')
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as tmp:
        app = Path(tmp) / 'PromptDock Direct'
        with ZipFile(BASE) as base:
            base.extractall(tmp)
        stage(app)
        archive = Path(tmp) / OUTPUT.name
        with ZipFile(archive, 'w') as out:
            for path in sorted(app.rglob('*')):
                if path.is_file():
                    entry = ZipInfo(str(path.relative_to(tmp)))
                    entry.external_attr = 0o100644 << 16
                    out.writestr(entry, path.read_bytes(), compress_type=ZIP_DEFLATED)
        archive.replace(OUTPUT)
    print(hashlib.sha256(OUTPUT.read_bytes()).hexdigest(), OUTPUT)


if __name__ == '__main__':
    main()
