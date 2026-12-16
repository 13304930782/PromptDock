#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation

// Canonical, table-scoped rows. Device-only defaults never enter the journal.
enum LegacyProjection {
    enum Row: Hashable, Codable {
        case live(Data)
        case tombstone
    }
    typealias Records = [String: Row]

    // Read-only view of the private tombstone wire format. The six live row
    // payloads alone cannot recover deletions, copy sources or prompt hashes.
    private struct Deletions: Decodable {
        struct Key: Decodable {
            let table: String
            let id: UUID
        }
        let deleted: [Key]
    }

    private static var rowEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    static func project(_ snapshot: CloudLibrary) throws -> Records {
        let encoder = rowEncoder
        let wire = try encoder.encode(snapshot)
        let deletions = try JSONDecoder().decode(Deletions.self, from: wire)
        // Validate the full snapshot, including references and live/deleted
        // collisions, without supplying any device-local variable defaults.
        var empty = snapshot.library
        empty.variableDefinitions = []
        let backup = try snapshot.materialized(over: empty)
        var result: Records = [:]
        func add<T: Codable>(_ table: String, _ rows: [T], id: KeyPath<T, UUID>) throws {
            for row in rows {
                let payload = try encoder.encode(row)
                result["\(table):\(row[keyPath: id].uuidString)"] = .live(payload)
            }
        }
        try add("category", backup.categories, id: \.id)
        try add("prompt", backup.prompts, id: \.id)
        try add("version", backup.versions, id: \.id)
        try add("tag", backup.tags, id: \.id)
        try add("collection", backup.smartCollections, id: \.id)
        try add("variable", backup.variableDefinitions, id: \.id)
        for key in deletions.deleted {
            result["\(key.table):\(key.id.uuidString)"] = .tombstone
        }
        return result
    }

    static func projectPending(_ rows: [UUID: PromptDockBackup.PromptRecord]) throws -> Records {
        let encoder = rowEncoder
        var result = Records()
        for (id, row) in rows {
            guard row.id == id else { throw CocoaError(.coderInvalidValue) }
            result["prompt:" + id.uuidString] = .live(try encoder.encode(row))
        }
        return result
    }

    #if DEBUG
    // Opaque revision tags identify snapshots, not an ordering. Remember row
    // versions too: a new tag need not mean every old row changed. Retention
    // is intentionally unbounded for this small, synthetic experiment.
    struct Migration: Codable, Equatable {
        var records: Records = [:]
        private(set) var seenRevisions: Set<String> = []
        private(set) var seenVersions: [String: Set<Row>] = [:]
        private(set) var quarantined: [String: Records] = [:]

        mutating func ingest(backup data: Data, revision: String) throws {
            try ingest(CloudLibrary(library: BackupService.decode(data)), revision: revision)
        }

        mutating func ingest(_ snapshot: CloudLibrary, revision: String) throws {
            guard !seenRevisions.contains(revision) else { return }
            let incoming = try LegacyProjection.project(snapshot)
            // Only new IDs seed automatically. Preserve divergent edits and
            // explicit delete conflicts for review; absence is not a delete.
            for (key, row) in incoming {
                guard seenVersions[key, default: []].insert(row).inserted else { continue }
                if let current = records[key] {
                    if current != row { quarantined[revision, default: [:]][key] = row }
                } else {
                    records[key] = row
                }
            }
            seenRevisions.insert(revision)
        }
    }
    #endif
}
#endif
