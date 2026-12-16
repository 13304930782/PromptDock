#if DEBUG && PD_SIX_DEMO && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import CloudKit
import SwiftData

/// Local full-app rehearsal only. Two on-disk stores and real record codecs, no CKContainer.
@MainActor final class SixDemo {
    enum Failure: Error { case inconsistent, missingChange }
    static let shared: SixDemo = {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
            return try SixDemo(root.appendingPathComponent("PD-Offline-Six-Samples-v1"))
        } catch { fatalError("Unable to open isolated example stores") }
    }()
    let container: ModelContainer
    let mirror: ModelContainer
    let writer: SixStore
    let reader: SixStore
    private let wire = SixWire(zone: CKRecordZone.ID(zoneName: "OfflineDemo"))
    private var observer: NSObjectProtocol?
    private(set) var failure: Error?
    private(set) var deliveries = 0
    init(_ folder: URL) throws {
        var root = folder
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var flags = URLResourceValues(); flags.isExcludedFromBackup = true; try root.setResourceValues(flags)
        func open(_ name: String) throws -> ModelContainer {
            let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                                 SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
            let config = ModelConfiguration(schema: schema, url: root.appendingPathComponent(name), cloudKitDatabase: .none)
            return try ModelContainer(for: schema, configurations: [config])
        }
        let first = try open("editor.store"), second = try open("mirror.store")
        container = first; mirror = second
        writer = try SixStore(first.mainContext, scope: "offline-A")
        reader = try SixStore(second.mainContext, scope: "offline-B")
        let marker = root.appendingPathComponent("initialized")
        if !FileManager.default.fileExists(atPath: marker.path) {
            guard try first.mainContext.fetchCount(FetchDescriptor<PromptCategory>()) == 0 else { throw Failure.inconsistent }
            try Self.seed(first.mainContext)
            try Data().write(to: marker, options: .atomic)
        }
    }
    static func seed(_ context: ModelContext) throws {
        _ = try CategoryService.createCategory(named: "教学", icon: .init(kind: .sfSymbol), in: context)
        let draft = try CloudEditorCommit.save(existing: nil, title: "课堂提问设计", body: "请围绕{{主题}}设计三个问题。", in: context)
        let item = try CloudEditorCommit.save(existing: draft, title: draft.title,
            body: "请围绕{{主题}}，为{{年级}}的学生设计三个由浅入深的问题。", in: context)
        let fields = try Phase1Service.ensureVariableDefinitions(for: item, in: context)
        guard fields.count == 2 else { throw Failure.inconsistent }
        let tag = PromptTag(name: "课堂", promptIDs: [item.id])
        context.insert(tag)
        context.insert(SmartCollection(name: "备课", query: "提问", category: item.category, tagIDs: [tag.id]))
        try context.save()
    }
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: container.mainContext, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.relay() }
        }
        relay()
    }
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
    private func relay() {
        guard observer != nil, !container.mainContext.hasChanges else { return }
        do {
            try writer.capture()
            let rows = writer.sendable
            guard !rows.isEmpty else { return }
            var received = LegacyProjection.Records()
            for (key,row) in rows {
                let (name,value) = try wire.decode(wire.encode(key,row:row))
                received[name] = value
            }
            try reader.receive(received)
            guard reader.deferred.isEmpty, reader.conflicts.isEmpty else { throw Failure.inconsistent }
            try writer.acknowledge(received)
            deliveries += 1
        } catch { failure = error; stop() }
    }
    static func verify() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let demo = try SixDemo(folder)
        demo.start(); defer { demo.stop() }
        let ctx = demo.container.mainContext
        let copy = try BackupService.makeBackup(in: demo.mirror.mainContext)
        guard copy.categories.count == 1, copy.prompts.count == 1, copy.versions.count == 1,
              copy.variableDefinitions.count == 2, copy.tags.count == 1, copy.smartCollections.count == 1,
              let prompt = try ctx.fetch(FetchDescriptor<Prompt>()).first,
              let category = try ctx.fetch(FetchDescriptor<PromptCategory>()).first,
              let field = try ctx.fetch(FetchDescriptor<TemplateVariableDefinition>()).first,
              let tag = try ctx.fetch(FetchDescriptor<PromptTag>()).first,
              let rule = try ctx.fetch(FetchDescriptor<SmartCollection>()).first else { throw Failure.inconsistent }
        try CategoryService.renameCategory(category, to: "课程", prompts: [prompt], in: ctx)
        rule.category = category.name
        rule.name = "课堂练习"; tag.name = "示例标签"; field.label = "示例字段"; field.defaultValue = "private"
        try ctx.save()
        try CloudEditorCommit.save(existing: prompt, title: "新提问", body: "用{{主题}}为{{年级}}出题。", in: ctx)
        for _ in 0..<50 where demo.deliveries < 2 && demo.failure == nil { await Task.yield() }
        if let failure = demo.failure { throw failure }
        let after = try BackupService.makeBackup(in: ModelContext(demo.mirror))
        guard demo.deliveries == 2, demo.writer.pending.isEmpty, after.prompts.first?.id == prompt.id,
              after.prompts.first?.title == "新提问", after.versions.count == 2, after.categories.first?.name == "课程",
              after.tags.first?.name == tag.name, after.tags.first?.promptIDs == [prompt.id],
              after.smartCollections.first?.name == rule.name, after.smartCollections.first?.tagIDs == [tag.id],
              after.variableDefinitions.contains(where: { $0.label == field.label && $0.defaultValue.isEmpty })
        else { throw Failure.missingChange }
    }
}
#endif
