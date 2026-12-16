#if REVIEW_PANEL
import Foundation
import CryptoKit

/// Synthetic files only. All access to a root is through this process.
final class RVault {
    enum Failure: Error { case stale, invalidSelection, unverified, expired, interrupted, backupInvalid }
    enum Fault { case badLocalBackup, badCloudBackup, afterWrite }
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
        case restore(local: Bool, value: RItem?)
    }
    private struct Operation: Codable {
        let key: String
        let id: String
        let version: String
        let action: Action
    }
    private struct Run: Codable {
        let copies: Copies
        let operations: [Operation]
        let expires: Date
        // The prefix of immutable versioned operations is the receipt ledger.
        var cursor = 0
        var cancelled = false
        var active: Bool { !cancelled && cursor < operations.count }
    }
    private struct State: Codable {
        var pair: RPair
        var run: Run?
    }
    private struct Envelope: Codable {
        let bytes: Data
        let digest: Data
    }

    private static let lock = NSLock()
    private let root: URL
    private var file: URL { root.appendingPathComponent("review-state.json") }
    private var observed: Data?
    private var run: Run?
    var restoreDeletes:Set<String> {Self.lock.withLock {
        Set((run?.operations ?? []).compactMap { op -> String? in
            if case .restore(_,let value)=op.action,value?.deleted != false { return op.key };return nil
        })
    }}
    var active: Bool { Self.lock.withLock { run?.active == true } }
    var completed: [String] {
        Self.lock.withLock { guard let run else { return [] }; return run.operations.prefix(run.cursor).map(\.key) }
    }
    var remaining: [String] {
        Self.lock.withLock { guard let run else { return [] }; return run.operations.dropFirst(run.cursor).map(\.key) }
    }

    init(root: URL, seed: RPair) throws {
        self.root = root
        try Self.lock.withLock {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                _ = try load(refresh: true)
            } else {
                try save(State(pair: seed))
            }
        }
    }

    // Only the receipt-backed prefix counts as complete. Reopening does not submit anything.
    func reconcile() throws {
        try Self.lock.withLock {
            let state = try load()
            if let journal = state.run { _ = try validated(journal,current:state.pair) }
        }
    }
    var operations: [String:RChoice] { Self.lock.withLock {
        var result = [String:RChoice]()
        for op in run?.operations ?? [] { if case .sync(let choice) = op.action { result[op.key] = choice } }
        return result
    } }
    private func hash(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func load(refresh: Bool = false) throws -> State {
        let bytes = try Data(contentsOf: file)
        let token = hash(bytes)
        guard refresh || token == observed else { throw Failure.stale }
        let box = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard hash(box.bytes) == box.digest else { throw Failure.unverified }
        let state = try JSONDecoder().decode(State.self, from: box.bytes)
        if let journal = state.run, !(0...journal.operations.count).contains(journal.cursor) {
            throw Failure.unverified
        }
        observed = token
        run = state.run
        return state
    }

    private func persist(_ bytes: Data, at url: URL) throws {
        try bytes.write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func save(_ state: State) throws {
        let body = try JSONEncoder().encode(state)
        let bytes = try JSONEncoder().encode(Envelope(bytes: body, digest: hash(body)))
        try persist(bytes, at: file)
        observed = hash(bytes)
        run = state.run
    }

    func read() throws -> RPair { try Self.lock.withLock { try load(refresh: true).pair } }

    private func copyURL(_ id: UUID, local: Bool) -> URL {
        root.appendingPathComponent(id.uuidString + (local ? "-local.json" : "-cloud.json"))
    }

    private func verify(_ copies: Copies) throws -> RPair {
        let a = try Data(contentsOf: copyURL(copies.id, local: true))
        let b = try Data(contentsOf: copyURL(copies.id, local: false))
        guard hash(a) == copies.localHash, hash(b) == copies.cloudHash else { throw Failure.backupInvalid }
        let saved = try JSONDecoder().decode(LocalCopy.self, from: a)
        let cloud = try JSONDecoder().decode(RSide.self, from: b)
        return RPair(local: saved.local, cloud: cloud, base: saved.base, identity: saved.identity, pending: saved.pending)
    }

    func backup() throws -> RPair {
        try Self.lock.withLock {
            guard let journal = try load().run else { throw Failure.unverified }
            return try verify(journal.copies)
        }
    }

    private func start(_ pair: RPair, _ ops: [Operation]) throws {
        guard !ops.isEmpty else { return }
        let local = LocalCopy(local: pair.local, base: pair.base, identity: pair.identity, pending: pair.pending)
        let a = try JSONEncoder().encode(local)
        let b = try JSONEncoder().encode(pair.cloud)
        let copies = Copies(id: UUID(), localHash: hash(a), cloudHash: hash(b))
        let badA = fault == .badLocalBackup, badB = fault == .badCloudBackup
        if badA || badB { fault = nil }
        try persist(badA ? Data() : a, at: copyURL(copies.id, local: true))
        try persist(badB ? Data() : b, at: copyURL(copies.id, local: false))
        guard try verify(copies) == pair else { throw Failure.backupInvalid }
        let journal = Run(copies: copies, operations: ops, expires: now().addingTimeInterval(900))
        try save(State(pair: pair, run: journal))
    }

    func begin(snapshot: RPair, confirmed: [String: RChoice], confirmDeletes: Bool) throws {
        try Self.lock.withLock {
            let state = try load()
            guard state.pair == snapshot, state.run?.active != true else { throw Failure.stale }
            let rows = RPlan.rows(snapshot)
            let ops = try confirmed.keys.sorted().map { id -> Operation in
                guard let choice = confirmed[id], let row = rows.first(where: { $0.id == id }),
                      row.choices.contains(choice) || row.automatic == choice,
                      confirmDeletes || (choice != .deleteLocal && choice != .deleteCloud)
                else { throw Failure.invalidSelection }
                return Operation(key: id, id: id, version: UUID().uuidString, action: .sync(choice))
            }
            try start(snapshot, ops)
        }
    }

    func beginRestore(snapshot: RPair, original: RPair, keys: Set<String>, confirmDeletes: Bool) throws {
        try Self.lock.withLock {
            let state = try load()
            guard state.pair == snapshot, let previous = state.run, !previous.active,
                  try validated(previous, current: snapshot) == original else { throw Failure.stale }
            let ops = try keys.sorted().map { key -> Operation in
                let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0] == "local" || parts[0] == "cloud", !parts[1].isEmpty
                else { throw Failure.invalidSelection }
                let local = parts[0] == "local", id = String(parts[1])
                let side = local ? snapshot.local : snapshot.cloud
                let value = (local ? original.local : original.cloud).records[id]
                let current = side.records[id]
                guard !snapshot.pending.contains(id), !original.pending.contains(id),
                      (side.complete || (value?.deleted == false && current?.deleted == false && id.hasPrefix("prompt:") && value?.category == current?.category)), current != value, value == nil || value?.id == id,
                      confirmDeletes || value?.deleted == false || current?.deleted != false,
                      value?.links.isEmpty != false, current?.links.isEmpty != false,
                      !side.records.values.contains(where: { !$0.deleted && $0.links.contains(id) })
                else { throw Failure.invalidSelection }
                return Operation(key: key, id: id, version: UUID().uuidString, action: .restore(local: local, value: value))
            }
            try start(snapshot, ops)
        }
    }

    private func applying(_ op: Operation, to pair: RPair) throws -> RPair {
        switch op.action {
        case .sync(let choice):
            let local = choice == .keepCloud || choice == .deleteLocal
            guard (local ? pair.local : pair.cloud).revision < Int.max else { throw Failure.invalidSelection }
            return try RPlan.applying(choice, id: op.id, to: pair, version: op.version)
        case .restore(let local, let value):
            var next = pair
            var side = local ? pair.local : pair.cloud
            guard side.revision < Int.max else { throw Failure.invalidSelection }
            side.records[op.id] = value
            side.records[op.id]?.version = op.version
            side.history.insert(op.id)
            side.revision += 1
            if local { next.local = side } else { next.cloud = side }
            return next
        }
    }

    // Replay in memory only. Never infer success from a matching title or content.
    private func validated(_ journal: Run, current: RPair) throws -> RPair {
        let original = try verify(journal.copies)
        var expected = original
        for op in journal.operations.prefix(journal.cursor) { expected = try applying(op, to: expected) }
        guard expected == current else { throw Failure.stale }
        return original
    }

    func step() throws -> Bool {
        try Self.lock.withLock {
            let state = try load()
            guard var journal = state.run, journal.active else { return true }
            _ = try validated(journal, current: state.pair)
            guard now() < journal.expires else { throw Failure.expired }
            let pair = try applying(journal.operations[journal.cursor], to: state.pair)
            journal.cursor += 1
            try save(State(pair: pair, run: journal))
            if fault == .afterWrite { fault = nil; throw Failure.interrupted }
            return !journal.active
        }
    }

    func cancel() throws {
        try Self.lock.withLock {
            var state = try load()
            guard state.run?.active == true else { return }
            state.run?.cancelled = true
            try save(state)
        }
    }

    func simulateExternalChange(_ pair: RPair) throws {
        try Self.lock.withLock {
            var state = try load(refresh: true)
            state.pair = pair
            try save(state)
        }
    }
}
#endif
