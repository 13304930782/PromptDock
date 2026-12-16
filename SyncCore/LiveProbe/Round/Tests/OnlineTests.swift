// Swift interpreter, isolated temporary files and local CKRecord values only.
import Foundation
import SwiftData
import CloudKit

func expect(_ condition: Bool, line: UInt = #line) { precondition(condition, "line \(line)") }
func rejects<T>(_ action: () throws -> T, line: UInt = #line) {
    do { _ = try action(); fatalError("unexpected success at \(line)") } catch {}
}
@MainActor func exercise() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let p = root.appendingPathComponent("first.store"), m = root.appendingPathComponent("second.store")
    let fields = Data([1,2,3])
    var ids = Set<UUID>()
    do {
        let first = try SingleStore(url: p, scope: "fixture")
        let second = try SingleStore(url: m, scope: "fixture")
        try first.setCursor(Data([11])); try second.setCursor(Data([22]))
        for index in 1...3 {
            let create = try first.save(nil, title: "出行 \(index)", body: "写一份清单")
            let id = create.id
            expect(ids.insert(id).inserted)
            expect(first.pending == [create])
            let record = try SingleWire.record(first.entry(id)!)
            let decoded = try SingleWire.decode(record)
            expect(decoded == create)
            for bad in [CKRecord(recordType: "Other", recordID: record.recordID),
                        CKRecord(recordType: Lab.type, recordID: CKRecord.ID(recordName: create.name)),
                        CKRecord(recordType: Lab.type, recordID: CKRecord.ID(recordName: "wrong", zoneID: SingleWire.zone))] {
                bad["payload"] = record["payload"]
                rejects { try SingleWire.decode(bad) }
            }
            expect(try !first.receive(create, fields: fields))
            try first.acknowledge(create, sent: nil, fields: fields)
            expect(first.pending == [create])
            try first.acknowledge(create, sent: create, fields: fields)
            expect(try second.receive(decoded, fields: fields))
            expect(try !second.receive(decoded, fields: fields))
            let edited = try second.save(id, title: "出行更新 \(index)", body: "按天列出清单")
            expect(edited.id == id && edited.value.createdDate == create.value.createdDate)
            expect(edited.value.category == create.value.category && edited.value.isFavorite == create.value.isFavorite)
            expect(edited.value.updatedDate >= create.value.updatedDate)
            expect(second.pending == [edited])
            try second.acknowledge(edited, sent: create, fields: fields)
            try second.acknowledge(edited, sent: edited, fields: fields)
            let update = CKRecord(recordType: Lab.type, recordID: record.recordID)
            update["payload"] = try JSONEncoder().encode(edited)
            expect(try first.receive(SingleWire.decode(update), fields: fields))
            expect(try !first.receive(decoded, fields: fields))
            expect(try !first.receive(edited, fields: fields))
            let rows = try ModelContext(first.library).fetch(FetchDescriptor<Prompt>())
            expect(rows.count == index && rows.contains { PromptValue($0) == edited.value })
            print("PASS native SwiftData round trip \(index): create, wire, edit, ID, fields, duplicate, stale, ack")
        }
        rejects { try first.save(UUID(), title: "Missing", body: "Not a create") }
        let current = try first.save(nil, title: "First", body: "Pending")
        let next = try first.save(current.id, title: "Second", body: "Pending")
        try first.acknowledge(current, sent: current, fields: fields)
        expect(first.pending == [next])
    }
    do {
        let first = try SingleStore(url: p, scope: "fixture")
        let second = try SingleStore(url: m, scope: "fixture")
        expect(first.cursor == Data([11]) && second.cursor == Data([22]))
        expect(first.pending.count == 1 && first.pending.first?.value.title == "Second" && second.pending.isEmpty)
        for id in ids {
            let left = try first.find(id)!, right = try second.find(id)!
            expect(PromptValue(left) == PromptValue(right) && left.content == "按天列出清单")
        }
        let versions = try second.library.mainContext.fetch(FetchDescriptor<PromptVersion>())
        expect(versions.count == 3)
        let custom = Prompt(title: "保留字段", category: "旅行", content: "一", isFavorite: true)
        first.library.mainContext.insert(custom)
        try first.library.mainContext.save()
        let changed = try first.save(custom.id, title: "新标题", body: "二")
        expect(changed.value.isFavorite && changed.value.category == "旅行" && changed.value.createdDate == custom.createdDate)
    }
    rejects { try SingleStore(url: p, scope: "wrong") }
    print("PASS disk reopen, cursor, pending, stale ID, versions, custom category and favorite")
}
enum ConflictPath: CaseIterable { case different, same, identical, sheet, staleSheet, consecutive }
@MainActor func conflict(_ path: ConflictPath) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("local.store")
    let peer = try SingleStore(url: root.appendingPathComponent("peer.store"), scope: "fixture")
    let seed = try peer.save(nil, title: "Base", body: "Original")
    let id = seed.id
    try peer.acknowledge(seed, sent: seed, fields: Data([1]))
    let same = path == .same || path == .staleSheet
    let identical = path == .identical
    let sheet = path == .sheet || path == .staleSheet
    var remote = try peer.save(id, title: "Server", body: "Original")
    var tag = Data([2])
    try peer.acknowledge(remote, sent: remote, fields: tag)
    let localTitle = same ? "Local" : identical ? "Server" : "Base"
    let localBody = same || identical ? "Original" : "Edited"
    let needsSend = !same && !identical
    func check(_ store: SingleStore) throws {
        let rows = try ModelContext(store.library).fetch(FetchDescriptor<Prompt>())
        expect(rows.count == 1 && rows.first?.id == id && rows.first?.title == remote.value.title && rows.first?.content == localBody)
        expect(store.entry(id)?.fields == tag && store.pending.count == (needsSend ? 1 : 0))
        let history = try store.library.mainContext.fetch(FetchDescriptor<PromptVersion>())
        expect(history.filter { $0.title == "Local" && $0.promptID == id }.count == (same ? 1 : 0))
    }
    do {
        let store = try SingleStore(url: url, scope: "fixture")
        try store.receive(seed, fields: Data([1]))
        if sheet { try store.receive(remote, fields: tag) }
        let sent = try store.saveDraft(seed.value, title: localTitle, body: localBody)
        if !sheet {
            if path == .consecutive {
                _ = try store.save(id, title: "Base", body: "Edited")
            }
            try store.receive(remote, fields: tag, rejected: sent)
            try store.acknowledge(sent, sent: sent, fields: Data([99]))
            if path == .consecutive {
                for index in 3...12 {
                    let previous = store.pending.first!
                    remote = try peer.save(id, title: "Remote \(index)", body: "Original")
                    tag = Data([UInt8(index)])
                    try peer.acknowledge(remote, sent: remote, fields: tag)
                    try store.receive(remote, fields: tag, rejected: previous)
                    try store.acknowledge(previous, sent: previous, fields: Data([100]))
                    expect(try !store.receive(remote, fields: tag))
                    try check(store)
                }
            }
        }
        try check(store)
    }
    let reopened = try SingleStore(url: url, scope: "fixture")
    expect(try !reopened.receive(seed, fields: Data([1])))
    expect(try !reopened.receive(remote, fields: tag))
    try check(reopened)
    let other = try reopened.save(nil, title: "Other", body: "Alive")
    try reopened.acknowledge(other, sent: other, fields: Data([5]))
    expect(try peer.receive(other, fields: Data([5])))
    if let pending = reopened.pending.first {
        expect(pending.revision > remote.revision && pending.id == id)
        try peer.receive(pending, fields: Data([42]))
        try reopened.acknowledge(pending, sent: pending, fields: Data([42]))
        try reopened.acknowledge(pending, sent: pending, fields: Data([43]))
        expect(reopened.entry(id)?.fields == Data([42]))
    }
    expect(reopened.pending.isEmpty && reopened.entry(id)?.change == peer.entry(id)?.change)
    print("PASS automatic merge \(path): history, one row, restart, replay, unrelated send, convergence")
}

