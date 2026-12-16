#!/usr/bin/env python3
"""Read-only macOS preflight: python3 verify.py /path/iPhone.app /path/Mac.app"""

import argparse
import datetime
import hashlib
from pathlib import Path
import plistlib
import subprocess
import sys
import uuid


# PromptDockMobile.xcodeproj and SyncCore/Tools/verify-cloud-direct.sh
TEAM = 'DRTX2F64JT'
PHONE_ID = 'com.banghequ.PromptDock'
MAC_ID = PHONE_ID + '.Direct'
CONTAINER = 'iCloud.' + PHONE_ID
CLOUD_ENV = 'com.apple.developer.icloud-container-environment'
CLOUD_IDS = 'com.apple.developer.icloud-container-identifiers'
SERVICES = 'com.apple.developer.icloud-services'
APS = ('aps-environment', 'com.apple.developer.aps-environment')
APP_IDS = ('application-identifier', 'com.apple.application-identifier')
CODESIGN = '/usr/bin/codesign'


class Rejected(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Rejected(reason)


def capture(reason, *args):
    # Neither tool diagnostics nor decoded provisioning data belong in logs.
    result = subprocess.run(args, capture_output=True, stdin=subprocess.DEVNULL,
                            timeout=60)
    require(result.returncode == 0, reason)
    return result.stdout


def contains(values, item):
    return isinstance(values, list) and item in values


def check_entitlements(ent, bundle, profile=False):
    mac = bundle == MAC_ID
    source = 'profile' if profile else 'signature'

    def check(condition, key):
        require(condition, f'{source}: missing or incorrect {key}')

    check(isinstance(ent, dict), 'entitlements')
    check(ent.get('com.apple.developer.team-identifier') == TEAM, 'team')
    for keys, expected in ((APP_IDS, f'{TEAM}.{bundle}'), (APS, 'development')):
        check(ent.get(keys[mac]) == expected, keys[mac])
        # Never accept a contradictory alternate platform key.
        for key in keys:
            if key in ent:
                check(ent[key] == expected, key)
    services = ent.get(SERVICES)
    # Developer profiles can authorize services with a scalar wildcard;
    # never allow a wildcard or missing CloudKit in the actual signature.
    wildcard = services == '*' or contains(services, '*')
    check((profile and wildcard) or (not wildcard and contains(services, 'CloudKit')), SERVICES)
    ids = ent.get(CLOUD_IDS)
    check(contains(ids, CONTAINER) if profile else ids == [CONTAINER], CLOUD_IDS)
    environment = ent.get(CLOUD_ENV)
    # A profile can authorize multiple environments. The actual signed choice
    # must always be the explicit, single string Development.
    check(environment == 'Development' or
          (profile and contains(environment, 'Development')), CLOUD_ENV)


def check_profile(path, bundle):
    require(path.is_file() and not path.is_symlink(), 'missing embedded profile')
    profile = plistlib.loads(capture('cannot decode embedded profile',
                                    '/usr/bin/security', 'cms', '-D', '-i', path))
    require(profile.get('TeamIdentifier') == [TEAM], 'incorrect profile team')
    platform = 'OSX' if bundle == MAC_ID else 'iOS'
    require(contains(profile.get('Platform'), platform), 'incorrect profile platform')
    expires = profile.get('ExpirationDate')
    require(isinstance(expires, datetime.datetime) and
            expires > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
            'missing or expired profile validity')
    ent = profile.get('Entitlements') or {}
    services = ent.get(SERVICES)
    kind = ('字符串通配' if services == '*' else '数组通配' if contains(services, '*') else
            '明确允许 CloudKit' if contains(services, 'CloudKit') else '缺失' if services is None else '其他类型')
    print(('Mac' if bundle == MAC_ID else 'iPhone') + ' 描述文件服务授权：' + kind)
    check_entitlements(ent, bundle, profile=True)


def verify(app, bundle, *, online_single=False):
    app = app.absolute()
    require(app.suffix == '.app' and app.is_dir(), 'expected an .app directory')
    mac = bundle == MAC_ID
    root = app / 'Contents' if mac else app
    requirement = (f'anchor apple generic and identifier "{bundle}" and '
                   f'certificate leaf[subject.OU] = "{TEAM}" and '
                   'certificate leaf[subject.CN] = "Apple Development: "*')
    capture('invalid signature, signing identity, team or identifier', CODESIGN,
            '--verify', '--strict', '--all-architectures', '-R=' + requirement, app)

    info = plistlib.loads((root / 'Info.plist').read_bytes())
    require(info.get('CFBundleIdentifier') == bundle, 'incorrect bundle identifier')
    if not mac:
        require(contains(info.get('UIBackgroundModes'), 'remote-notification'),
                'missing remote-notification background mode')
    name = info.get('CFBundleExecutable')
    require(isinstance(name, str) and name and Path(name).name == name,
            'invalid executable name')
    executable = (root / 'MacOS' if mac else root) / name
    require(executable.is_file() and not executable.is_symlink(), 'missing executable')

    # codesign display otherwise reports only the host-preferred slice.
    arches = capture('cannot read architectures', '/usr/bin/lipo', '-archs',
                     executable).decode('ascii').split()
    require(arches, 'missing executable architectures')
    for arch in arches:
        data = capture('cannot read signed entitlements', CODESIGN, '--display',
                       '--arch', arch, '--entitlements', '-', '--xml', app)
        check_entitlements(plistlib.loads(data), bundle)
    if online_single:
        require(info.get('PDOnlineZone') == 'PDNativePromptV1' and 'PDRun' not in info,
                'incorrect online test zone')
    else:
        run = info.get('PDRun')
        require(isinstance(run, str) and len(run) == 32 and uuid.UUID(run).hex == run, 'missing probe identifier')
    print(('Mac' if mac else 'iPhone') + ' 实际签名：CloudKit、指定容器、开发环境、开发推送均匹配')
    check_profile(root / ('embedded.provisionprofile' if mac else 'embedded.mobileprovision'), bundle)
    if online_single:
        return
    return run, hashlib.sha256(executable.read_bytes()).hexdigest()[:8]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('iphone', type=Path, metavar='iPhone.app')
    parser.add_argument('mac', type=Path, metavar='Mac.app')
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('macOS required')
    codes = {}
    for label, app, bundle in [('iPhone', args.iphone, PHONE_ID), ('Mac', args.mac, MAC_ID)]:
        try:
            if not app.exists():
                print(label + ' 没有现成应用，未检查')
                continue
            codes[label] = verify(app, bundle)
            print(label + ' 描述文件核验通过')
        except Rejected as error:
            print(f'{label} preflight failed: {error}', file=sys.stderr)
            continue
        except Exception:
            # File, plist and process errors can embed sensitive input.
            print(f'{label} preflight failed: unreadable input or tool error', file=sys.stderr)
            continue
    if len(codes) != 2:
        print('两端未全部通过，不生成校验码。')
        return 1
    if codes['iPhone'][0] != codes['Mac'][0]:
        print('Different probe runs; stop.', file=sys.stderr)
        return 1
    for label, (_,code) in codes.items():
        print(f'{label} preflight code: {code}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
