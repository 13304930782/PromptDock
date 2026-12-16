"""No network. Read exactly one previous probe journal, never app user data."""
import hashlib, json, plistlib, subprocess, sys, tempfile, uuid
from pathlib import Path
root=Path(__file__).resolve().parent

def inspect():
    runfile=Path(sys.argv[1]).expanduser().absolute()
    if runfile.name!='Run.plist' or not runfile.parent.name.startswith('pair-') or runfile.is_symlink():raise ValueError()
    run=plistlib.loads(runfile.read_bytes())['run']
    if uuid.UUID(run).hex!=run:raise ValueError()
    base=Path.home()/'Library/Containers/com.banghequ.PromptDock.Direct/Data/Library/Application Support/PDPairOnly'/run
    if not base.is_dir() or base.is_symlink():raise ValueError()
    files=list(base.glob('*/left/probe.json'))
    if len(files)!=1:raise ValueError()
    path=files[0]
    if path.resolve()!=path or path.stat().st_size>8000000:raise ValueError()
    d=json.loads(path.read_bytes())
    if d.get('zoneName')!='PDLiveProbe-'+hashlib.sha256(run.encode()).hexdigest():raise ValueError()
    step,pending,zone=d['step'],d['pending'],d['zoneReady']
    if type(step)!=int or type(pending)!=bool or type(zone)!=bool:raise ValueError()
    print('本机已记录建区成功回执：',zone,'；未记录不等于没有建区。')
    if step==0 and not pending and not d.get('systemFields'):print('示例未入队；按第 1 版写入顺序，本次未提交示例。')
    elif step==1 and pending:print('示例已本地入队；云端写入结果未知。')
    elif step==1 and not pending and d.get('systemFields'):print('本地已有服务器记录版本；仅凭此不能证明本次新写入。')
    else:print('进度与第 1 步不一致，不作结论。')
try:inspect()
except Exception:print('第一轮进度不可用或不唯一，是否写入未知。不要提权或扩大读取范围。')
with tempfile.TemporaryDirectory() as folder:
    exe=Path(folder)/'offline'
    subprocess.run(['xcrun','swiftc','-parse-as-library','-D','DEBUG','-D','PD_MAC_PAIR',str(root/'ProbeEngine.swift'),str(root/'AccountCases.swift'),'-o',str(exe)],check=True)
    subprocess.run([str(exe)],check=True)
