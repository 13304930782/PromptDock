"""One clean Mac Debug build and four separate client sessions, no device installation."""
import os,sys,subprocess,shutil,tempfile,platform,runpy,plistlib
from pathlib import Path
from datetime import datetime
sys.dont_write_bytecode=True
here=Path(__file__).resolve().parent
src=here if (here/'ProbeEngine.swift').exists() else here.parent
sys.path.insert(0,str(src))
import verify
if sys.platform!='darwin' or platform.machine() not in ('arm64','x86_64'):sys.exit('需要实体 Mac')
if sys.argv[1:]!=['--development-only']:sys.exit('未授权本轮开发验证')
try:(here/'.started').touch(exist_ok=False)
except FileExistsError:sys.exit('本包已执行过，禁止重跑。')
folder=Path(tempfile.mkdtemp(prefix='pair-',dir=here))
report=folder/'summary.txt'
def say(s):
    text=datetime.now().strftime('%H:%M:%S')+' '+s
    with report.open('a',encoding='utf-8') as f:print(text,file=f)
    print(text,flush=True)
def stop(s):say('停止：'+s);sys.exit(1)
say('Mac 单机双库，主动收发。系统自动送达、断网恢复、手机后台均未测。')
for f in ['prepare.py','ProbeEngine.swift']:shutil.copyfile(src/f,folder/f)
shutil.copyfile(here/'Pair.swift',folder/'ProbeApp.swift')
runpy.run_path(str(folder/'prepare.py'))
project=folder/'PDProbe.xcodeproj/project.pbxproj'
s=project.read_text().replace('DEBUG PD_DEVELOPMENT_PROBE','DEBUG PD_DEVELOPMENT_PROBE PD_MAC_PAIR').replace('"iphoneos macosx"','"macosx"')
project.write_text(s)
with (folder/'Mac.log').open('w') as log:
    result=subprocess.run(['xcodebuild','-project','PDProbe.xcodeproj','-scheme','PDProbe','-configuration','Debug','-sdk','macosx','-destination','platform=macOS,arch='+platform.machine(),'-derivedDataPath',str(folder/'out'),'ARCHS='+platform.machine(),'ONLY_ACTIVE_ARCH=YES','build'],stdout=log,stderr=subprocess.STDOUT)
if result.returncode:stop('编译或本机签名失败；请从这轮 Mac.log 提取首条脱敏错误。')
app=folder/'out/Build/Products/Debug/PDProbe.app'
try:
    run,code=verify.verify(app,verify.MAC_ID)
    if run!=plistlib.loads((folder/'Run.plist').read_bytes())['run']:stop('不是本轮产物')
except verify.Rejected as err:stop(str(err))
except Exception:stop('签名核验工具异常')
say('开发签名、推送、指定容器与 Development 环境通过。')
for phase in range(1,5):
    say('启动第 %d 步'%phase)
    transcript=folder/('phase%d.txt'%phase)
    expired=False
    with transcript.open('xb') as out:
        try:
            proc=subprocess.run([str(app/'Contents/MacOS/PDProbe'),str(phase)],input=(code+'\n').encode(),stdout=out,stderr=subprocess.DEVNULL,timeout=150)
        except subprocess.TimeoutExpired:expired=True
    lines=[]
    for v in transcript.read_text(errors='replace').splitlines():
        if v.startswith('PAIR TRACE '):say('第 %d 步 '%phase+v[11:])
        elif v.startswith('PAIR '):lines.append(v)
    if expired:stop('第 %d 步超时，未收到的回执仍未知，不重发。'%phase)
    if proc.returncode or len(lines)!=1 or not lines[0].startswith('PAIR OK %d '%phase):
        msg=next((v for v in lines if v.startswith('PAIR STOP ')),'无有效回执，退出码 '+str(proc.returncode))
        stop('第 %d 步：'%phase+msg)
    say(lines[0])
say('4/4 主动收发通过；不代表自动推送或手机实测。')
