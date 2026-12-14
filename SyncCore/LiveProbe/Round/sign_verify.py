#!/usr/bin/env python3
"""On the owner's Mac: python3 sign_verify.py [--mac-profile PATH] [--phone-profile PATH]"""
import argparse
import contextlib
import hashlib
import io
import os
from pathlib import Path
import plistlib
import re
import shutil
import sys
import tempfile
import uuid

sys.dont_write_bytecode = True
try:
    import verify as v
except Exception:
    sys.exit('缺少可用的本地核验脚本。')

HERE = Path(__file__).resolve().parent
PHONE = 'com.banghequ.PromptDock.SyncLab'
SECURITY = '/usr/bin/security'


class ProfileProblem(Exception):
    # Only fixed messages reach the terminal. Never include paths or credential data.
    messages = ('本机未找到这个测试版的专用授权。', '本机有授权文件无法读取，暂不能判断是否缺少授权。',
                '已找到对应授权，但有效期、设备或开发权限不符合要求。',
                '授权有效，但本机没有与它匹配的可用开发签名身份。')

    def __init__(self, bundle, level):
        super().__init__(('Mac：' if bundle == v.MAC_ID else 'iPhone：') + self.messages[level])
        self.level = level


def profile_for(bundle, explicit, identities, snapshot):
    mac = bundle == v.MAC_ID
    suffixes = ('.provisionprofile', '.mobileprovision') if mac else ('.mobileprovision',)
    folders = ('Developer/Xcode/UserData', 'MobileDevice')
    paths = [explicit] if explicit else (
        p for folder in folders for p in
        (Path.home() / 'Library' / folder / 'Provisioning Profiles').glob('*') if p.suffix in suffixes)
    matches = []
    level = 0
    for path in paths:
        if path.is_symlink() or not path.is_file():
            level = max(level, 1)
            continue
        try:
            data = path.read_bytes()
            snapshot.write_bytes(data)
            profile = plistlib.loads(v.capture('', SECURITY, 'cms', '-D', '-i', snapshot))
            ent = profile['Entitlements']
            if not isinstance(ent, dict) or not any(ent.get(k) for k in v.APP_IDS):
                level = max(level, 1)
                continue
            if not any(ent.get(k) == v.TEAM + '.' + bundle for k in v.APP_IDS):
                continue  # Original app and other apps never qualify as SyncLab.
            level = max(level, 2)
            v.check_profile(snapshot, bundle)
            devices = profile.get('ProvisionedDevices')
            if not isinstance(devices, list) or not devices or profile.get('ProvisionsAllDevices'):
                continue
            if not mac and ent.get('get-task-allow') is not True:
                continue
            level = 3
            for cert in profile['DeveloperCertificates']:
                fingerprint = hashlib.sha1(cert).hexdigest().upper()
                if fingerprint in identities:
                    matches.append((profile['ExpirationDate'], fingerprint, data))
        except (v.Rejected, OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException):
            level = max(level, 1)
    if not matches:
        raise ProfileProblem(bundle, level)
    return max(matches)[1:]


def prepare(work, label, bundle):
    mac = bundle == v.MAC_ID
    source = HERE / (label + '.app')
    app = work / source.name
    name = 'Round' + label
    root = Path('Contents') if mac else Path('.')
    info_path = root / 'Info.plist'
    exe = root / 'MacOS' / name if mac else Path(name)
    # These stand-alone probes contain no nested code or resources.
    allowed = {info_path, exe, *exe.parents}
    v.require(source.is_dir() and not source.is_symlink(), '')
    for item in source.rglob('*'):
        v.require(not item.is_symlink() and item.relative_to(source) in allowed, '')
    info = plistlib.loads((source / info_path).read_bytes())
    v.require(info['CFBundleIdentifier'] == bundle and info['CFBundleExecutable'] == name
              and info['CFBundlePackageType'] == 'APPL' and (source / exe).is_file(), '')
    if not mac:
        v.require(info['UIBackgroundModes'] == ['remote-notification'], '')
    run = info['PDRun']
    v.require(uuid.UUID(run).hex == run, '')
    ent = {v.CLOUD_IDS: [v.CONTAINER], v.SERVICES: ['CloudKit'],
           v.CLOUD_ENV: 'Development', v.APS[mac]: 'development'}
    if mac:
        ent.update({'com.apple.security.app-sandbox': True, 'com.apple.security.network.client': True})
    template = HERE / (label + '.entitlements')
    v.require(not template.is_symlink() and plistlib.loads(template.read_bytes()) == ent, '')
    ent['com.apple.developer.team-identifier'] = v.TEAM
    ent[v.APP_IDS[mac]] = v.TEAM + '.' + bundle
    v.check_entitlements(ent, bundle)
    shutil.copytree(source, app, copy_function=shutil.copyfile)
    (app / exe).chmod(0o700)
    arches = v.capture('', '/usr/bin/lipo', '-archs', app / exe).decode().split()
    v.require(sorted(arches) == (['arm64', 'x86_64'] if mac else ['arm64']), '')
    embedded = app / root / ('embedded.provisionprofile' if mac else 'embedded.mobileprovision')
    return app, embedded, run, ent, arches


