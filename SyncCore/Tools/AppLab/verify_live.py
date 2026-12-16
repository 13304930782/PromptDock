"""Verify live.sh archives independently: python3 verify_live.py output/Legacy"""
import base64
import hashlib
import json
import sys
from copy import deepcopy
from pathlib import Path
from uuid import UUID


def check(ok, message):
    if not ok:
        raise ValueError(message)


def unique(pairs):
    obj = dict(pairs)
    check(len(obj) == len(pairs), 'duplicate JSON key')
    return obj


def parse(raw):
    return json.loads(raw, object_pairs_hook=unique)


def read(file):
    return parse(file.read_bytes())


def data(value):
    return base64.b64decode(value, validate=True)


def b64(raw):
    return base64.b64encode(raw).decode()


def digest(raw):
    return b64(hashlib.sha256(raw).digest())


def unpack(value):
    return parse(data(value))


def rows(wire):
    result = {}
    for key, row in wire.items():
        if row == {'tombstone': {}}:
            result[key] = None
        else:
            value = unpack(row['live']['_0'])
            check(key.split(':')[1] == value['id'], 'row ID: ' + key)
            result[key] = value
    return result


def library(lib, swift=False):
    result = {}
    tables = dict(prompts='prompt', categories='category', tags='tag', versions='version',
                  smartCollections='collection', variableDefinitions='variable')
    for table, prefix in tables.items():
        for record in lib[table]:
            key = prefix + ':' + record['id']
            check(key not in result, 'duplicate ' + key)
            item = record.copy()
            if swift:  # origin uses Date's reference date; backups and wire use Unix seconds
                for field in ('createdDate', 'updatedDate', 'createdAt'):
                    if field in item:
                        item[field] += 978307200
            result[key] = item
    return result


def normalize(pair):
    for side in ('local', 'cloud'):
        pair[side]['history'].sort()
        pair[side]['origin'] = unpack(pair[side]['origin'])
    pair['pending'].sort()
    return pair


def records(items, wire, fields, blocked=()):
    check(items.keys() == wire.keys(), 'projected IDs')
    for key, value in rows(wire).items():
        item = items[key]
        payload = data(item['payload'])
        check((parse(payload) if payload else None) == value, 'payload ' + key)
        row = value or {}
        version = '' if key in blocked else fields.get(key, digest(payload))
        check(item == dict(id=key, title=row.get('title', row.get('name', '')),
                           text=row.get('content', row.get('name', '')), category=row.get('category', '分类'),
                           deleted=value is None, links=[], payload=item['payload'], version=version), 'record ' + key)


def apply(before, op):
    """Predict the durable image from the source record, not from the receipt."""
    after = deepcopy(before)
    local, key = op['local'], op['id']
    target = after['local' if local else 'cloud']
    image = target['origin']
    old = target['records'].get(key)
    remove = 'restore' in op['action']
    version = 'removed:3:' + old['version'] if remove else op['version']
    stamp = dict(version=version)
    if old:
        stamp['prior'] = old
    if remove:
        del target['records'][key]
    else:
        source = before['cloud' if local else 'local']['records'][key]
        target['records'][key] = dict(source, version=version)
    target['revision'] += 1
    target['history'] = sorted(set(target['history']) | {key})
    image['versions']['revision'] += 1
    image['versions']['stamps'][key] = stamp
    value = image['value']
    if local:
        prompts = value['library']['prompts']
        if remove:
            prompts.remove(next(p for p in prompts if 'prompt:' + p['id'] == key))
        else:
            row = unpack(source['payload'])
            for field in ('createdDate', 'updatedDate'):
                row[field] -= 978307200
            prompts.append(row)
            prompts.sort(key=lambda p: p['id'])
    else:
        stamp['priorCloudBytes'] = value['rows'][key]['live']['_0']
        value['rows'][key] = {'live': {'_0': source['payload']}}
        value['fields'][key] = b64(version.encode())
    return after


def journal(file):
    envelope = read(file)
    check(digest(data(envelope['body'])) == envelope['digest'], str(file))
    run = unpack(envelope['body'])
    for receipt in run['receipts']:
        normalize(receipt['actual'])
    return run


