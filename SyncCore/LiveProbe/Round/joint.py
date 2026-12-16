"""One authorized local round. Uses prebuilt samples only; no provisioning changes."""
import contextlib
import hashlib
import io
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
sys.dont_write_bytecode = True
import sign_verify as sign
v = sign.v
EXPECTED = '67c5a10ee853063cdf4f4cadd1e87a90e5c2a104802fc4e032035afa261e9c2e'


def approved_profile():
    home = Path.home()
    for folder in ('Developer/Xcode/UserData', 'MobileDevice'):
        directory = home/'Library'/folder/'Provisioning Profiles'
        for p in directory.glob('*.mobileprovision'):
            if matches(p): return p
    return next((p for p in (home/'Downloads').glob('*.mobileprovision') if matches(p)), None)


def matches(p):
    try:
        return not p.is_symlink() and p.is_file() and hashlib.sha256(p.read_bytes()).hexdigest() == EXPECTED
    except OSError:
        return False


def phone_profile():
    p = approved_profile()
    if not p:
        print('还没找到本轮手机授权。请在 Apple 的 Profiles 列表选择：\nPromptDock Sync Lab Development 20261214\n只点 Download（下载），不要编辑或新建。登录和验证码仅在 Apple 网页操作。')
        subprocess.run(['/usr/bin/open','https://developer.apple.com/account/resources/profiles/list'], check=True)
        response = input('下载到「下载」文件夹后按回车；若另存了位置，可把该文件拖到这里再回车。').strip()
        if response:
            import shlex
            args = shlex.split(response)
            p = Path(args[0]).expanduser() if len(args)==1 else None
        else: p = approved_profile()
    v.require(p is not None and matches(p), '未找到与 Apple 记录相符的独立测试版授权。未安装。')
    return p


def device_json(*args):
    listing = args[:2] == ('list','devices')
    install = args[:2] == ('device','install')
    stage = '设备列表' if listing else ('安装结果（勿重复安装）' if install else '手机应用列表')
    key = 'devices' if listing else ('installedApplications' if install else 'apps')
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)/'result.json'
        try:
            proc = subprocess.run(['/usr/bin/xcrun','devicectl',*args,'--json-output',path],
                                  stdin=subprocess.DEVNULL,capture_output=True,timeout=60)
        except subprocess.TimeoutExpired:
            raise v.Rejected(stage+'：命令超时。')
        except OSError:
            raise v.Rejected(stage+'：开发工具无法启动。')
        try: obj = json.loads(path.read_bytes())
        except (OSError,ValueError): obj = None
        if not isinstance(obj,dict): obj = {}
        info = obj.get('info')
        if proc.returncode or 'error' in obj or (isinstance(info,dict) and info.get('outcome')=='failed'):
            # Never echo stdout, stderr or arbitrary error fields: these can include device IDs.
            error = obj.get('error')
            error = error if isinstance(error,dict) else {}
            code = error.get('code')
            if error.get('domain')=='com.apple.dt.CoreDeviceError' and type(code) is int:
                if code==1000: raise v.Rejected(stage+'：Xcode 未找到目标设备（1000）。')
                raise v.Rejected(stage+f'：设备服务报错（{code}）。')
            if b'unable to find utility' in proc.stderr.lower() or b'requires xcode' in proc.stderr.lower():
                raise v.Rejected(stage+'：当前开发工具目录找不到完整 Xcode 的设备工具。')
            raise v.Rejected(stage+f'：命令失败（退出码 {proc.returncode}）。')
        result = obj.get('result')
        v.require(isinstance(result,dict) and isinstance(result.get(key),list) and
                  all(isinstance(item,dict) for item in result[key]),stage+'：返回结果无法解析或格式不符。')
        return result


def choose(devices, allowed):
    v.require(isinstance(allowed,list) and len(allowed)==1 and isinstance(allowed[0],str) and allowed[0], '授权未限定一部手机。')
    found = []
    for d in devices:
        hw = d.get('hardwareProperties')
        if not isinstance(hw,dict) or hw.get('udid') != allowed[0]: continue
        v.require(hw.get('deviceType') == 'iPhone','登记目标不是可识别的 iPhone。')
        conn = d.get('connectionProperties') or {}
        props = d.get('deviceProperties') or {}
        v.require(isinstance(conn,dict) and isinstance(props,dict),'设备状态格式不符。')
        v.require(conn.get('pairingState')=='paired','Xcode 未确认与手机配对。')
        v.require(conn.get('transportType')=='wired','Xcode 未确认有线连接。')
        v.require(props.get('developerModeStatus')=='enabled','Xcode 未确认手机开发者模式已开启。')
        found.append(allowed[0])
    v.require(len(found)==1,'Xcode 未识别到唯一匹配授权的手机。')
    return found[0]


def target(path):
    v.require(matches(path), '独立授权不符，未安装。')
    with contextlib.redirect_stdout(io.StringIO()): v.check_profile(path,sign.PHONE)
    profile = plistlib.loads(v.capture('无法读取授权。',sign.SECURITY,'cms','-D','-i',path))
    uid = choose(device_json('list','devices')['devices'],profile['ProvisionedDevices'])
    apps = device_json('device','info','apps','--device',uid)['apps']
    v.require(isinstance(apps,list) and all(isinstance(a,dict) and a.get('bundleIdentifier') for a in apps), '无法确认手机安装列表，未安装。')
    v.require(not any(a['bundleIdentifier']==sign.PHONE for a in apps), '手机已有独立验证版，已停止，不覆盖。')
    return uid


def main():
    reason = '请在自己的 Mac 交互终端操作。'
    try:
        if sys.platform=='darwin' and sys.argv[1:]==['--check']:
            reason = '只读检查未完成。'
            profile = approved_profile()
            v.require(profile is not None,'未找到本轮已下载授权。')
            target(profile)
            print('已核对独立授权、设备状态和手机应用列表。未签名、未安装。')
            return 0
        print('旧联测部署已停用。仅保留历史安全检查，不签名、不安装、不启动。', file=sys.stderr)
        return 1
    except (Exception,KeyboardInterrupt) as e:
        if isinstance(e,v.Rejected) and str(e): reason=str(e)
        print(reason,file=sys.stderr);return 1

if __name__=='__main__': sys.exit(main())
