import CloudKit
import Foundation
import SwiftData

#if DEBUG || !PROMPTDOCK_CLOUD_DIRECT || !PROMPTDOCK_AD_HOC_TRIAL
#error("Requires Direct trial Release configuration")
#endif

@main @MainActor
struct DailyMacCheck {
    static let count = 20

    static func seed(_ url: URL) throws {
        let schema = Schema(versionedSchema: PromptDockSchemaV2.self)
        let config = ModelConfiguration("PromptDockTrial", schema: schema, url: url, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        context.insert(PromptCategory(name: "Teaching", sortOrder: 0))
        for i in 0..<count {
            context.insert(Prompt(title: "Synthetic \(i)", category: "Teaching", content: "Trial \(i)"))
        }
        try context.save()
    }

    // A real on-disk pre-journal store, not a hand-authored cloud snapshot.
    static func oldLibraryCopy(in root: URL) throws -> PromptDockBackup {
        let schema = Schema(versionedSchema: PromptDockSchemaV2.self)
        let config = ModelConfiguration("PromptDockTrial", schema: schema,
                                        url: root.appendingPathComponent("old.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(PromptCategory(name: "Teaching", sortOrder: 0, createdDate: date))
        context.insert(PromptCategory(name: "Notes", sortOrder: 1, createdDate: date))
        let first = Prompt(title: "Lesson", category: "Teaching", content: "Explain {{topic}}",
                           createdDate: date, isFavorite: true)
        let second = Prompt(title: first.title, category: "Notes", content: "Outline",
                            createdDate: date.addingTimeInterval(1))
        context.insert(first)
        context.insert(second)
        context.insert(PromptVersion(promptID: first.id, title: first.title, category: first.category,
                                     content: "Earlier draft", createdAt: date))
        let tag = PromptTag(name: "Course", promptIDs: [second.id, first.id], createdAt: date)
        context.insert(tag)
        context.insert(SmartCollection(name: "Lessons", category: first.category, tagIDs: [tag.id], createdAt: date))
        context.insert(TemplateVariableDefinition(promptID: first.id, name: "topic", defaultValue: "Mac only"))
        try context.save()
        var source = try BackupService.makeBackup(in: ModelContext(container))
        source.createdAt = date // keep even the export timestamp exact across the JSON round trip
        let file = root.appendingPathComponent("old-library.json")
        try BackupService.encode(source).write(to: file, options: .atomic)
        let copy = try BackupService.decode(Data(contentsOf: file))
        precondition(copy == source && copy.prompts.count == 2 && copy.categories.count == 2 &&
                     copy.versions.count == 1 && copy.tags.count == 1 && copy.smartCollections.count == 1 &&
                     copy.variableDefinitions.map(\.defaultValue) == ["Mac only"])
        return copy
    }

    static func verify(_ expected: PromptDockBackup, in container: ModelContainer) throws {
        var persisted = try BackupService.makeBackup(in: ModelContext(container))
        persisted.createdAt = expected.createdAt // export timestamp, not a row timestamp
        precondition(persisted == expected, "Persisted library changed, lost or duplicated rows")
    }

    static func checkImport(_ copy: PromptDockBackup, in root: URL) throws {
        let container = try DataService.makeModelContainer(libraryLocation: .privateTrial(applicationSupport: root))
        let context = container.mainContext
        let empty = try BackupService.makeBackup(in: context)
        precondition(CloudLibrary(library: empty).isUntouchedSeed && empty.categories.isEmpty)
        _ = try BackupService.importBackup(copy, mode: .merge, in: context)
        try verify(copy, in: container)

        // Replay the identical file with an unrelated same-title prompt now present.
        let local = Prompt(title: copy.prompts[0].title, category: copy.prompts[0].category,
                           content: "Unrelated local draft", createdDate: Date(timeIntervalSince1970: 1_700_000_010))
        context.insert(local)
        try context.save()
        let expected = try BackupService.makeBackup(in: ModelContext(container))
        precondition(expected.prompts.count == 3 && expected.prompts.last?.id == local.id)
        _ = try BackupService.importBackup(copy, mode: .merge, in: ModelContext(container))
        try verify(expected, in: container)
        print("PASS Direct local v2 copy → empty v3 merge + repeat: six tables, same-title IDs, unrelated draft and private default intact")

        // Keep prompt bodies identical to isolate each linked-record guard.
        // Include an otherwise valid addition to detect partial commits.
        func reject(_ change: (inout PromptDockBackup) -> Void) throws {
            var stale = copy
            var extra = stale.prompts[1]
            extra.id = UUID()
            stale.prompts.append(extra)
            change(&stale)
            do {
                _ = try BackupService.importBackup(stale, mode: .merge, in: ModelContext(container))
                fatalError("Expected rejection of divergent linked data")
            } catch BackupError.conflictingLinks {}
            try verify(expected, in: container)
        }
        try reject { $0.categories[0].systemImage = "star" }
        try reject { $0.categories[1].sortOrder = 3 }
        try reject { $0.categories[1].id = UUID() }
        try reject { $0.versions[0].content = "Stale history" }
        try reject { _ = $0.tags[0].promptIDs.removeLast() }
        try reject { $0.smartCollections[0].query = "Stale query" }
        try reject { $0.variableDefinitions[0].defaultValue = "" }
        try reject { $0.variableDefinitions[0].id = UUID() }
        print("PASS Direct merge: divergent categories, history, tags, collections and private defaults rejected atomically")

        // Favoriting does not necessarily change updatedDate.
        var favorite = copy
        favorite.prompts[0].isFavorite = false
        do {
            _ = try BackupService.importBackup(favorite, mode: .merge, in: ModelContext(container))
            fatalError("Expected rejection of ambiguous favorite change")
        } catch BackupError.conflictingPrompt(_) {}
        try verify(expected, in: container)

        // A stale or concurrently edited file must not partially change any table.
        let editor = ModelContext(container)
        let prompts = try editor.fetch(FetchDescriptor<Prompt>())
        guard let edited = prompts.first(where: { $0.id == copy.prompts[0].id }) else { fatalError("Missing original") }
        edited.content = "Newer Mac edit"
        edited.updatedDate = edited.updatedDate.addingTimeInterval(100)
        try editor.save()
        let newer = try BackupService.makeBackup(in: ModelContext(container))
        for offset in [0, 100, 200] {
            var conflicting = copy
            conflicting.prompts[0].updatedDate = copy.prompts[0].updatedDate.addingTimeInterval(Double(offset))
            conflicting.categories[0].systemImage = "star"
            conflicting.variableDefinitions[0].defaultValue = "Unexpected overwrite"
            do {
                _ = try BackupService.importBackup(conflicting, mode: .merge, in: ModelContext(container))
                fatalError("Expected rejection of ambiguous same-ID merge")
            } catch BackupError.conflictingPrompt(let title) {
                precondition(title == edited.title)
            }
            try verify(newer, in: container)
        }

        // Preserve the original manual merge contract for a forward update of
        // an unmodified prompt. The identical older body must not reset its date.
        var forward = newer
        forward.prompts[1].content = "Revised outline"
        forward.prompts[1].updatedDate = forward.prompts[1].updatedDate.addingTimeInterval(10)
        _ = try BackupService.importBackup(forward, mode: .merge, in: ModelContext(container), createsSafetyBackup: false)
        try verify(forward, in: container)
        var older = forward
        older.prompts[1].updatedDate = older.prompts[1].createdDate
        _ = try BackupService.importBackup(older, mode: .merge, in: ModelContext(container))
        try verify(forward, in: container)
        print("PASS Direct merge: stale, tied and divergent edits rejected atomically; forward update and replay preserved")
    }

    static func checkSeededMerge(in root: URL) throws {
        let container = try DataService.makeModelContainer(libraryLocation: .privateTrial(applicationSupport: root))
        try CategoryService.ensureCategories(for: [], in: container.mainContext)
        let original = try BackupService.makeBackup(in: ModelContext(container))
        precondition(original.categories.count == CategoryService.defaultCategories.count)
        var independent = original
        for index in independent.categories.indices {
            independent.categories[index].id = UUID()
            independent.categories[index].createdDate = Date(timeIntervalSince1970: 1_700_000_000)
        }
        _ = try BackupService.importBackup(independent, mode: .merge, in: ModelContext(container))
        try verify(original, in: container)
        print("PASS Direct merge: independent built-in seeds keep local IDs and ordering")
    }

    static func checkEmptyReceiver(_ copy: PromptDockBackup, in root: URL) throws {
        let container = try DataService.makeModelContainer(libraryLocation: .privateTrial(applicationSupport: root))
        let empty = try BackupService.makeBackup(in: ModelContext(container))
        precondition(CloudLibrary(library: empty).isUntouchedSeed && empty.categories.isEmpty)
        let cloud = CloudLibrary(library: copy)
        let rows = try LegacyProjection.project(cloud)
        precondition(rows.count == 8 && cloud.library.variableDefinitions.map(\.defaultValue) == [""])
        // Simulate the first complete daily pull and a redelivery after reopening the journal.
        // Inspect outgoing rows before and after each delivery; never start a CKContainer.
        for _ in 0..<2 {
            let daily = try DailyRows(context: ModelContext(container), account: String(repeating: "b", count: 64),
                                      baseline: nil, pending: nil, candidate: nil, legacyRead: .missing)
            defer { daily.shutdown() }
            let store = daily.store
            precondition(daily.transport == nil && store.pending.isEmpty && store.sendable.isEmpty)
            try store.receive(rows)
            try store.capture()
            precondition(store.pending.isEmpty && store.sendable.isEmpty && store.deferred.isEmpty && store.conflicts.isEmpty)
            try verify(cloud.library, in: container)
        }
        print("PASS Direct simulated first pull + replay: received=\(rows.count) outgoing=0 tombstones=0 private default excluded")
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent("PromptDock Trial", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let copy = try oldLibraryCopy(in: root)
        try checkImport(copy, in: root.appendingPathComponent("import"))
        try checkSeededMerge(in: root.appendingPathComponent("seeds"))
        try checkEmptyReceiver(copy, in: root.appendingPathComponent("receiver"))
        let url = directory.appendingPathComponent("default.store")
        try autoreleasepool { try seed(url) }
        let container = try DataService.makeModelContainer(libraryLocation: .privateTrial(applicationSupport: root))
        precondition(container.configurations.first?.url == url && container.schema.version == PromptDockSchemaV3.versionIdentifier)
        let context = container.mainContext
        let prompts = try context.fetch(FetchDescriptor<Prompt>())
        precondition(prompts.count == count && prompts.allSatisfy { !$0.isFavorite })

        // Init calls bootstrapDaily. Never start the transport; locally acknowledge the initial queue.
        let daily = try DailyRows(context: context, account: String(repeating: "a", count: 64),
                                  baseline: nil, pending: nil, candidate: nil)
        defer { daily.shutdown() }
        let store = daily.store
        precondition(daily.transport == nil && store.sendable.count == count + 1)
        try store.acknowledge(store.sendable)
        let wire = SixWire(dailyZone: CKRecordZone.ID(zoneName: "Synthetic", ownerName: CKCurrentUserDefaultName))
        let viewModel = PromptViewModel()
        daily.onFailure = { fatalError("Daily capture failed: \($0)") }

        // Warm both directions, then time a single save through didSave, capture and local encoding.
        for index in [0, 0, 1] {
            let prompt = prompts[index]
            let key = "prompt:\(prompt.id.uuidString)"
            precondition(store.pending.isEmpty)
            let start = ContinuousClock.now
            try viewModel.toggleFavorite(for: prompt, in: context)
            let saved = ContinuousClock.now
            while store.sendable.isEmpty {
                precondition(ContinuousClock.now < start + .seconds(5), "didSave capture timed out")
                await Task.yield()
            }
            let ready = ContinuousClock.now
            guard store.pending.count == 1, let row = store.sendable[key], case .live(let data) = row else {
                fatalError("Expected only the toggled prompt")
            }
            let record = try wire.encode(key, row: row)
            let encoded = ContinuousClock.now
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let payload = try decoder.decode(PromptDockBackup.PromptRecord.self, from: data)
            precondition(record.recordType == "PDDailyRowV1" && payload.id == prompt.id && payload.isFavorite == prompt.isFavorite)
            if index == 0 {
                try store.acknowledge(store.sendable)
            } else {
                let reader = ModelContext(container)
                let persisted = try reader.fetch(FetchDescriptor<Prompt>())
                let ledger = try SixStore(reader, scope: store.scope)
                precondition(persisted.count == count && persisted.filter(\.isFavorite).map(\.id) == [prompt.id])
                precondition(ledger.sendable == [key: row])
                print("PASS Direct Release v2→v3 prompts=\(count) favorite=1 pending=1 payload=\(data.count) bytes")
                print("Cumulative from toggle: saved=\(saved-start), ready=\(ready-start), encoded=\(encoded-start) (offline)")
            }
        }
    }
}