def validate_log(folder, fence, cut):
    name = folder.name
    logs = (folder / 'events.txt').read_text().splitlines()
    for file in ['app.log', 'input.log', 'script']:
        check((folder / file).is_file(), str(folder / file))
    bad = ('FAIL', 'forbidden', 'refused', 'pair.send', 'pair.receive', 'mock.', 'confirmed.', 'audit.network')
    check(not any(line.startswith(bad) for line in logs), 'transport or failure')
    if not fence:
        check(not any(line.startswith(('audit.write', 'audit.backup.write', 'audit.safety.write')) for line in logs), 'unexpected backup/write')
    requests = ['live.request.blocked=' + str(fence).lower()] * (2 if name == 'liveCancel' else 1)
    required = ['pair.init.' + name] + [f'live.disk.{stage}.queue=1.fence={str(fence).lower()}' for stage in ('entry', 'retry')]
    required += ['live.noTransfer', 'DONE'] + requests
    if not fence:
        required.append('live.approvedRead')
    if cut:
        required.extend([cut, 'live.error.interrupted'])
    elif not fence:
        required.append('live.page.gate' if name in ('liveCancel', 'liveReopen') else 'live.page.result')
        if name == 'liveDelete' and logs.count('live.page.result') == 2:
            required.append('live.page.result')  # pending first, then completed
    watched = ('pair.init.', 'live.disk.', 'live.request.', 'live.approvedRead', 'live.noTransfer', 'DONE', 'live.error.', 'live.cut', 'live.restoreCut')
    check([x for x in logs if x.startswith(watched) or x == required[-1]] == required, 'event sequence: ' + repr(logs))
    if fence:
        check(not any(x.startswith(('live.diff.', 'live.page.')) for x in logs), 'fence bypass')
    script = (folder / 'script').read_text().splitlines()
    if name == 'liveCancel':
        check(script.index('tap deny') < script.index('tap allow') < script.index('tap cancel') and 'tap execute' not in script, 'cancel')
    if name in ('liveReview', 'liveDelete'):
        check(script.index('tap approve.晨间计划') < script.index('tap execute'), 'missing deletion approval')


def summary(pair):
    return {side: {key: dict(title=r['title'], text=r['text'], version=r['version'], deleted=r['deleted'],
                             payloadSHA256=digest(data(r['payload']))) for key, r in pair[side]['records'].items()}
            for side in ('local', 'cloud')}


