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
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)/'result.json'
        v.capture('无法读取已连接手机，请检查解锁、信任和开发者模式。', '/usr/bin/xcrun','devicectl',*args,'--json-output',path)
        return json.loads(path.read_bytes())['result']


def choose(devices, allowed):
    v.require(isinstance(allowed,list) and len(allowed)==1 and isinstance(allowed[0],str) and allowed[0], '授权未限定一部手机。')
    found = []
    for d in devices:
        hw = d.get('hardwareProperties',{})
        if hw.get('udid') != allowed[0] or hw.get('deviceType') != 'iPhone': continue
        conn = d.get('connectionProperties',{})
        if conn.get('pairingState') != 'paired' or conn.get('transportType') != 'wired': continue
        if d.get('deviceProperties',{}).get('developerModeStatus') != 'enabled': continue
        found.append(allowed[0])
    v.require(len(found)==1,'未匹配到唯一已登记、有线连接、已信任且开启开发者模式的 iPhone。')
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
        v.require(sys.platform=='darwin' and sys.stdin.isatty() and sys.stdout.isatty() and len(sys.argv)==1, reason)
        out = sign.HERE/'Signed'
        v.require(not out.exists() and not out.is_symlink(), '已有签名副本，停止，不覆盖。')
        print('请保存工作并退出 Mac 上的 PromptDock，使用数据线连接已登记的手机并解锁。')
        if input('使用现有证书签名、核验后安装独立 iPhone 验证版并启动 Mac 验证窗口。确认请输入「同意」：') != '同意': return 1
        reason = '授权或设备检查未完成，未安装。'
        p = phone_profile()
        uid = target(p)
        if sign.main(joint_profile=p) != 0: return 1
        mobile = out/'Phone.app'; mac = out/'Mac.app'
        reason = '最终签名或设备复核未通过，未安装。'
        with contextlib.redirect_stdout(io.StringIO()):
            r1,_ = v.verify(mobile,sign.PHONE); r2,_ = v.verify(mac,v.MAC_ID)
        v.require(r1==r2 and uid==target(mobile/'embedded.mobileprovision'),reason)
        reason = '手机安装未确认，保留 Signed，不要重复安装。'
        result = device_json('device','install','app','--device',uid,mobile)
        installed = result.get('installedApplications',[])
        v.require(len(installed)==1 and installed[0].get('bundleIdentifier')==sign.PHONE, reason)
        reason = '手机独立版已安装，但 Mac 测试窗口启动未确认。'
        subprocess.Popen([str(mac/'Contents/MacOS/RoundMac')],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        print('已安装独立手机验证版。请在手机点「PD 开发验证」，在两端分别输入上面的本机校验码，再按「联测步骤.txt」进行。')
        return 0
    except (Exception,KeyboardInterrupt) as e:
        if isinstance(e,v.Rejected) and str(e): reason=str(e)
        print(reason,file=sys.stderr);return 1

if __name__=='__main__': sys.exit(main())