@MainActor func offlineRestart() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    func open(_ name: String) throws -> SingleStore {
        try SingleStore(url: root.appendingPathComponent(name), scope: "fixture")
    }
    let shared: UUID, other: UUID
    let leftDraft: PromptChange, rightDraft: PromptChange
    do {
        let left = try open("left.store"), right = try open("right.store")
        let seed = try left.save(nil, title: "Base", body: "Original")
        let separate = try left.save(nil, title: "Other", body: "Original")
        shared = seed.id; other = separate.id
        for item in left.pending {
            try left.acknowledge(item, sent: item, fields: Data([1]))
            expect(try right.receive(item, fields: Data([1])))
        }
        expect(left.pending.isEmpty && right.pending.isEmpty)
        leftDraft = try left.save(shared, title: "Left draft", body: "Original")
        rightDraft = try right.save(shared, title: "Right draft", body: "Body draft")
    }
    do {
        let left = try open("left.store"), right = try open("right.store")
        expect(left.pending == [leftDraft] && right.pending == [rightDraft])
        let accepted = try left.save(shared, title: "Left final", body: "Original")
        let disputed = try right.save(shared, title: "Right final", body: "Right body")
        let separate = try right.save(other, title: "Other", body: "Delivered")

        // Left's upload wins the title. Hold its receipt until the merged retry arrives.
        expect(left.pending == [accepted])
        let batch = right.pending.sorted { $0.id == shared && $1.id != shared }
        expect(batch == [disputed, separate])
        for sent in batch {
            if sent.id == shared {
                expect(try right.receive(accepted, fields: Data([2]), rejected: sent))
                try right.acknowledge(rightDraft, sent: rightDraft, fields: Data([99]))
                expect(right.entry(shared)?.fields == Data([2]))
            } else {
                expect(try left.receive(sent, fields: Data([3])))
                try right.acknowledge(sent, sent: sent, fields: Data([3]))
            }
        }
        expect(right.pending.count == 1 && right.pending.first?.id == shared)
        for retry in right.pending {
            expect(retry.revision > disputed.revision)
            expect(try left.receive(retry, fields: Data([4])))
            try left.acknowledge(accepted, sent: accepted, fields: Data([2]))
            try right.acknowledge(retry, sent: retry, fields: Data([4]))
            expect(try !right.receive(accepted, fields: Data([2])))
            expect(try !left.receive(retry, fields: Data([4])))
        }
        expect(left.pending.isEmpty && right.pending.isEmpty)
    }
    let left = try open("left.store"), right = try open("right.store")
    for store in [left, right] {
        expect(store.pending.isEmpty)
        let context = ModelContext(store.library)
        let rows = try context.fetch(FetchDescriptor<Prompt>())
        expect(rows.count == 2 && Set(rows.map(\.id)) == [shared, other])
        expect(rows.contains { $0.id == shared && $0.title == "Left final" && $0.content == "Right body" })
        expect(rows.contains { $0.id == other && $0.title == "Other" && $0.content == "Delivered" })
        expect(store.entry(shared)?.fields == Data([4]) && store.entry(other)?.fields == Data([3]))
        let versions = try context.fetch(FetchDescriptor<PromptVersion>()).filter { $0.promptID == shared }
        let draft = store === left ? leftDraft : rightDraft
        expect(versions.filter { $0.title == draft.value.title && $0.content == draft.value.content }.count == 1)
        if store === right {
            expect(versions.filter { $0.title == "Right final" && $0.content == "Right body" }.count == 1)
        }
    }
    for id in [shared, other] { expect(left.entry(id)?.change == right.entry(id)?.change) }
    print("PASS two offline restarts: pending drain, unrelated delivery, delayed receipts, merged fields and history")
}