def verify(root):
    old, = root.glob('017-*-Legacy')
    local = library(read(old / 'probe-old-library.json'))
    ledger_bytes = (old / 'probe-old-journal.json').read_bytes()
    ledger = parse(ledger_bytes)
    rollback = (old / 'probe-old-rollback').read_bytes()
    trace = read(old / 'trace.json')[-1]
    check(trace['stage'] == 'old' and not trace['enabled'] and rows(trace['local']) == local, 'old disk')
    ids = {row['title']: key for key, row in local.items() if key.startswith('prompt:')}
    check(len(local) == 3 + sum(k.startswith('category:') for k in local) and
          {t: local[k]['content'] for t, k in ids.items()} == dict(A='a0', B='b0', C='c0'), 'old ABC')
    b = ids['B']
    check(rollback and not ledger.get('restoreFence') and rows(ledger['queue']) == {b: local[b]}, 'old queue/rollback')
    original = read(old / 'cloud.json')
    cloud = read(root / 'live-start.json')
    birth, = cloud['rows'].keys() - original['rows'].keys()
    morning = rows(cloud['rows'])[birth]
    check(birth not in local and birth not in ledger['remote'] and morning['title'] == '晨间计划' and
          morning['content'] == '列出今天最重要的三件事。', 'unexpected birth')
    for field in ('rows', 'fields'):
        check(cloud[field] == {**original[field], birth: cloud[field][birth]}, 'cloud seed ' + field)
    check(cloud['rows'].keys() == cloud['fields'].keys() and all(map(data, cloud['fields'].values())), 'cloud tags')
    changes = sorted([ids['A'], ids['C']])
    cloud_rows = rows(original['rows'])
    check(cloud_rows[b] is None and cloud_rows[ids['A']]['content'] == 'receipt-lost' and
          cloud_rows[ids['C']]['content'] == 'peer-update', 'peer fixture')
    timeline, saved, slots, archives = [], {}, {}, {}
    cuts = {'liveCut': 'live.cut', 'liveReview': 'live.restoreCut'}
    for step in ('liveCancel', 'liveCut', 'liveReview', 'liveDelete', 'livePush', 'liveReopen', 'liveFence'):
        print('Checking', step, flush=True)
        folder = root / step
        fence, cut = step == 'liveFence', cuts.get(step)
        validate_log(folder, fence, cut)
        check(read(folder / 'live-birth.json') == [birth], 'birth marker')
        disk = read(folder / f'disk-{step}-entry.json')
        retry = read(folder / f'disk-{step}-retry.json')
        check(unpack(disk['rows']) == unpack(retry['rows']) and disk['journal'] == retry['journal'] and
              disk['rollback'] == retry['rollback'], 'retry changed disk')
        on_disk = rows(unpack(disk['rows']))
        expected = dict(local)
        if step in ('liveReview', 'liveDelete'):
            expected[birth] = morning
        check(on_disk == expected, 'disk entry rows')
        persisted = unpack(disk['journal'])
        check(persisted['queue'] == ledger['queue'], 'queue B')
        if fence:  # This step deliberately performs a new whole-library restore before entry.
            guard = persisted['restoreFence']
            check(not guard['temporary'] and guard['original'] == guard['restored'] and len(data(guard['original'])) == 32, 'fence')
        else:
            check(data(disk['journal']) == ledger_bytes and data(disk['rollback']) == rollback, 'old journal/rollback')
        proofs = sorted(folder.glob(f'proof-{step}-*.json'))
        stages = [] if fence else ['compared']
        if step in ('liveReview', 'liveDelete', 'livePush'):
            stages.append('reconciled')
        if step == 'liveDelete':
            stages.append('reconciled')
        check([f.name for f in proofs] == [f'proof-{step}-{i}-{s}.json' for i, s in enumerate(stages, 1)], 'missing or extra proofs')
        pairs = [normalize(read(f)) for f in proofs]
        vault = folder / 'vault'
        if step == 'liveCancel':
            initial = current = pairs[0]
            check(not vault.exists() and current['pending'] == [b], 'cancel wrote vault or queue mismatch')
            instance = b64((root / 'instance').read_bytes())
            check(current['identity'] == 'offline-pair/' + old.name.split('-')[1] + '/' + instance, 'identity')
            for side in ('local', 'cloud'):
                value = current[side]
                check(value['complete'] and value['revision'] == 1 and birth not in value['history'] and
                      value['origin']['versions'] == dict(revision=1, stamps={}), 'initial ' + side)
            origin = current['local']['origin']['value']
            files = origin['files']
            check(library(origin['library'], True) == local and data(origin['journal']) == ledger_bytes and
                  data(files['rollback']) == rollback and files['instance'] == instance and
                  data(files['identity']) == (root / 'identity').read_bytes() and unpack(files['live-birth.json']) == [birth], 'local origin')
            check(current['cloud']['origin']['value'] == cloud, 'cloud origin')
            records(current['local']['records'], trace['local'], {})
            records(current['base'], ledger['remote'], ledger['fields'])
            blocked = {k for k, v in cloud_rows.items() if k != b and (v is None or k not in ledger['remote'])}
            records(current['cloud']['records'], cloud['rows'], cloud['fields'], blocked)
        before = current
        if pairs:
            check(pairs[0] == current, 'comparison changed or stale')
        if step in ('liveReview', 'liveDelete'):
            check(pairs[1] == current, 'reconciliation wrote data')
        if step in ('liveCut', 'liveReview', 'liveDelete', 'livePush'):
            run = journal(vault / 'journal.json')
            copies, ops = run['copies'], run['operations']
            token = copies['id']
            if step == 'liveDelete':
                check(ops == previous['operations'] and copies == previous['copies'], 'reauthorization replaced restore')
            else:
                check(token not in saved, 'reused backups')
                if saved:
                    archives[previous['copies']['id']] = previous
                saved[token] = copies
            backup = read(vault / (token + '-local.json'))
            backup['cloud'] = read(vault / (token + '-cloud.json'))
            check(normalize(backup) == current, 'before-image backups')
            restore = step in ('liveReview', 'liveDelete')
            targets = [birth] if restore else ([birth] if cut else []) + changes
            check([op['id'] for op in ops] == targets and not run['cancelled'], 'operation IDs')
            for op in ops:
                key = op['id']
                action = {'restore': {'deleting': True}} if restore else {'sync': {'_0': 'keepCloud' if key == birth else 'keepLocal'}}
                check(op['action'] == action and op['local'] == (key == birth) and op['key'] == ('local|' if restore else '') + key, 'operation')
                UUID(op['version'])
            check(run.get('intent') == (ops[0]['version'] if cut else None) and len(run['receipts']) == (0 if cut else len(ops)), 'intent/receipts')
            previous = deepcopy(run)
            if step == 'liveCut':
                # Post-save cut: the next launch, not an interrupted UI callback, proves the write.
                current = apply(current, ops[0])
                previous.update(cancelled=True, receipts=[dict(version=ops[0]['version'], actual=deepcopy(current))])
                del previous['intent']
            for op, receipt in zip(ops, run['receipts']):
                current = apply(current, op)
                check(receipt['version'] == op['version'] and receipt['actual'] == current, 'receipt ' + op['id'])
            if not cut:
                check(pairs[-1] == current, 'post-write proof')
        if step in ('liveReopen', 'liveFence'):
            check(journal(vault / 'journal.json') == previous, 'completed journal changed')
        for token, copies in saved.items():
            for side in ('local', 'cloud'):
                raw = (vault / f'{token}-{side}.json').read_bytes()
                check(digest(raw) == copies[side + 'Hash'], 'backup digest ' + side)
        for token, expected_run in archives.items():
            check(journal(vault / (token + '-journal.json')) == expected_run, 'archived receipts ' + token)
        for side in ('local', 'cloud'):
            version_file = folder / f'live-{side}-versions.json'
            if before[side] != current[side]:
                slots[side] = read(version_file)
                check(slots[side][-1]['versions'] == current[side]['origin']['versions'], 'durable versions ' + side)
            if side in slots:
                check(read(version_file) == slots[side], 'unexpected version write')
            else:
                check(not version_file.exists(), 'premature version write')
        check(read(folder / 'cloud.json') == current['cloud']['origin']['value'], 'raw cloud rows/tags')
        written = [birth] if step in ('liveCut', 'liveDelete') else changes if step == 'livePush' else []
        timeline.append(dict(step=step, entryIDs=sorted(on_disk), queue=[b], fence=fence, retryUnchanged=True,
                             rollbackSHA256=digest(data(disk['rollback'])), cut=cut, proofs=stages,
                             writtenIDs=written, writes=len(written), pendingRemoval='晨间计划' if step == 'liveReview' else None,
                             entryPromptCount=sum(k.startswith('prompt:') for k in on_disk),
                             vaultIDs=[] if not saved else targets, receipts=0 if not saved else len(run['receipts']),
                             localRevision=current['local']['revision'], cloudRevision=current['cloud']['revision']))
    return dict(before=summary(initial), after=summary(current), chronology=timeline, birth={birth: morning},
                cloudTagsBefore=cloud['fields'], cloudTagsAfter=current['cloud']['origin']['value']['fields'],
                pushed=changes, queued=b, journalSHA256=digest(ledger_bytes), transportEvents=0)


if __name__ == '__main__':
    root = Path(sys.argv[1])
    report = root / 'live-evidence.json'
    report.unlink(missing_ok=True)
    evidence = verify(root)
    report.write_text(json.dumps(evidence, ensure_ascii=False, indent=2, sort_keys=True) + '\n')
    print('Verified:', report)
