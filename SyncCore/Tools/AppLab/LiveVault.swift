#if REVIEW_LIVE
import Foundation
import CryptoKit

/// Disposable AppLab only. MainActor serializes access to the journal in this process.
@MainActor final class LiveVault {
    typealias Failure = RVault.Failure
    typealias Fault = RVault.Fault
    var fault: Fault?
    var now: () -> Date = Date.init

    private struct LocalCopy: Codable {
        let local: RSide
        let base: [String: RItem]
        let identity: String
        let pending: Set<String>
    }
    private struct Copies: Codable {
        let id: UUID
        let localHash: Data
        let cloudHash: Data
    }
    private enum Action: Codable {
        case sync(RChoice)
        case restore(value: RItem?, deleting: Bool)
    }
    private struct Operation: Codable {
        let key: String
        let id: String
        let local: Bool
        let action: Action
        let version: UUID
    }
    private struct Receipt: Codable {
        let version: UUID
        let actual: RPair
    }
    private struct Run: Codable {
        let copies: Copies
        let operations: [Operation]
        var receipts: [Receipt] = []
        // Before image = last receipt or verified backups; after = immutable operation applied to it.
        var intent: UUID?
        var cancelled = false
        var expires: Date
        var active: Bool { !cancelled && receipts.count < operations.count }
    }
    private struct Envelope: Codable {
        let body: Data
        let digest: Data
    }

    private let store: LiveStore
    private let root = LabRecord.root.appendingPathComponent("live-vault", isDirectory: true)
    private var file: URL { root.appendingPathComponent("journal.json") }
    private var observed: Data?
    private var run: Run?
    // A persisted plan is evidence, never permission to dispatch after a restart or error.
    private var authorized: UUID?

    init(store: LiveStore) throws {
        self.store = store
        try refresh()
    }

    var active: Bool { run?.active == true }
    var completed: [String] {
        guard let run else { return [] }
        return run.operations.prefix(run.receipts.count).map(\.key)
    }
    var remaining: [String] {
        guard let run else { return [] }
        return run.operations.dropFirst(run.receipts.count).map(\.key)
    }
    var operations: [String: RChoice] {
        var result = [String: RChoice]()
        for op in run?.operations ?? [] {
            if case .sync(let choice) = op.action { result[op.key] = choice }
        }
        return result
    }
    var isRestore: Bool {
        guard let op = run?.operations.first, case .restore = op.action else { return false }
        return true
    }
    var restoreDeletes: Set<String> {
        var result = Set<String>()
        for op in run?.operations ?? [] {
            if case .restore(_, true) = op.action { result.insert(op.key) }
        }
        return result
    }

    private func hash(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func persist(_ bytes: Data, at url: URL) throws {
        do {
            try bytes.write(to: url, options: .atomic)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.synchronize()
            guard try Data(contentsOf: url) == bytes else { throw Failure.unverified }
        } catch { throw Failure.unverified }
    }

    private func journalBytes() throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile && observed == nil {
            return nil
        } catch { throw Failure.unverified }
    }

    private func refresh() throws {
        guard let bytes = try journalBytes() else { return }
        let token = hash(bytes)
        guard token != observed else { return }
        authorized = nil
        let decoder = JSONDecoder()
        guard let box = try? decoder.decode(Envelope.self, from: bytes), hash(box.body) == box.digest,
              let next = try? decoder.decode(Run.self, from: box.body), !next.operations.isEmpty,
              next.receipts.count <= next.operations.count,
              next.intent == nil || (next.active && next.intent == next.operations[next.receipts.count].version)
        else { throw Failure.unverified }
        run = next
        observed = token
    }

    private func checkJournal() throws {
        guard try journalBytes().map({ hash($0) }) == observed else { throw Failure.stale }
    }

    private func save(_ next: Run) throws {
        try checkJournal()
        let encoder = JSONEncoder()
        let body = try encoder.encode(next)
        let bytes = try encoder.encode(Envelope(body: body, digest: hash(body)))
        try persist(bytes, at: file)
        run = next
        observed = hash(bytes)
    }

    func read() throws -> RPair {
        try refresh()
        return try store.read()
    }

    private func url(_ id: UUID, local: Bool) -> URL {
        root.appendingPathComponent(id.uuidString + (local ? "-local.json" : "-cloud.json"))
    }