def main(joint_profile=None):
    reason = '请在本机 Mac 交互终端操作。'
    try:
        v.require(sys.platform == 'darwin' and sys.stdin.isatty() and sys.stdout.isatty(), '')
        parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
        parser.add_argument('--mac-profile', type=Path)
        parser.add_argument('--phone-profile', type=Path)
        with contextlib.redirect_stderr(io.StringIO()):
            args = parser.parse_args()
        os.umask(0o077)
        output = HERE / 'Signed'
        reason = '签名目录已存在，请使用全新解压目录。'
        v.require(not os.path.lexists(output), '')
        if joint_profile is not None:
            args.phone_profile = joint_profile
        else:
            reason = '未确认本地复制和签名。'
            v.require(input('仅在本机创建私有副本并开发签名，不安装、不启动。确认请输入“同意”：') == '同意', '')
        reason = '未找到有效的本机开发签名身份。'
        listing = v.capture('', SECURITY, 'find-identity', '-v', '-p', 'codesigning').decode()
        identities = set(re.findall(r'^\s*\d+\) ([A-F0-9]{40}) "Apple Development: ', listing, re.M))
        v.require(identities, '')
        jobs = []
        with tempfile.TemporaryDirectory(dir=HERE) as tmp, contextlib.redirect_stdout(io.StringIO()):
            work = Path(tmp) / 'pair'
            work.mkdir(mode=0o700)
            for label, bundle, explicit in [('Mac', v.MAC_ID, args.mac_profile), ('Phone', PHONE, args.phone_profile)]:
                reason = label + ' 本机授权核对未完成。'
                identity, data = profile_for(bundle, explicit, identities, Path(tmp) / 'profile')
                reason = label + ' 应用或权限模板不符。'
                app, embedded, run, ent, arches = prepare(work, label, bundle)
                embedded.write_bytes(data)
                jobs.append((app, bundle, identity, run, ent, arches))
            reason = '两端不是同一轮应用。'
            v.require(jobs[0][3] == jobs[1][3], '')
            tickets = []
            for app, bundle, identity, run, ent, arches in jobs:
                reason = app.stem + ' 开发签名失败。'
                path = Path(tmp) / 'entitlements.plist'
                path.write_bytes(plistlib.dumps(ent))
                # No --force: never replace an existing signature.
                v.capture('', v.CODESIGN, '--sign', identity, '--timestamp=none',
                          '--generate-entitlement-der', '--entitlements', path, app)
                reason = app.stem + ' 签名或权限复核失败。'
                actual, ticket = v.verify(app, bundle)
                v.require(actual == run, '')
                for arch in arches:
                    signed = v.capture('', v.CODESIGN, '--display', '--arch', arch,
                                       '--entitlements', '-', '--xml', app)
                    v.require(plistlib.loads(signed) == ent, '')
                tickets.append(ticket)
            reason = '无法保存已核验的本地副本。'
            v.require(not os.path.lexists(output), '')
            work.rename(output)
        print('两端核验通过，副本在 Signed。校验码仅供本机使用，勿转发。')
        print('Mac：' + tickets[0] + '  iPhone：' + tickets[1])
        return 0
    except ProfileProblem as exc:
        reason = str(exc)
    except SystemExit as exc:
        if exc.code == 0:
            return 0
        reason = '本地描述文件参数有误。'
    except (Exception, KeyboardInterrupt):
        pass
    print(reason, file=sys.stderr)
    return 1


if __name__ == '__main__':
    sys.exit(main())
