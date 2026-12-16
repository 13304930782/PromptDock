#if PAIR_LAB || (REOPEN_LAB && OFFLINE_APP)
import Foundation

@MainActor final class PairCloud {
    private struct Snapshot: Codable {
        let rows: SixStore.Rows
        let fields: [String: Data]
    }

    private let url = LabRecord.root.appendingPathComponent("cloud.json")
    private(set) var rows: SixStore.Rows = [:]
    private var fields: [String: Data] = [:]

    init() throws {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard Set(snapshot.rows.keys) == Set(snapshot.fields.keys),
              snapshot.fields.values.allSatisfy({ !$0.isEmpty }) else { throw SixStore.Problem.inconsistent }
        rows = snapshot.rows
        fields = snapshot.fields
    }

    func send(_ store: SixStore, loseReceipt: Bool = false) throws {
        try store.capture()
        let outgoing = store.sendable
        Lab.log("pair.send.ids=" + outgoing.keys.sorted().joined(separator: ","))
        var accepted: SixStore.Rows = [:]
        var rejected: SixStore.Rows = [:]
        var recovered: [String] = []
        var next = rows
        var tags = fields
        for (id, row) in outgoing {
            if let current = rows[id] {
                if current == row {
                    // Exact replay: return the existing receipt, never mint another tag.
                    recovered.append(id)
                    accepted[id] = current
                    continue
                }
                guard store.state.remote[id] == current, store.state.fields[id] == fields[id] else {
                    rejected[id] = current
                    continue
                }
            } else if store.state.remote[id] != nil || store.state.fields[id] != nil {
                // Deletes are rows too; a missing known base is not a create.
                Lab.log("pair.send.missing-base.id=" + id)
                throw SixStore.Problem.stale
            }
            next[id] = row
            tags[id] = Data(UUID().uuidString.utf8)
            accepted[id] = row
        }

        // Land successful writes before delivering (or dropping) their receipts.
        if next != rows {
            try write(Snapshot(rows: next, fields: tags))
            rows = next
            fields = tags
        }
        if !accepted.isEmpty {
            let ids = accepted.keys.sorted().joined(separator: ",")
            if loseReceipt {
                Lab.log("pair.receipt.lost.ids=" + ids)
            } else {
                try store.acknowledge(accepted, fields: fields.filter { accepted[$0.key] != nil })
                Lab.log("pair.receipt.ack.ids=" + ids)
                if !recovered.isEmpty {
                    Lab.log("pair.receipt.recovered.ids=" + recovered.sorted().joined(separator: ","))
                }
            }
        }
        // As with a failed conditional save, let SixStore handle the winning rows.
        if !rejected.isEmpty {
            Lab.log("pair.receive.stale.ids=" + rejected.keys.sorted().joined(separator: ","))
            try store.receive(rejected, fields: fields.filter { rejected[$0.key] != nil })
        }
    }

    func pull(_ store: SixStore) throws {
        Lab.log("pair.receive.pull.ids=" + rows.keys.sorted().joined(separator: ","))
        try store.receive(rows, fields: fields)
    }

    func persist() throws {
        try write(Snapshot(rows: rows, fields: fields))
    }

    private func write(_ snapshot: Snapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }
}
#endif

#if REOPEN_LAB && OFFLINE_APP
@MainActor final class PairReviewBridge: ReviewBridge {
    private let session: DailyRows
    init(session: DailyRows) { self.session = session }

    func flush() async throws {
        let store = session.store
        let cloud = try PairCloud()
        try store.capture()
        try Lab.record("beforePull", session.context, cloud, store)
        try cloud.pull(store)
        try Lab.record("beforeSend", session.context, cloud, store)
        try cloud.send(store)
        try Lab.record("afterSend", session.context, cloud, store)
    }

    func verifyMissing(_ keys: Set<String>) async throws -> Set<String> {
        try Task.checkCancellation()
        return try PairCloud().verifyMissing(keys, in: session.store)
    }
}

private extension PairCloud {
    func verifyMissing(_ keys: Set<String>, in store: SixStore) throws -> Set<String> {
        let found = rows.filter { keys.contains($0.key) }
        if !found.isEmpty {
            try store.receive(found, fields: fields.filter { keys.contains($0.key) })
        }
        return keys.subtracting(found.keys)
    }
}
#endif
