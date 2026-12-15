#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation
import CryptoKit
import CloudKit
import SwiftData

extension SixStore {
    typealias PromptRow = PromptDockBackup.PromptRecord

    static func decode<T: Decodable>(_ type: T.Type, from row: Row) throws -> T {
        guard case let .live(data) = row else { throw Problem.missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(type, from: data)
    }

    static func encoded<T: Encodable>(_ value: T) throws -> Row {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return .live(try encoder.encode(value))
    }

    static func prompt(_ row: Row, key: String) throws -> PromptRow? {
        guard row != .tombstone else { return nil }
        let value = try decode(PromptRow.self, from: row)
        guard key == "prompt:" + value.id.uuidString else { throw Problem.inconsistent }
        return value
    }

    // Metadata clocks are not editing intentions. Prefer the exact server
    // bytes when already converged, so an echo does not schedule a new write.
    static func mergePrompt(key: String, base: Row?, local: Row, server: Row) throws -> Row? {
        let left = try prompt(local, key: key), right = try prompt(server, key: key)
        let old = try base.flatMap { try prompt($0, key: key) }
        func same(_ a: PromptRow, _ b: PromptRow) -> Bool {
            a.title == b.title && a.category == b.category && a.content == b.content && a.isFavorite == b.isFavorite
        }
        if local == server { return server }
        guard let left, let right else {
            if let old, let survivor = left ?? right, same(old, survivor) { return .tombstone }
            return nil
        }
        if same(left, right) { return server }
        guard let old else { return nil }
        if same(left, old) { return server }
        if same(right, old) { return local }
        func pick<T: Equatable>(_ field: KeyPath<PromptRow, T>) -> T? {
            let a = left[keyPath: field], b = right[keyPath: field], ancestor = old[keyPath: field]
            if a == b || a == ancestor { return b }
            return b == ancestor ? a : nil
        }
        guard let title = pick(\.title), let category = pick(\.category),
              let content = pick(\.content), let favorite = pick(\.isFavorite) else { return nil }
        var result = right
        result.title = title; result.category = category
        result.content = content; result.isFavorite = favorite
        if same(result, right) { return server }
        result.updatedDate = max(left.updatedDate, right.updatedDate)
        return try encoded(result)
    }

    // Remember displaced CAS identities, not an ordering of opaque tags. A
    // repeated old save callback must not roll the base back after a decision.
    private static func identity(_ fields: Data) -> Data {
        // System-field archives may encode the same tag differently. Tests
        // and the offline transport use their own opaque byte identities.
        if fields.starts(with: "bplist".utf8),
           let decoder = try? NSKeyedUnarchiver(forReadingFrom: fields) {
            decoder.requiresSecureCoding = true
            defer { decoder.finishDecoding() }
            if let tag = CKRecord(coder: decoder)?.recordChangeTag {
                return Data(SHA256.hash(data: Data(tag.utf8)))
            }
        }
        return Data(SHA256.hash(data: fields))
    }

    static func rememberFields(_ data: Data?, for key: String, in next: inout Ledger) {
        if let previous = next.fields[key], previous != data {
            let old = identity(previous)
            if let data, identity(data) == old { return }
            if next.retiredFields == nil { next.retiredFields = [:] }
            next.retiredFields?[key, default: []].insert(old)
        }
        next.fields[key] = data
    }

    static func retired(_ data: Data?, for key: String, in next: Ledger) -> Bool {
        guard let data, let retired = next.retiredFields?[key] else { return false }
        return retired.contains(identity(data))
    }

    // Daily transport supplies verified records, not a snapshot. Keep each
    // incoming server row separate from any merge result until validation and
    // SwiftData save both succeed. A deferred row blocks writes for that ID.
    func receiveDaily(_ rows: Rows, fields: [String:Data]) throws {
        var next = state
        for (key, row) in rows {
            let tag = fields[key]
            if Self.retired(tag, for: key, in: next) { continue }
            let prior = next.rivals?[key]
            if next.remote[key] == row, prior == nil, next.deferred[key] == nil, next.conflicts[key] == nil {
                if let tag { Self.rememberFields(tag, for: key, in: &next) }
                if next.queue[key] == row { next.queue[key] = nil }
                continue
            }
            if let prior, prior.row == row {
                guard let tag else { continue }
                if let previous = prior.fields, previous == tag || Self.identity(previous) == Self.identity(tag) { continue }
            }
            if prior != nil, next.remote[key] == row, tag == nil || tag == next.fields[key] { continue }
            // A verified daily revision discharges an absence-only v1
            // hold, never a disputed v1 value or conflicting provenance.
            if tag != nil, let legacy = next.legacy, let held = legacy.holds[key],
               let base = next.ancestors?[key], base != .tombstone, held == [base],
               !legacy.disputed.contains(key), next.conflicts[key] == nil, next.known[key] != nil {
                next.legacy?.holds[key] = nil
            }
            if next.legacy?.holds[key] != nil {
                if next.known[key] == row {
                    next.remote[key] = row
                    if next.queue[key] == row { next.queue[key] = nil }
                    Self.rememberFields(tag, for: key, in: &next)
                } else { next.conflicts[key, default: []].insert(row) }
                continue
            }
            if let held = next.conflicts[key], prior == nil {
                // V5 retained a set, not the order of server revisions. Only
                // replay a verified current read when there is a real daily
                // ancestor and an unsent local row; preserve displaced variants.
                guard key.hasPrefix("prompt:"), next.remote[key] != nil,
                      let current = next.queue[key], !held.contains(current), tag != nil || held == [row] else {
                    if next.known[key] != row { next.conflicts[key, default: []].insert(row) }
                    continue
                }
                next.archived[key, default: []].formUnion(held.subtracting([row]))
            }
            if let prior, prior.row != row { next.archived[key, default: []].insert(prior.row) }
            if let previous = next.deferred[key], previous != row { next.archived[key, default: []].insert(previous) }
            // Once a tombstone itself was acknowledged with a CAS identity,
            // a distinct, non-retired server revision can convey a peer's
            // explicit keep-changes decision. Never infer this from absence,
            // an unacknowledged delete, or a replay without server fields.
            if next.remote[key] == .tombstone, next.known[key] == .tombstone,
               next.queue[key] == nil, prior == nil, let tag, let before = next.fields[key],
               Self.identity(tag) != Self.identity(before) {
                if next.verifiedRestores == nil { next.verifiedRestores = [] }
                next.verifiedRestores?.insert(key)
            }
            next.conflicts[key] = nil
            next.rivals?[key] = nil
            next.deferred[key] = row
            Self.rememberFields(tag, for: key, in: &next)
        }
        var batch = Rows()
        for (key, server) in next.deferred where next.legacy?.holds[key] == nil && next.conflicts[key] == nil {
            let local = next.known[key]
            if let local, local != server, next.queue[key] != nil || (local == .tombstone && next.verifiedRestores?.contains(key) != true) {
                if key.hasPrefix("prompt:") {
                    let base = next.remote[key] ?? next.ancestors?[key]
                    if let result = try Self.mergePrompt(key: key, base: base, local: local, server: server) {
                        batch[key] = result
                        continue
                    }
                    if next.rivals == nil { next.rivals = [:] }
                    next.rivals?[key] = Rival(row: server, fields: next.fields[key])
                }
                next.conflicts[key, default: []].insert(server)
                next.deferred[key] = nil
            } else { batch[key] = server }
        }
        // A prompt delete also sends child tombstones and tag unlinks. Don't
        // erase those relationships under a still-open keep-changes choice.
        let heldIDs = Set((next.rivals ?? [:]).compactMap { key, rival -> UUID? in
            guard rival.row == .tombstone || next.known[key] == .tombstone else { return nil }
            return UUID(uuidString: String(key.dropFirst(7)))
        })
        if !heldIDs.isEmpty {
            for key in batch.keys {
                guard let known = next.known[key], known != .tombstone,
                      try !Self.links(key, row: known).isDisjoint(with: heldIDs) else { continue }
                batch[key] = nil
            }
        }
        // A child tombstone may arrive a page before the deletion of its
        // edited parent. Retain the relationship only while the edit remains
        // pending, so the later comparison can protect that local field too.
        var earlyDeletes = [String:String]()
        for (key, row) in batch where row == .tombstone && key.hasPrefix("variable:") {
            guard let previous = next.known[key], previous != .tombstone,
                  let id = try Self.links(key, row: previous).first else { continue }
            let parent = "prompt:" + id.uuidString
            if case .live? = next.queue[parent] { earlyDeletes[key] = parent }
        }
        if !batch.isEmpty {
            do { try SixApply.stage(batch, in: context) }
            catch {
                context.rollback()
                // Isolate invalid groups by bisection. Don't materialize the
                // entire database once per row when a large pull contains
                // one orphan. Validate the accepted subset together below.
                let keys = batch.keys.sorted()
                func isolate(_ slice: ArraySlice<String>) {
                    guard !slice.isEmpty else { return }
                    let probe = ModelContext(context.container)
                    let group = Rows(uniqueKeysWithValues: slice.compactMap { key in batch[key].map { (key, $0) } })
                    do { try SixApply.stage(group, in: probe); probe.rollback() }
                    catch {
                        probe.rollback()
                        if slice.count == 1, let key = slice.first { batch[key] = nil; return }
                        isolate(slice.prefix(slice.count / 2))
                        isolate(slice.dropFirst(slice.count / 2))
                    }
                }
                isolate(keys.prefix(keys.count / 2))
                isolate(keys.dropFirst(keys.count / 2))
                if !batch.isEmpty {
                    do { try SixApply.stage(batch, in: context) }
                    catch { context.rollback(); batch.removeAll() }
                }
            }
        }
        for (key, applied) in batch {
            if let parent = earlyDeletes[key] {
                if next.removedLinks == nil { next.removedLinks = [:] }
                next.removedLinks?[parent, default: [:]][key] = state.known[key]
            }
            let server = next.deferred.removeValue(forKey: key)
            next.remote[key] = server
            next.verifiedRestores?.remove(key)
            if applied != .tombstone { next.removedLinks?[key] = nil }
            next.known[key] = applied
            next.queue[key] = server == applied ? nil : applied
            next.legacy?.approved[key] = nil
            next.ancestors?[key] = nil
        }
        if batch.isEmpty, rows.isEmpty, next.deferred == state.deferred { return }
        try commit(next)
    }

    static func links(_ key: String, row: Row) throws -> Set<UUID> {
        if key.hasPrefix("version:") { return [try decode(PromptDockBackup.VersionRecord.self, from: row).promptID] }
        if key.hasPrefix("variable:") { return [try decode(PromptDockBackup.VariableDefinitionRecord.self, from: row).promptID] }
        if key.hasPrefix("tag:") { return Set(try decode(PromptDockBackup.TagRecord.self, from: row).promptIDs) }
        return []
    }
}
#endif