    private func verify(_ copies: Copies) throws -> RPair {
        guard let a = try? Data(contentsOf: url(copies.id, local: true)), hash(a) == copies.localHash,
              let b = try? Data(contentsOf: url(copies.id, local: false)), hash(b) == copies.cloudHash,
              let local = try? JSONDecoder().decode(LocalCopy.self, from: a),
              let cloud = try? JSONDecoder().decode(RSide.self, from: b) else { throw Failure.backupInvalid }
        return RPair(local: local.local, cloud: cloud, base: local.base, identity: local.identity, pending: local.pending)
    }

    func backup() throws -> RPair {
        try checkJournal()
        guard let run else { throw Failure.unverified }
        return try verify(run.copies)
    }

    private func start(_ pair: RPair, _ ops: [Operation]) throws {
        guard !ops.isEmpty else { return }
        let local = LocalCopy(local: pair.local, base: pair.base, identity: pair.identity, pending: pair.pending)
        let a = try JSONEncoder().encode(local), b = try JSONEncoder().encode(pair.cloud)
        let copies = Copies(id: UUID(), localHash: hash(a), cloudHash: hash(b))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let badA = fault == .badLocalBackup, badB = fault == .badCloudBackup
        if badA || badB { fault = nil }
        try persist(badA ? Data() : a, at: url(copies.id, local: true))
        try persist(badB ? Data() : b, at: url(copies.id, local: false))
        guard try verify(copies) == pair else { throw Failure.backupInvalid }
        try checkJournal()
        if let run, let bytes = try journalBytes() {
            try persist(bytes, at: root.appendingPathComponent(run.copies.id.uuidString + "-journal.json"))
        }
        guard try store.read() == pair else { throw Failure.stale }
        try save(Run(copies: copies, operations: ops, expires: now().addingTimeInterval(900)))
        authorized = copies.id
    }

    func begin(snapshot: RPair, confirmed: [String: RChoice], confirmDeletes: Bool) throws {
        try checkJournal()
        guard !active, try store.read() == snapshot else { throw Failure.stale }
        let rows = RPlan.rows(snapshot).filter { confirmed[$0.id] != nil }
        guard rows.count == confirmed.count else { throw Failure.invalidSelection }
        func priority(_ row: RDiff) -> Int {
            guard row.kind == .addition else { return 2 }
            return confirmed[row.id] == .keepCloud ? 0 : 1
        }
        let ordered = rows.sorted { (priority($0), $0.id) < (priority($1), $1.id) }
        let ops = try ordered.map { row -> Operation in
            guard let choice = confirmed[row.id], row.choices.contains(choice),
                  !snapshot.pending.contains(row.id),
                  confirmDeletes || (choice != .deleteLocal && choice != .deleteCloud)
            else { throw Failure.invalidSelection }
            return Operation(key: row.id, id: row.id, local: choice == .keepCloud || choice == .deleteLocal,
                             action: .sync(choice), version: UUID())
        }
        try start(snapshot, ops)
    }

    func beginRestore(snapshot: RPair, original: RPair, keys: Set<String>, confirmDeletes: Bool) throws {
        try checkJournal()
        guard let previous = run, !previous.active, try verify(previous.copies) == original,
              try expected(previous) == snapshot, try store.read() == snapshot else { throw Failure.stale }
        // Only reverse the side and ID of an actual receipt, never an incidental metadata diff.
        let written = previous.operations.prefix(previous.receipts.count)
        let ops = try keys.sorted().map { key -> Operation in
            guard let op = written.first(where: { ($0.local ? "local|" : "cloud|") + $0.id == key }),
                  !original.pending.contains(op.id) else { throw Failure.invalidSelection }
            let value = (op.local ? original.local : original.cloud).records[op.id]
            let deleting = value?.deleted != false
            guard !deleting || confirmDeletes else { throw Failure.invalidSelection }
            let restore = Operation(key: key, id: op.id, local: op.local,
                                    action: .restore(value: value, deleting: deleting), version: UUID())
            _ = try applying(restore, to: snapshot)
            return restore
        }
        try start(snapshot, ops)
    }

    func reauthorizeRestore(snapshot: RPair, keys: Set<String>, confirmDeletes: Bool) throws {
        authorized = nil
        try reconcile()
        guard var next = run, next.active, isRestore, try expected(next) == snapshot,
              try store.read() == snapshot else { throw Failure.stale }
        guard keys == Set(remaining), confirmDeletes || keys.isDisjoint(with: restoreDeletes)
        else { throw Failure.invalidSelection }
        next.expires = now().addingTimeInterval(900)
        try save(next)
        authorized = next.copies.id
    }

