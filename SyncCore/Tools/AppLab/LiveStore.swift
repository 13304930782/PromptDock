#if REVIEW_LIVE
import Foundation
import SwiftData
import CryptoKit

/// Single-writer, offline pair fixture. The daily engine must stay stopped: neither
/// its remote baseline nor its outbox is a receipt for a review operation.
@MainActor final class LiveStore {
    private typealias Failure = RVault.Failure
    private typealias PromptRow = PromptDockBackup.PromptRecord
    private let context: ModelContext
    init(context: ModelContext) { self.context = context }

    private struct Cloud: Codable {
        var rows: SixStore.Rows
        var fields: [String:Data]
    }
    private struct Local: Codable {
        var library: PromptDockBackup
        let journal: Data
        let files: [String:Data]
    }
    // SwiftData prompts have no revision column. Keep review versions outside the
    // old schema. Publish both possibilities BEFORE committing; the actual store
    // image selects the only valid one, even after a kill between the two writes.
    private struct Stamp: Codable {
        let version: String
        let prior: RItem?
        let priorCloudBytes: Data?
    }
    private struct Versions: Codable {
        var revision = 1
        var stamps = [String:Stamp]()
    }
    private struct Image<Value: Codable>: Codable {
        var value: Value
        var versions: Versions
    }
    private struct Slot: Codable {
        let digest: Data
        let versions: Versions
    }
    private var root: URL { LabRecord.root }
    private var folder: URL { root.appendingPathComponent(Policy().directory, isDirectory: true) }
    private var cloudURL: URL { root.appendingPathComponent("cloud.json") }
    private func versionURL(_ local: Bool) -> URL {
        root.appendingPathComponent(local ? "live-local-versions.json" : "live-cloud-versions.json")
    }
    private func encode<T: Encodable>(_ value: T, wire: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if wire { encoder.dateEncodingStrategy = .secondsSince1970 }
        return try encoder.encode(value)
    }
    private func hash(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    private func optional(_ url: URL) throws -> Data? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else { throw Denial.path }
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
        return try Data(contentsOf: url)
    }
    private func slot<T: Codable>(_ image: Image<T>) throws -> Slot {
        Slot(digest: hash(try encode(image.value)), versions: image.versions)
    }
    private func image<T: Codable>(_ value: T, local: Bool) throws -> Image<T> {
        guard let data = try optional(versionURL(local)) else { return Image(value: value, versions: Versions()) }
        let digest = hash(try encode(value))
        let slots = try JSONDecoder().decode([Slot].self, from: data).filter { $0.digest == digest }
        guard slots.count == 1, let match = slots.first else { throw Failure.stale }
        return Image(value: value, versions: match.versions)
    }

    private func library(_ reader: ModelContext) throws -> PromptDockBackup {
        var value = try BackupService.makeBackup(in: reader)
        value.createdAt = Date(timeIntervalSince1970: 0)
        value.prompts.sort { $0.id < $1.id }; value.categories.sort { $0.id < $1.id }
        value.versions.sort { $0.id < $1.id }; value.tags.sort { $0.id < $1.id }
        value.smartCollections.sort { $0.id < $1.id }; value.variableDefinitions.sort { $0.id < $1.id }
        guard try reader.fetch(FetchDescriptor<PromptCategory>()).allSatisfy({ $0.iconKindRawValue == $0.iconKind.rawValue })
        else { throw Failure.unverified }
        return value
    }

