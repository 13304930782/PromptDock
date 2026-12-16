"""Builder-only helper for upgrade.sh. Instrument transient copies of Pair.swift only."""
import hashlib
import json
from pathlib import Path
import plistlib
import sys


# Leave the coordinator, offline boundary, backups and model code unmodified.
# Return before Pair's enabled check and DailyRows initialization, including on new.
SNAPSHOT = r'''
        func snapshot(_ stage: String) throws {
            let root = LabRecord.root
            let reader = ModelContext(context.container)
            let library = try BackupService.makeBackup(in:reader)
            let prefix = "probe-" + stage + "-"
            func saveFile(_ data:Data, _ name:String) throws {
                try data.write(to:root.appendingPathComponent(prefix + name),options:.withoutOverwriting)
            }
            try saveFile(BackupService.encode(library), "library.json")
            try saveFile(ledger(), "journal.json")
            let domain = "invalid.offline." + device + ".pair"
            let values = prefs.persistentDomain(forName:domain) ?? [:]
            try saveFile(PropertyListSerialization.data(fromPropertyList:values, format:.xml, options:0), "prefs.plist")
            let rollback = root.appendingPathComponent("isolated-" + device + "/rollback")
            let exists = FileManager.default.fileExists(atPath:rollback.path)
            if exists { try saveFile(Data(contentsOf:rollback), "rollback") }
            log("snapshot.\(stage).build=BUILD.rollback=\(exists).optIn=\(prefs.bool(forKey:"cloudSync.optIn.v1"))")
            try record(stage,context,cloud)
        }
'''
OLD = r'''
        if ["Control","Legacy","Edit"].contains(step) {
            try require(!sync.enabled && !prefs.bool(forKey:"cloudSync.optIn.v1") && sync.labStore == nil,"not disabled")
            try check(final)
            try snapshot("before")
            switch step {
            case "Legacy": try perform(.restore)
            case "Edit":
                try edit("A","a0"); try edit("C","c0"); try add("B","b0")
                context.delete(try row("D")); context.delete(try row("E"))
                try context.save()
            default: break
            }
            try snapshot("old")
            try check(step == "Control" ? final : ["A":"a0","B":"b0","C":"c0"])
            try require(!sync.enabled && !prefs.bool(forKey:"cloudSync.optIn.v1") && sync.labStore == nil,"unexpected startup")
            return
        }
'''
NEW = r'''
        let stage = step == "probe" ? "new" : step
        try require(["new","veto","relaunch"].contains(stage), "expected upgrade probe")
        func off(_ value: LibrarySync) throws {
            try require(!value.enabled && value.phase == .off && !value.busy && value.labStore == nil, "unexpected startup")
        }
        try off(sync)
        let initial = SwitchGuard.read()
        try require(initial == (stage == "relaunch" ? .disabled : .legacyUntrusted), "wrong switch state")
        try snapshot(stage + "Entry")
        if stage == "veto" {
            sync.disable()
            try require(!sync.failed && SwitchGuard.read() == .disabled, "veto not persisted")
        }
        // Exercise a stale true without writing it to the suite or touching the fixture.
        final class StaleDefaults: UserDefaults {
            override func bool(forKey key: String) -> Bool { key == "cloudSync.optIn.v1" || super.bool(forKey:key) }
        }
        let stale = LibrarySync(daily:true, defaults:StaleDefaults(), directory:LabRecord.root,
                                factory:{ LabRecord.forbidden("transport") })
        for coordinator in [sync, stale] {
            try off(coordinator)
            mergeAuthorized = true
            coordinator.enable(context)
            mergeAuthorized = false
            coordinator.networkChanged(true)
            coordinator.syncNow(context)
            try off(coordinator)
        }
        try snapshot(stage)
        let pending = try SixStore.replacementPending(context)
        log("probe.replacementPending=\(pending).restoreBlocked=\(sync.restoreBlocked)")
        log("switch.\(stage).initial=\(initial.rawValue).effective=false.staleTrueBlocked=true")
        return
'''


