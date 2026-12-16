import Foundation
import SwiftData

@main @MainActor
struct PortableExchange {
    #if os(iOS) && targetEnvironment(simulator)
    static let local = "iPhone"
    static let peer = "Mac"
    #elseif os(macOS)
    static let local = "Mac"
    static let peer = "iPhone"
    #else
    #error("Requires native macOS or iOS Simulator")
    #endif

    static let password = "  Café 中文 🧭 " + String(repeating: "Abcd", count: 40) + "  "

    // Synthetic seed for each store; never exchanged directly as a file.
    // v1 predates the four linked arrays. The origin makes a local round trip fail.
    static func legacy(_ origin: String, version: Int) -> Data {
        let linked = """
        ,"versions":[{"id":"00000000-0000-4000-8000-000000000003",
          "promptID":"00000000-0000-4000-8000-000000000002","title":"Draft",
          "category":"旅行","content":"Early draft","createdAt":1700000010}],
        "tags":[{"id":"00000000-0000-4000-8000-000000000004","name":"路线","color":"purple",
          "promptIDs":["00000000-0000-4000-8000-000000000002"],"createdAt":1700000011}],
        "smartCollections":[{"id":"00000000-0000-4000-8000-000000000005","name":"Recent",
          "query":"Plan","category":"旅行","tagIDs":["00000000-0000-4000-8000-000000000004"],
          "favoriteOnly":true,"updatedWithinDays":7,"matchAll":true,"createdAt":1700000012}],
        "variableDefinitions":[{"id":"00000000-0000-4000-8000-000000000006",
          "promptID":"00000000-0000-4000-8000-000000000002","name":"城市","label":"目的地",
          "defaultValue":"  private-\(origin)-杭州 🧭  ","order":0,"isRepeatable":true}]
        """
        return Data("""
        {"formatVersion":\(version),"createdAt":1700000300,"appVersion":"1.0",
         "categories":[{"id":"00000000-0000-4000-8000-000000000001","name":"旅行",
           "systemImage":"map","sortOrder":0,"createdDate":1700000000,"isBuiltIn":false,
           "iconKind":"emoji","iconEmoji":"🧭"}],
         "prompts":[{"id":"00000000-0000-4000-8000-000000000002","title":"Plan \(origin)",
           "category":"旅行","content":"规划 {{城市[]}}","createdDate":1700000001,
           "updatedDate":1700000020,"isFavorite":true}]\(version == 2 ? linked : "")}
        """.utf8)
    }