    private func applying(_ op: Operation, to pair: RPair) throws -> RPair {
        var side = op.local ? pair.local : pair.cloud
        guard side.revision < Int.max, !pair.pending.contains(op.id) else { throw Failure.invalidSelection }
        switch op.action {
        case .sync(let choice):
            do { return try RPlan.applying(choice, id: op.id, to: pair, version: op.version.uuidString) }
            catch { throw Failure.invalidSelection }
        case .restore(let value, let deleting):
            let current = side.records[op.id]
            guard value != current, deleting == (value?.deleted != false), !deleting || current?.deleted == false,
                  [value, current].compactMap({ $0 }).allSatisfy({ $0.id == op.id && !$0.version.isEmpty && $0.links.isEmpty }),
                  side.complete || (op.id.hasPrefix("prompt:") && value?.deleted == false && current?.deleted == false && value?.category == current?.category),
                  !side.records.values.contains(where: { !$0.deleted && $0.links.contains(op.id) })
            else { throw Failure.invalidSelection }
            side.records[op.id] = value
            side.records[op.id]?.version = op.version.uuidString
            side.history.insert(op.id)
            side.revision += 1
            var next = pair
            if op.local { next.local = side } else { next.cloud = side }
            return next
        }
    }

    private func matches(_ op: Operation, before: RPair, after: RPair, actual: RPair) -> Bool {
        actual != before && actual.identity == before.identity && actual.pending == before.pending &&
            store.matches(before: before, after: after, actual: actual, id: op.id, local: op.local)
    }

    private func expected(_ journal: Run) throws -> RPair {
        var pair = try verify(journal.copies)
        for (op, receipt) in zip(journal.operations, journal.receipts) {
            guard op.version == receipt.version,
                  matches(op, before: pair, after: try applying(op, to: pair), actual: receipt.actual)
            else { throw Failure.unverified }
            pair = receipt.actual
        }
        return pair
    }

    /// Read only from the stores. An outstanding intent permits one specific transition, not a retry.
    func reconcile() throws {
        authorized = nil
        try checkJournal()
        guard var next = run else { return }
        let before = try expected(next), actual = try store.read()
        guard next.intent != nil else {
            guard actual == before else { throw Failure.stale }
            return
        }
        let op = next.operations[next.receipts.count]
        if actual != before {
            guard matches(op, before: before, after: try applying(op, to: before), actual: actual)
            else { throw Failure.unverified }
            next.receipts.append(Receipt(version: op.version, actual: actual))
        }
        next.intent = nil
        try save(next)
    }

    private func cut(_ marker: String, event: String) throws {
        guard FileManager.default.fileExists(atPath: LabRecord.root.appendingPathComponent(marker).path) else { return }
        Lab.log(event)
        throw Failure.interrupted
    }

    func step() throws -> Bool {
        do {
            try checkJournal()
            guard var next = run, next.active else { return true }
            guard authorized == next.copies.id, next.intent == nil, now() < next.expires else { throw Failure.expired }
            let before = try expected(next), op = next.operations[next.receipts.count]
            guard try store.read() == before else { throw Failure.stale }
            let after = try applying(op, to: before)
            next.intent = op.version
            try save(next)
            if case .restore(_, true) = op.action { try cut("restore-cut", event: "live.restoreCut") }
            guard try store.read() == before else { throw Failure.stale }
            guard now() < next.expires else { throw Failure.expired }
            try store.write(before: before, after: after, id: op.id, local: op.local)
            try cut("live-cut", event: "live.cut")
            if fault == .afterWrite { fault = nil; throw Failure.interrupted }
            let actual = try store.read()
            guard matches(op, before: before, after: after, actual: actual) else { throw Failure.unverified }
            next.receipts.append(Receipt(version: op.version, actual: actual))
            next.intent = nil
            try save(next)
            if !next.active { authorized = nil }
            return !next.active
        } catch {
            authorized = nil
            throw error
        }
    }

    // The synthetic vault's whole-pair test injection must never reach the live adapter.
    func simulateExternalChange(_ pair: RPair) throws { throw Failure.invalidSelection }

    func cancel() throws {
        authorized = nil
        try checkJournal()
        if run?.intent != nil { try reconcile() }
        guard var next = run, next.active else { return }
        next.cancelled = true
        try save(next)
    }
}
#endif