func permissions() throws {
    for side in [Lab.Side.mac, .phone] {
        let mac = side == .mac
        let bundle = "com.banghequ.PromptDock." + (mac ? "Direct" : "SyncLab")
        let push = mac ? "com.apple.developer.aps-environment" : "aps-environment"
        let environment = "com.apple.developer.icloud-container-environment"
        var ent: [String: Any] = ["com.apple.developer.team-identifier":"DRTX2F64JT",
            (mac ? "com.apple.application-identifier" : "application-identifier"):"DRTX2F64JT." + bundle,
            "com.apple.developer.icloud-services":["CloudKit"], "com.apple.developer.icloud-container-identifiers":[Lab.container],
            environment:"Development", push:"development"]
        if mac { ent["com.apple.security.app-sandbox"] = true; ent["com.apple.security.network.client"] = true }
        try Lab.validate(ent, bundle: bundle, side: side)
        rejects { try Lab.validate(ent, bundle: "com.banghequ.PromptDock", side: side) }
        for key in ent.keys {
            var bad = ent; bad[key] = nil
            rejects { try Lab.validate(bad, bundle: bundle, side: side) }
        }
        for key in [environment, push] {
            var bad = ent; bad[key] = key == push ? "production" : "Production"
            rejects { try Lab.validate(bad, bundle: bundle, side: side) }
        }
    }
    print("PASS simulated permissions on both platforms")
}
func diagnostics() {
    let id = CKRecord.ID(recordName: "fixture")
    let detail = NSError(domain: "CKErrorDomain", code: 7, userInfo: [CKErrorRetryAfterKey: 0.5])
    let error = NSError(domain: "CKErrorDomain", code: 2, userInfo: [CKErrorRetryAfterKey: 3,
        CKPartialErrorsByItemIDKey: [id: detail], NSLocalizedDescriptionKey: "sensitive"])
    let line = Diagnostic.describe(error, item: id)
    expect(line.contains("CKErrorDomain 2") && line.contains("CKErrorDomain 7"))
    expect(line.contains("3 秒") && line.contains("0.5 秒") && !line.contains("sensitive") && !line.contains("fixture"))
    print("PASS partial error, integer/fractional retry and redaction")
}
try MainActor.assumeIsolated {
    try exercise()
    try offlineRestart()
    for path in ConflictPath.allCases { try conflict(path) }
}
try permissions()
diagnostics()