    func read() throws -> RPair {
        let path = folder.appendingPathComponent("PromptDock Trial/default.store").resolvingSymlinksInPath().path
        guard Lab.scenario == "pair", Lab.shared.localStarted, !Lab.shared.started, !Lab.isRestoring,
              context.container.configurations.count == 1,
              context.container.configurations.first?.url.resolvingSymlinksInPath().path == path,
              !context.hasChanges, !LibrarySync.shared.enabled, !LibrarySync.shared.restoreBlocked,
              !LibraryBackups.shared.automatic, let (journal, ledger) = try SixStore.restoreJournal(context),
              ledger.restoreFence == nil, ledger.dailyJournal == journal.persistentModelID,
              journal.slot == "local-probe", ledger.privateGeneration == nil, ledger.importing == nil,
              ledger.scope == SixBridge.dailyScope(account: "offline-pair", environment: DailyRows.environment)
        else { throw Failure.stale }
        var files = [String:Data]()
        // This also checks the original offline session, identity and directory tree.
        files["rollback"] = try Lab.rollbackBytes()
        for name in ["instance", "identity", "scope.json", "current"] {
            files[name] = try Data(contentsOf: folder.appendingPathComponent(name))
        }
        files["sync-off.v1"] = try optional(folder.appendingPathComponent("sync-off.v1"))
        files["live-birth.json"] = try optional(root.appendingPathComponent("live-birth.json"))
        let marker = try Data(contentsOf: root.appendingPathComponent("PrivateSync-v1.json"))
        guard try JSONDecoder().decode([String:String].self, from: marker)["owner"] == "offline-pair" else { throw Denial.origin }
        files["PrivateSync-v1.json"] = marker
        let prefs = Lab.prefs.persistentDomain(forName: "invalid.offline." + device + ".pair") ?? [:]
        files["prefs.plist"] = try PropertyListSerialization.data(fromPropertyList: prefs, format: .xml, options: 0)
        let value = try library(ModelContext(context.container))
        guard try encode(library(context)) == encode(value), let bytes = try optional(cloudURL) else { throw Failure.stale }
        let cloud = try JSONDecoder().decode(Cloud.self, from: bytes)
        // No silently discarded envelope fields on replacement.
        guard try JSONSerialization.jsonObject(with: bytes) as? NSDictionary == JSONSerialization.jsonObject(with: encode(cloud)) as? NSDictionary,
              Set(cloud.rows.keys) == Set(cloud.fields.keys), cloud.fields.values.allSatisfy({ !$0.isEmpty }) else { throw Failure.unverified }
        let local = Local(library: value, journal: journal.payload, files: files)
        return try project(image(local, local: true), image(cloud, local: false))
    }

    private func prompt(_ bytes: Data, id: String) throws -> PromptRow {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let row = try decoder.decode(PromptRow.self, from: bytes)
        guard id == "prompt:" + row.id.uuidString,
              [row.title, row.category, row.content].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              try JSONSerialization.jsonObject(with: bytes) as? NSDictionary == JSONSerialization.jsonObject(with: encode(row, wire: true)) as? NSDictionary
        else { throw Failure.invalidSelection }
        return row
    }

