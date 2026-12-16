# Convert synthetic artifacts only. Complete originals and the new overlay are both part of a backup.
import sys,base64,json,hashlib
from pathlib import Path
def encode(b):return base64.b64encode(b).decode()
def data(x):return json.dumps(x,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def convert(path, device,case):
 p,=path.glob('018-*');j=json.loads((p/'probe-new-journal.json').read_bytes());cl=json.loads((p/'cloud.json').read_bytes());local=json.loads((p/'trace.json').read_bytes())[0]['local']; assert not j.get('restoreFence') and j['scope'].endswith('offline-pair')
 def items(rows,fields):
  result={}
  for key,r in rows.items():
   raw=base64.b64decode(r['live']['_0']) if 'live' in r else b''; t=json.loads(raw or b'{}');result[key]=dict(id=key,title=t.get('title',t.get('name','')),text=t.get('content',t.get('name','')),category=t.get('category','分类'),payload=encode(raw),version=fields.get(key,hashlib.sha256(raw).hexdigest()),deleted=not raw,links=[])
  return result
 def side(rows,fields,files):return dict(records=items(rows,fields),history=sorted(set(rows)|set(j['remote'])),complete=False,origin=encode(data({f:encode((p/f).read_bytes()) for f in files})),revision=1)
 pair=dict(identity='isolated/offline-pair/'+device+'/'+case+'/'+j['dailyJournal'].__str__(),pending=list(j['queue']),base=items(j['remote'],j['fields']),local=side(local,{},['probe-new-library.json','probe-new-journal.json','probe-new-rollback','PrivateSync-v1.json','probe-new-prefs.plist']),cloud=side(cl['rows'],cl['fields'],['cloud.json']))
 Path(__file__).with_name('Examples').joinpath(device+case+'.json').write_bytes(data(pair))
for device in ['phone','mac']:
 for case in ['Control','Legacy','Edit']: convert(Path(sys.argv[1],device+'-old',case),device,case)
