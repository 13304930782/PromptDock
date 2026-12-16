"""One real offline restart. No network settings, install, upload or provisioning changes."""
import sys,subprocess,platform,runpy,plistlib,shutil,tempfile
from pathlib import Path
from datetime import datetime
sys.dont_write_bytecode=True
import verify
here=Path(__file__).resolve().parent
if sys.platform!='darwin' or sys.argv[1:]!=['--mac-only']:sys.exit('仅限实体 Mac 本轮验证')
try:(here/'.started').touch(exist_ok=False)
except FileExistsError:sys.exit('此包已经运行，禁止重试。')
folder=Path(tempfile.mkdtemp(prefix='offline-',dir=here))
report=folder/'summary.txt'
def say(line):
    text=datetime.now().strftime('%H:%M:%S')+' '+line
    with report.open('a',encoding='utf-8') as f:print(text,file=f)
    print(text,flush=True)
def stop(s):say('停止：'+s+'。请确保网络已恢复。');sys.exit(1)
shutil.copyfile(here/'prepare.py',folder/'prepare.py')
shutil.copyfile(here/'AutoApp.swift',folder/'ProbeApp.swift')
shared=['AutoTransport','CloudEditorCommit','Prompt','PromptCategory','Phase1Models','PromptTemplate','DataSafety']
mac=['PromptViewModel','PromptSearchService','WidgetPromptSnapshot']
def join(names):return '\n\n'.join((here/(n+'.swift')).read_text() for n in names)
(folder/'ProbeEngine.swift').write_text(join(shared)+'\n#if os(macOS)\n'+join(mac)+'\n#endif\n')
runpy.run_path(str(folder/'prepare.py'))
project=folder/'PDProbe.xcodeproj/project.pbxproj'
s=project.read_text().replace('DEBUG PD_DEVELOPMENT_PROBE','DEBUG PD_DEVELOPMENT_PROBE PD_AUTO_PROBE').replace('= com.banghequ.PromptDock;', '= local.pdcheck.offline;')
project.write_text(s)
for mobile in (True,False):
    name='Phone' if mobile else 'Mac'
    args=['xcodebuild','-project','PDProbe.xcodeproj','-scheme','PDProbe','-configuration','Debug','-derivedDataPath',str(folder/name)]
    if mobile:args+=['-sdk','iphonesimulator','-destination','generic/platform=iOS Simulator','SUPPORTED_PLATFORMS=iphonesimulator','PRODUCT_BUNDLE_IDENTIFIER=local.pdcheck.offline','CODE_SIGNING_ALLOWED=NO','CODE_SIGN_ENTITLEMENTS=']
    else:args+=['-sdk','macosx','-destination','platform=macOS,arch='+platform.machine(),'ARCHS='+platform.machine(),'ONLY_ACTIVE_ARCH=YES']
    with (folder/(name+'.log')).open('w') as log:
        result=subprocess.run(args+['build'],stdout=log,stderr=subprocess.STDOUT)
    if result.returncode:
        if mobile:say('手机模拟器编译失败，单列首条错误；继续独立 Mac 检查。');continue
        stop('Mac 编译或签名失败，仅回传首条脱敏错误')
    say(name+' 编辑保存验证入口编译通过')
app=folder/'Mac/Build/Products/Debug/PDProbe.app'
try:
    run,code=verify.verify(app,verify.MAC_ID)
    if run!=plistlib.loads((folder/'Run.plist').read_bytes())['run']:stop('不是本轮产物')
except verify.Rejected as err:stop(str(err))
except Exception:stop('签名核验异常')
say('Mac 开发签名、指定容器、开发环境、推送通过。请看本机窗口操作。')
for phase in (1,2):
    path=folder/('step%d.txt'%phase); expired=False
    with path.open('xb') as out:
        try:
            result=subprocess.run([str(app/'Contents/MacOS/PDProbe')]+(['--restore'] if phase==2 else []),input=(code+'\n').encode(),stdout=out,stderr=subprocess.DEVNULL,timeout=420)
        except subprocess.TimeoutExpired:expired=True
    rows=[x for x in path.read_text(errors='replace').splitlines() if x.startswith('AUTO ')]
    for x in rows:say(str(phase)+' '+x)
    if expired:stop('本阶段超时，缺少回执不能当作成功')
    if result.returncode or not rows or not rows[-1].startswith('AUTO SAVED ' if phase==1 else 'AUTO PASS '):stop('第%d阶段未通过'%phase)
say('Mac 离线保存、断网重开、恢复联网后系统自动补传通过；未测手机实机、跨设备送达和后台。')
