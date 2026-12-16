#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation

/// Concurrent changes relative to one shared baseline, not a log of sequential revisions.
struct PromptDelta: Equatable {
    typealias Record = PromptDockBackup.PromptRecord

    static func encode(_ record: Record) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(record)
    }

    enum Change {
        case save(Record), delete(UUID)

        static func decode(id: UUID, payload: Data) throws -> Change {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let row = try decoder.decode(Record.self, from: payload)
            guard row.id == id else { throw CocoaError(.fileReadCorruptFile) }
            return .save(row)
        }
    }

    private let base: [UUID: Record]
    private var variants: [UUID: [Record]] = [:]
    private(set) var live: [UUID: Record]
    private(set) var deleted: Set<UUID> = []
    private(set) var recovery: [UUID: [Record]] = [:]

    init(_ records: [Record]) {
        base = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        live = base
    }

    mutating func apply(_ changes: [Change]) {
        for change in changes {
            switch change {
            case .delete(let id):
                deleted.insert(id)
                live[id] = nil
                recovery[id] = variants[id]
            case .save(let row):
                let id = row.id
                guard row != base[id], variants[id]?.contains(row) != true else { continue }
                var rows = variants[id] ?? []
                rows.append(row)
                rows.sort { a, b in
                    if a.updatedDate != b.updatedDate { return a.updatedDate > b.updatedDate }
                    if a.createdDate != b.createdDate { return a.createdDate > b.createdDate }
                    if a.content != b.content { return a.content > b.content }
                    if a.title != b.title { return a.title > b.title }
                    if a.category != b.category { return a.category > b.category }
                    return a.isFavorite && !b.isFavorite
                }
                variants[id] = rows
                if deleted.contains(id) {
                    recovery[id] = rows
                    continue
                }
                // Recompute from original variants so a merged timestamp never wins a later tie.
                var result = rows[0]
                if let original = base[id] {
                    for key in [\Record.title, \Record.category, \Record.content] {
                        let edited = rows.first { $0[keyPath: key] != original[keyPath: key] }
                        result[keyPath: key] = (edited ?? original)[keyPath: key]
                    }
                    if rows.contains(where: { $0.isFavorite != original.isFavorite }) {
                        result.isFavorite = !original.isFavorite
                    }
                }
                live[id] = result
                let lost = rows.filter { candidate in
                    guard let original = base[id] else { return candidate != result }
                    return [\Record.title, \Record.category, \Record.content].contains { key in
                        candidate[keyPath: key] != original[keyPath: key] && candidate[keyPath: key] != result[keyPath: key]
                    }
                }
                recovery[id] = lost.isEmpty ? nil : lost
            }
        }
    }
}
#endif