    private func project(_ local: Image<Local>, _ cloud: Image<Cloud>) throws -> RPair {
        let ledger = try JSONDecoder().decode(SixStore.Ledger.self, from: local.value.journal)
        guard ledger.restoreFence == nil, let nonce = local.value.files["instance"] else { throw Failure.stale }
        let localRows = try LegacyProjection.project(CloudLibrary(library: local.value.library))
        let cloudRows = cloud.value.rows
        var blocked = Set<String>()
        var history = Set(ledger.remote.keys).union(ledger.known.keys).union(ledger.fields.keys)
        history.formUnion(ledger.retiredFields?.keys.map { $0 } ?? [])
        history.formUnion(ledger.archived.keys)
        history.formUnion(ledger.ancestors?.keys.map { $0 } ?? [])
        history.formUnion(ledger.verifiedRestores ?? [])
        var pending = Set(ledger.queue.keys).union(ledger.deferred.keys).union(ledger.conflicts.keys)
        pending.formUnion(ledger.rivals?.keys.map { $0 } ?? [])
        for draft in ledger.drafts ?? [] { pending.insert("prompt:" + draft.prompt.id.uuidString) }
        for (parent, links) in ledger.removedLinks ?? [:] { pending.insert(parent); pending.formUnion(links.keys) }
        if let legacy = ledger.legacy {
            pending.formUnion(legacy.holds.keys); pending.formUnion(legacy.disputed)
            history.formUnion(legacy.seen.keys); history.formUnion(legacy.approved.keys)
            pending.formUnion(legacy.batch?.keys.map { $0 } ?? [])
            history.formUnion(legacy.accepted?.keys.map { $0 } ?? [])
        }
        history.formUnion(pending)
        let births = try JSONDecoder().decode([String].self, from: local.value.files["live-birth.json"] ?? Data("[]".utf8))
        let eligible = Set(births).subtracting(history)
        let ids = Set(localRows.keys).union(cloudRows.keys).union(ledger.remote.keys)
        history.formUnion(ids.subtracting(eligible))

        // Unsupported tables remain in both complete backups. Any linked table
        // makes this non-primitive fixture read-only, including unknown links.
        let primitive = ids.union(pending).allSatisfy { key in
            key.hasPrefix("prompt:") || (key.hasPrefix("category:") && localRows[key] == cloudRows[key])
        }
        var categories = [String:Int]()
        for category in local.value.library.categories {
            let key = "category:" + category.id.uuidString
            if localRows[key] == cloudRows[key], !pending.contains(key) { categories[category.name, default: 0] += 1 }
        }
        func items(_ rows: SixStore.Rows, fields: [String:Data], versions: Versions) throws -> [String:RItem] {
            var result = [String:RItem]()
            for (key, value) in rows {
                var item = RItem(id: key, title: "", category: "分类", text: "", version: "", deleted: value == .tombstone, payload: Data(), links: [])
                if case .live(let bytes) = value {
                    item.payload = bytes
                    if key.hasPrefix("prompt:"), let row = try? prompt(bytes, id: key) {
                        item.title = row.title; item.category = row.category; item.text = row.content
                        item.payload = try encode(row, wire: true)
                        if !primitive || categories[row.category] != 1 { blocked.insert(key) }
                    } else {
                        item.title = (try? JSONSerialization.jsonObject(with: bytes) as? [String:Any])?["name"] as? String ?? key
                        item.text = item.title
                        if !key.hasPrefix("category:") || localRows[key] != cloudRows[key] { blocked.insert(key) }
                    }
                } else { blocked.insert(key) }
                item.version = versions.stamps[key]?.version ?? (fields[key] ?? hash(item.payload)).base64EncodedString()
                result[key] = item
            }
            return result
        }
        let a = try items(localRows, fields: [:], versions: local.versions)
        let b = try items(cloudRows, fields: cloud.value.fields, versions: cloud.versions)
        let base = try items(ledger.remote, fields: ledger.fields, versions: Versions())
        for key in ids where key.hasPrefix("prompt:") {
            let names = [a[key], b[key], base[key]].compactMap { $0?.category }
            if Set(names).count > 1 || (base[key] == nil && !eligible.contains(key)) { blocked.insert(key) }
        }
        // An absent version is the planner's explicit fail-closed state.
        func side<T: Codable>(_ image: Image<T>, _ records: [String:RItem]) throws -> RSide {
            var rows = records
            for key in blocked.subtracting(pending) { rows[key]?.version = "" }
            return RSide(records: rows, history: history.union(image.versions.stamps.keys), complete: primitive,
                         origin: try encode(image), revision: image.versions.revision)
        }
        return try RPair(local: side(local, a), cloud: side(cloud, b), base: base,
                         identity: "offline-pair/" + device + "/" + nonce.base64EncodedString(), pending: pending)
    }

    private struct Transition {
        let expected: RPair
        let slots: Data
        let row: SixStore.Row
        let library: PromptDockBackup
        let cloud: Cloud
    }

