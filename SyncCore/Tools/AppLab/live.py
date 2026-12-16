import base64,json,uuid,sys,hashlib
from pathlib import Path
# Old completed offline restore with one independently queued prompt B. We never lift this hold.
def seed(work):
    pair=work/'old/SyncCore/Tools/AppLab/Pair.swift'
    s=pair.read_text();anchor='            try snapshot("old")'
    assert s.count(anchor)==1
    pair.write_text(s.replace(anchor,'''            let queued = try row("B")
            let key="prompt:" + queued.id.uuidString
            let existing=try context.fetch(FetchDescriptor<ProbeJournal>())[0]
            var object=try JSONSerialization.jsonObject(with:existing.payload) as! [String:Any]
            let fresh=try LegacyProjection.project(CloudLibrary(library:BackupService.makeBackup(in:context)))
            try require(fresh[key] != nil, "queued row")
            object["queue"]=try JSONSerialization.jsonObject(with:JSONEncoder().encode([key:fresh[key]!]))
            existing.payload=try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]);try context.save()
'''+anchor))
def birth(root):
    p=root/'cloud.json';c=json.loads(p.read_bytes());key='prompt:'+str(uuid.uuid4()).upper()
    assert key not in c['rows'];text=next(r['live']['_0'] for k,r in c['rows'].items() if k.startswith('prompt:') and 'live' in r)
    t=json.loads(base64.b64decode(text));t.update(id=key[7:],title='晨间计划',content='列出今天最重要的三件事。')
    def b(x):return base64.b64encode(x).decode()
    c['rows'][key]={'live':{'_0':b(json.dumps(t,ensure_ascii=False,separators=(',',':'),sort_keys=True).encode())}};c['fields'][key]=b(str(uuid.uuid4()).encode());p.write_text(json.dumps(c));(root/'live-birth.json').write_text(json.dumps([key]))
if __name__=='__main__':globals()[sys.argv[1]](Path(sys.argv[2]))
