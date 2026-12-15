import CryptoKit
import Foundation

/// Standalone backups only. The mutable pointer is published after all blocks exist.
@MainActor
enum BackupTree {
    struct Plan {
        let root: Data
        let blocks: [String: Data]
    }

    private static let format = "cuegrove.backup.tree.v1"
    private static let fanout = 16
    private static let byteLimit = 32 * 1024 * 1024
    private static let rowLimit = 200_000
    private enum Failure: Error { case invalid, tooLarge }
    private typealias Backup = PromptDockBackup

    private struct Pointer: Codable {
        let format: String
        let digest: String
    }

    private struct Manifest: Codable {
        let formatVersion: Int
        let createdAt: Date
        let appVersion: String
        let tables: [Table]
    }

    private struct Table: Codable {
        let count: Int
        let digest: String?
    }

    // The case tag and the record's UUID both participate in its content hash.
    private enum Row: Codable, Equatable {
        case prompt(Backup.PromptRecord)
        case category(Backup.CategoryRecord)
        case version(Backup.VersionRecord)
        case tag(Backup.TagRecord)
        case collection(Backup.SmartCollectionRecord)
        case variable(Backup.VariableDefinitionRecord)
    }

    static func digest(_ data: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func valid(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try JSONDecoder().decode(type, from: data)
        guard try encode(value) == data else { throw Failure.invalid }
        return value
    }

    static func recognizes(_ data: Data) -> Bool {
        guard data.count <= 256, let pointer = try? JSONDecoder().decode(Pointer.self, from: data) else { return false }
        return pointer.format == format
    }

    static func plan(_ value: CloudLibrary) throws -> Plan {
        let backup = value.library
        // Never silently drop tombstones, copy provenance or unredacted defaults.
        guard CloudLibrary(library: backup) == value else { throw Failure.invalid }
        _ = try value.materialized(over: backup)
        var blocks = [String: Data]()
        var remaining = byteLimit
        var rowsLeft = rowLimit
        func store(_ data: Data) throws -> String {
            guard data.count <= remaining else { throw Failure.tooLarge }
            remaining -= data.count
            let key = digest(data)
            guard blocks.updateValue(data, forKey: key) == nil else { throw Failure.invalid }
            return key
        }

        // Separate ordered trees preserve the export exactly. An edit replaces one
        // row and one small reference list per level, never neighboring row bodies.
        func table<T>(_ records: [T], _ wrap: (T) -> Row) throws -> Table {
            guard records.count <= rowsLeft else { throw Failure.tooLarge }
            rowsLeft -= records.count
            var keys = try records.map { record in
                let row = wrap(record)
                let data = try encode(row)
                guard data.count <= remaining else { throw Failure.tooLarge }
                guard try decode(Row.self, from: data) == row else { throw Failure.invalid }
                return try store(data)
            }
            while keys.count > 1 {
                var parents = [String]()
                for i in stride(from: 0, to: keys.count, by: fanout) {
                    let children = keys[i..<min(i + fanout, keys.count)]
                    parents.append(try store(encode(Array(children))))
                }
                keys = parents
            }
            return Table(count: records.count, digest: keys.first)
        }

        let tables = try [
            table(backup.prompts, Row.prompt), table(backup.categories, Row.category),
            table(backup.versions, Row.version), table(backup.tags, Row.tag),
            table(backup.smartCollections, Row.collection), table(backup.variableDefinitions, Row.variable)
        ]
        let manifest = Manifest(formatVersion: backup.formatVersion, createdAt: backup.createdAt,
                                appVersion: backup.appVersion, tables: tables)
        let data = try encode(manifest)
        guard try decode(Manifest.self, from: data).createdAt == backup.createdAt else { throw Failure.invalid }
        let root = try encode(Pointer(format: format, digest: store(data)))
        guard root.count <= remaining else { throw Failure.tooLarge }
        return Plan(root: root, blocks: blocks)
    }

    private struct Request {
        let key: String
        let table: Int
        let count: Int
        // Maximum rows below this node. Even a partial last chunk has the same
        // height as its siblings, so breadth-first fetches retain record order.
        let capacity: Int
    }

    static func load(_ root: Data, fetch: ([String]) async throws -> [String: Data]) async throws -> CloudLibrary {
        guard root.count <= 256 else { throw Failure.invalid }
        let pointer = try decode(Pointer.self, from: root)
        guard pointer.format == format, valid(pointer.digest) else { throw Failure.invalid }
        var remaining = byteLimit - root.count
        var seen = Set<String>()
        func verified(_ keys: [String]) async throws -> [String: Data] {
            for key in keys {
                guard valid(key), seen.insert(key).inserted else { throw Failure.invalid }
            }
            let blocks = try await fetch(keys)
            guard blocks.count == keys.count else { throw Failure.invalid }
            for key in keys {
                guard let data = blocks[key], !data.isEmpty, data.count <= remaining,
                      digest(data) == key else { throw Failure.invalid }
                remaining -= data.count
            }
            return blocks
        }

        let first = try await verified([pointer.digest])
        guard let data = first[pointer.digest] else { throw Failure.invalid }
        let manifest = try decode(Manifest.self, from: data)
        guard manifest.tables.count == 6 else { throw Failure.invalid }
        var backup = Backup(formatVersion: manifest.formatVersion, createdAt: manifest.createdAt,
                            appVersion: manifest.appVersion, prompts: [], categories: [])
        var level = [Request]()
        var rowsLeft = rowLimit
        for (index, table) in manifest.tables.enumerated() {
            guard (0...rowsLeft).contains(table.count), (table.count == 0) == (table.digest == nil) else {
                throw Failure.invalid
            }
            rowsLeft -= table.count
            guard let key = table.digest else { continue }
            var capacity = 1
            while capacity < table.count { capacity *= fanout }
            level.append(Request(key: key, table: index, count: table.count, capacity: capacity))
        }

        while !level.isEmpty {
            let blocks = try await verified(level.map(\.key))
            var next = [Request]()
            for node in level {
                guard let data = blocks[node.key] else { throw Failure.invalid }
                if node.capacity > 1 {
                    guard data.count <= fanout * 68 else { throw Failure.invalid }
                    let keys = try decode([String].self, from: data)
                    let width = node.capacity / fanout
                    guard keys.count == (node.count + width - 1) / width else { throw Failure.invalid }
                    for (i, key) in keys.enumerated() {
                        next.append(Request(key: key, table: node.table,
                                            count: min(width, node.count - i * width), capacity: width))
                    }
                    continue
                }
                switch (node.table, try decode(Row.self, from: data)) {
                case (0, .prompt(let row)): backup.prompts.append(row)
                case (1, .category(let row)): backup.categories.append(row)
                case (2, .version(let row)): backup.versions.append(row)
                case (3, .tag(let row)): backup.tags.append(row)
                case (4, .collection(let row)): backup.smartCollections.append(row)
                case (5, .variable(let row)) where row.defaultValue.isEmpty: backup.variableDefinitions.append(row)
                default: throw Failure.invalid
                }
            }
            level = next
        }
        let value = CloudLibrary(library: backup)
        _ = try value.materialized(over: backup)
        return value
    }
}