def prepare(work):
    lab = Path('SyncCore/Tools/AppLab')
    for build, src in [('old', Path('oldsrc')), ('new', Path('.'))]:
        dest = work / build
        paths = [Path('SyncCore/Tools/Offline/Boundary.swift')]
        for folder in ['Mobile', 'PromptDock', lab]:
            paths.extend(p.relative_to(src) for p in (src / folder).rglob('*.swift'))
        digest = hashlib.sha256()
        for path in sorted(paths, key=str):
            data = (src / path).read_bytes()
            digest.update(str(path).encode() + b'\0' + hashlib.sha256(data).digest())
            target = dest / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        # Hash of sorted 8af6159 paths and Swift bytes, before instrumentation.
        if build == 'old' and digest.hexdigest() != '6a7919a7bf314c8b12b114c51d786cce6749ae7dc446ee4119a9f8e6b00b1ee5':
            raise ValueError('oldsrc Swift tree does not match 8af6159: ' + digest.hexdigest())
        Path('output', build + '-sources.sha256').write_text(digest.hexdigest() + '\n')
        pair = dest / lab / 'Pair.swift'
        text = pair.read_text()
        anchor = '        func disabled() throws {'
        if text.count(anchor) != 1:
            raise ValueError('unexpected Pair.swift')
        code = SNAPSHOT.replace('BUILD', build)
        if build == 'old':
            text = text.replace(anchor, code + OLD + anchor)
            seed = '            try add("D","d0"); try context.save()'
            if text.count(seed) != 1:
                raise ValueError('missing seed capture point')
            text = text.replace(seed, '''            let seeded = try BackupService.makeBackup(in:ModelContext(context.container))
            try BackupService.encode(seeded).write(to:LabRecord.root.appendingPathComponent("probe-seed.json"),options:.withoutOverwriting)
''' + seed)
            marker = '        try cloud.persist()\n    }'
            if text.count(marker) != 1:
                raise ValueError('missing peer capture point')
            text = text.replace(marker, '        if step == "whileOff" { try snapshot("peer") }\n' + marker)
        else:
            # Do not even compile Pair's scenario actions into the new probe.
            text = text.split(anchor)[0] + code + NEW + '    }\n}\n#endif\n'
        pair.write_text(text)


def summarize(out, mode):
    seed, = out.glob('001-*/probe-seed.json')
    seeded = json.loads(seed.read_bytes())['prompts']
    result = {'mode': mode, 'seedIDs': {p['title']:p['id'] for p in seeded}}
    states = {}
    probes = [(18, 'new'), (19, 'veto'), (20, 'relaunch')]
    entries = [(n, stage + 'Entry') for n, stage in probes]
    for step, stage in [(16, 'peer'), (17, 'before'), (17, 'old')] + entries + probes:
        folder, = out.glob(f'{step:03d}-*')
        prefix = folder / ('probe-' + stage + '-')
        def file(name):
            return Path(str(prefix) + name)
        def sha(name):
            return hashlib.sha256(file(name).read_bytes()).hexdigest() if file(name).exists() else None
        journal = json.loads(file('journal.json').read_bytes())
        library = json.loads(file('library.json').read_bytes())
        rows = {k: sorted(library[k], key=lambda row: row['id']) for k in (
            'prompts', 'categories', 'versions', 'tags', 'smartCollections', 'variableDefinitions')}
        prompts = rows['prompts']
        prefs = plistlib.loads(file('prefs.plist').read_bytes())
        states[stage] = dict(rows=rows, prefs=prefs, journal=sha('journal.json'), rollback=sha('rollback'),
                             checkpoint=hashlib.sha256((folder / 'PrivateSync-v1.json').read_bytes()).hexdigest())
        result[stage] = dict(prompts={p['title']:p['content'] for p in prompts},
                             ids={p['title']:p['id'] for p in prompts},
                             prefs=prefs, queue=journal['queue'], fence=journal.get('restoreFence') is not None,
                             journalSHA256=sha('journal.json'), rollbackSHA256=sha('rollback'))
    for start, end in [('before', 'old'), ('old', 'new')]:
        result[start + 'To' + end.title()] = {key + 'Changed':value != states[end][key]
                                                for key, value in states[start].items()}
    result['new']['matchesSeedIDs'] = result['new']['ids'] == result['seedIDs']
    result['new']['rollbackExists'] = states['new']['rollback'] is not None
    opt = 'cloudSync.optIn.v1'
    for _, stage in probes:
        trace = json.loads(next(out.glob(f'*-{stage if stage != "new" else "probe"}/trace.json')).read_bytes())
        result[stage]['staleOptIn'] = states[stage]['prefs'].get(opt) is True
        result[stage]['effectiveSync'] = trace[-1]['enabled']
        result[stage]['unchangedDuringProbe'] = states[stage + 'Entry'] == states[stage]
    report = json.dumps(result, indent=2, sort_keys=True, default=str)
    (out / 'summary.json').write_text(report + '\n')
    print(mode, report)
    def without_opt_in(state):
        return dict(state, prefs={k:v for k,v in state['prefs'].items() if k != opt})
    for _, stage in probes:
        if (result[stage]['effectiveSync'] or not result[stage]['unchangedDuringProbe'] or
                without_opt_in(states['old']) != without_opt_in(states[stage])):
            raise ValueError('unexpected startup or persistent changes: ' + stage + '; see summary.json')


if __name__ == '__main__':
    if sys.argv[1] == 'prepare':
        prepare(Path(sys.argv[2]))
    elif sys.argv[1] == 'summarize':
        summarize(Path(sys.argv[2]), sys.argv[3])