    static func store(_ url: URL) throws -> ModelContainer {
        #if LEGACY_V1
        let schema = Schema([Prompt.self, PromptCategory.self])
        #else
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self,
                             PromptTag.self, SmartCollection.self, TemplateVariableDefinition.self])
        #endif
        let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    #if LEGACY_V1 || LEGACY_V2
    // Compiled separately with each historical checkout's unmodified models and service.
    static func historicalExport(_ directory: URL, stores: URL) throws {
        let version = PromptDockBackup.currentFormatVersion
        let source = try store(stores.appendingPathComponent("historical.store"))
        let seed = try BackupService.decode(legacy(local, version: version))
        _ = try BackupService.importBackup(seed, mode: .merge, in: source.mainContext)
        let snapshot = try BackupService.makeBackup(in: ModelContext(source))
        let bytes = try BackupService.encode(snapshot)
        let fields = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        for key in ["versions", "tags", "smartCollections", "variableDefinitions"] {
            precondition((fields[key] != nil) == (version == 2))
        }
        try bytes.write(to: directory.appendingPathComponent("v\(version).json"), options: .atomic)
        print("PASS historical \(local) export v\(version) (\(bytes.count) bytes)")
    }
    #else
    static func check(_ actual: PromptDockBackup, against expected: PromptDockBackup) {
        precondition(actual.categories == expected.categories, "Category mismatch")
        precondition(actual.prompts == expected.prompts, "Prompt mismatch")
        precondition(actual.versions == expected.versions, "Version mismatch")
        precondition(actual.tags == expected.tags, "Tag mismatch")
        precondition(actual.smartCollections == expected.smartCollections, "Collection mismatch")
        precondition(actual.variableDefinitions == expected.variableDefinitions, "Variable mismatch")
    }

    static func fixture(_ origin: String, version: Int) throws -> PromptDockBackup {
        let backup = try BackupService.decode(legacy(origin, version: version))
        precondition(backup.formatVersion == version && backup.prompts.count == 1 && backup.categories.count == 1)
        precondition(backup.prompts.first?.title == "Plan \(origin)")
        let counts = [backup.versions.count, backup.tags.count, backup.smartCollections.count, backup.variableDefinitions.count]
        precondition(counts.allSatisfy { $0 == (version == 1 ? 0 : 1) })
        if version == 2 {
            precondition(backup.versions[0].promptID == backup.prompts[0].id)
            precondition(backup.tags[0].promptIDs == [backup.prompts[0].id])
            precondition(backup.smartCollections[0].tagIDs == [backup.tags[0].id])
            precondition(backup.variableDefinitions[0].promptID == backup.prompts[0].id)
            precondition(backup.variableDefinitions[0].defaultValue == "  private-\(origin)-杭州 🧭  ")
        }
        return backup
    }

    static func timed<T>(_ operation: String, _ action: () async throws -> T) async throws -> T {
        let start = ContinuousClock.now
        let result = try await action()
        print("\(local) \(operation): \(start.duration(to: .now))")
        return result
    }

    static func send(_ directory: URL, stores: URL) async throws {
        let source = try store(stores.appendingPathComponent("source.store"))
        let expected = try fixture(local, version: 2)
        _ = try BackupService.importBackup(expected, mode: .merge, in: source.mainContext)
        let snapshot = try BackupService.makeBackup(in: ModelContext(source))
        check(snapshot, against: expected)
        let payload = try await BackupArchive(snapshot, password: nil, confirmation: nil).data
        var previous: Data?
        for index in 1...2 {
            let sealed = try await timed("seal and verify \(index)") {
                try await BackupArchive(snapshot, password: password, confirmation: password.decomposedStringWithCanonicalMapping).data
            }
            precondition(sealed.range(of: Data("private-".utf8)) == nil)
            if let previous {
                precondition(previous != sealed)
                precondition(previous[20..<36] != sealed[20..<36], "Repeated salt")
                precondition(previous[36..<48] != sealed[36..<48], "Repeated nonce")
            }
            try sealed.write(to: directory.appendingPathComponent("sealed-\(index)"), options: .atomic)
            previous = sealed
        }
        // Intentional plaintext test artifacts only, never staging files for encryption.
        try payload.write(to: directory.appendingPathComponent("explicit.json"), options: .atomic)
    }

    static func receive(_ directory: URL, stores: URL) async throws {
        for name in ["sealed-1", "sealed-2", "explicit.json", "v1.json", "v2.json"] {
            let file = directory.appendingPathComponent(name)
            let bytes = try Data(contentsOf: file)
            let backup: PromptDockBackup
            switch try await BackupInput.read(file) {
            case .locked(let encrypted):
                precondition(name.hasPrefix("sealed") && encrypted == bytes)
                if name == "sealed-1" {
                    do {
                        _ = try await BackupInput.unlock(encrypted, password: password.trimmingCharacters(in: .whitespaces))
                        preconditionFailure("Trimmed password accepted")
                    } catch PortableBackup.Failure.unlockFailed {
                        print("PASS \(local): trimmed password rejected; retrying with decomposed Unicode")
                    }
                }
                backup = try await timed("open \(name)") {
                    try await BackupInput.unlock(encrypted, password: password.decomposedStringWithCanonicalMapping)
                }
            case .verified(let plain):
                precondition(!name.hasPrefix("sealed"))
                backup = plain
            }
            // v1 was Mac-only; both receivers open the same historical Mac export.
            let origin = name == "v1.json" ? "Mac" : peer
            let expected = try fixture(origin, version: name == "v1.json" ? 1 : 2)
            precondition(backup.formatVersion == expected.formatVersion)
            check(backup, against: expected)
            let url = stores.appendingPathComponent("\(name).store")
            for mode in [BackupImportMode.replace, .merge, .merge] {
                // The target is disposable and initially empty. No local rollback key is needed.
                let target = try store(url)
                _ = try BackupService.importBackup(backup, mode: mode, in: target.mainContext, createsSafetyBackup: false)
                let reopened = try store(url)
                check(try BackupService.makeBackup(in: reopened.mainContext), against: expected)
            }
            let after = try Data(contentsOf: file)
            precondition(bytes == after, "Source file changed")
            print("PASS \(origin) → \(local) \(name): restore, reopen and duplicate merge")
        }
    }

    #endif

    static func main() async throws {
        let arguments = CommandLine.arguments
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let stores = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stores) }
        print("\(local) \(arguments[1]) \(ProcessInfo.processInfo.operatingSystemVersionString)")
        #if LEGACY_V1 || LEGACY_V2
        try historicalExport(directory, stores: stores)
        #else
        switch arguments[1] {
        case "send": try await send(directory, stores: stores)
        case "receive": try await receive(directory, stores: stores)
        default: preconditionFailure("Expected send or receive")
        }
        #endif
    }
}