    // Reconstruct the complete expected durable image, not just the displayed
    // text. RPlan advances its in-memory base; the old ledger must NOT advance.
    private func transition(before: RPair, after: RPair, id: String, local: Bool) throws -> Transition {
        var a = try JSONDecoder().decode(Image<Local>.self, from: before.local.origin)
        var b = try JSONDecoder().decode(Image<Cloud>.self, from: before.cloud.origin)
        let side = local ? before.local : before.cloud
        let opposite = local ? before.cloud : before.local
        let old = side.records[id]
        let new = (local ? after.local : after.cloud).records[id]
        var versions = local ? a.versions : b.versions
        guard id.hasPrefix("prompt:"), let uuid = UUID(uuidString: String(id.dropFirst(7))), id == "prompt:" + uuid.uuidString,
              !before.pending.contains(id), side.complete, opposite.complete, side.revision < Int.max,
              try project(a, b) == before, old?.payload != new?.payload,
              [old, new, opposite.records[id]].compactMap({ $0 }).allSatisfy({
                  $0.id == id && !$0.deleted && !$0.version.isEmpty && $0.links.isEmpty
              }) else { throw Failure.invalidSelection }
        // The vault represents restoration to absence as nil, with no field to
        // carry its UUID. Bind that removal to the prior version and revision.
        let version = new?.version ?? "removed:\(side.revision + 1):\(old?.version ?? "")"
        guard new == nil || UUID(uuidString: version) != nil,
              old?.version != version, opposite.records[id]?.version != version else { throw Failure.invalidSelection }
        var payload = new?.payload
        if after.base != before.base {
            let choice: RChoice = local ? .keepCloud : .keepLocal
            guard try RPlan.applying(choice, id: id, to: before, version: version) == after,
                  old != nil || RPlan.rows(before).first(where: { $0.id == id })?.automatic == choice
            else { throw Failure.invalidSelection }
        } else {
            // Only undo an exact prior write to this side. In particular, never
            // remove an old prompt because the other side lacks its ID.
            guard let stamp = versions.stamps[id], stamp.version == old?.version else { throw Failure.invalidSelection }
            if !local { payload = stamp.priorCloudBytes }
            var restored = side
            restored.records[id] = stamp.prior
            restored.records[id]?.version = version
            restored.revision += 1
            restored.history.insert(id)
            var plan = before
            if local { plan.local = restored } else { plan.cloud = restored }
            guard after == plan else { throw Failure.invalidSelection }
        }
        let first = try local ? slot(a) : slot(b)
        var priorCloudBytes: Data?
        if !local, case .live(let bytes)? = b.value.rows[id] { priorCloudBytes = bytes }
        versions.stamps[id] = Stamp(version: version, prior: old, priorCloudBytes: priorCloudBytes)
        versions.revision += 1
        let row = payload.map { SixStore.Row.live($0) } ?? .tombstone
        if local {
            // Never overwrite a timestamp that cannot round-trip via the wire.
            if let old {
                let original = try prompt(old.payload, id: id)
                guard a.value.library.prompts.first(where: { $0.id == uuid }) == original else { throw Failure.unverified }
            }
            a.value.library.prompts.removeAll { $0.id == uuid }
            if let new { a.value.library.prompts.append(try prompt(new.payload, id: id)) }
            a.value.library.prompts.sort { $0.id < $1.id }
            a.versions = versions
        } else {
            b.value.rows[id] = new == nil ? nil : row
            b.value.fields[id] = new == nil ? nil : Data(version.utf8)
            b.versions = versions
        }
        let last = try local ? slot(a) : slot(b)
        let expected = try project(a, b)
        var durable = after
        durable.base = before.base
        if local { durable.local.origin = expected.local.origin } else { durable.cloud.origin = expected.cloud.origin }
        guard first.digest != last.digest, expected == durable else { throw Failure.unverified }
        return Transition(expected: expected, slots: try encode([first, last]), row: row, library: a.value.library, cloud: b.value)
    }

    func matches(before: RPair, after: RPair, actual: RPair, id: String, local: Bool) -> Bool {
        guard let change = try? transition(before: before, after: after, id: id, local: local) else { return false }
        return change.expected == actual
    }

    func write(before: RPair, after: RPair, id: String, local: Bool) throws {
        let change = try transition(before: before, after: after, id: id, local: local)
        guard try read() == before else { throw Failure.stale }
        let url = versionURL(local)
        try change.slots.write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
        guard try Data(contentsOf: url) == change.slots, try read() == before else { throw Failure.stale }
        if local {
            do {
                try SixApply.stage([id:change.row], in: context)
                guard try encode(library(context)) == encode(change.library) else { throw Failure.unverified }
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        } else {
            try encode(change.cloud).write(to: cloudURL, options: .atomic)
        }
        guard try read() == change.expected else { throw Failure.unverified }
    }
}
#endif
