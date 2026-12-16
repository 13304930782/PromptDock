import Foundation
import CryptoKit
import SwiftData

@main @MainActor struct Cases {
    static let fm = FileManager.default
    static func blocked(_ name: String, _ reason: Denial, metadata: Bool = false, key: Bool = false, _ body: () throws -> Void) throws {
        precondition(Audit.events.isEmpty)
        do { try body(); fatalError("Unexpected acceptance: \(name)") }
        catch let result as Denial where result == reason {
            precondition(Audit.events.allSatisfy { (metadata && ["path","marker"].contains($0)) || (key && $0 == "keychain.mock") }, "Unexpected access: \(Audit.events)")
            Audit.report("denied.\(name).\(result)")
        }
    }
    // BackupService stores seconds since 1970. Require exact wire dates and at most
    // one representable step on the original Date axis; compare every other field unchanged.
    static func canonical(_ source: PromptDockBackup) -> PromptDockBackup {
        var data = source
        func wire(_ date: Date) -> Date {
            let result = Date(timeIntervalSince1970:date.timeIntervalSince1970)
            let t = date.timeIntervalSinceReferenceDate
            precondition(abs(t - result.timeIntervalSinceReferenceDate) <= t.ulp)
            return result
        }
        for i in data.prompts.indices {
            data.prompts[i].createdDate = wire(source.prompts[i].createdDate)
            data.prompts[i].updatedDate = wire(source.prompts[i].updatedDate)
        }
        for i in data.categories.indices { data.categories[i].createdDate = wire(source.categories[i].createdDate) }
        return data
    }
    static func main() throws {
        setbuf(stdout, nil)
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory:true)
        let daily = scratch.appendingPathComponent("mock-daily")
        let trapFile = daily.appendingPathComponent("default.store")
        let sentinel = Data("synthetic daily untouched".utf8)
        if CommandLine.arguments[2] == "seed" {
            try fm.createDirectory(at:daily,withIntermediateDirectories:false)
            try sentinel.write(to:trapFile)
            try blocked("missing",.profile) { _ = try OfflineLibrary.launch(nil,scratch:scratch) }
            let mutations: [(String,(inout Policy)->Void)] = [
                ("wrong-app",{$0.bundle = "daily"}), ("missing-container",{$0.containers=[]}),
                ("daily-container",{$0.containers=["iCloud.com.banghequ.PromptDock"]}),
                ("additional-container",{$0.containers.append("daily")}), ("wrong-environment",{$0.environment="Production"}),
                ("app-group",{$0.groups=["daily"]}), ("key-group",{$0.keyGroup="shared"}),
                ("account",{$0.owner="synthetic-B"}), ("account-missing",{$0.owner=""}),
                ("shared-dir",{$0.directory="mock-daily"}), ("escape",{$0.directory="../daily"}),
                ("wrong-library",{$0.library="daily"}), ("old-migration",{$0.legacySource=trapFile.path})]
            for (name, change) in mutations {
                var bad = Policy(); change(&bad)
                try blocked(name,.profile) { _ = try OfflineLibrary.launch(bad,scratch:scratch) }
            }
            let root = scratch.appendingPathComponent(Policy().directory)
            try fm.createSymbolicLink(at: root, withDestinationURL:daily)
            try blocked("symlink",.path,metadata:true) { _ = try OfflineLibrary.launch(Policy(),scratch:scratch) }
            try fm.removeItem(at:root)
            let folder = root.appendingPathComponent("PromptDock Trial", isDirectory:true)
            try fm.createDirectory(at:folder, withIntermediateDirectories:true)
            let old = folder.appendingPathComponent("default.store")
            try fm.linkItem(at:trapFile,to:old)
            try blocked("hardlink",.path,metadata:true) { _ = try OfflineLibrary.launch(Policy(),scratch:scratch) }
            try fm.removeItem(at:old)
            // A real on-disk old schema with a synthetic row. No authority to migrate it.
            try makeOldStore(old)
            let original = try Data(contentsOf:old)
            try blocked("unmarked-old-store",.origin,metadata:true) { _ = try OfflineLibrary.launch(Policy(),scratch:scratch) }
            try Data("daily".utf8).write(to:root.appendingPathComponent("scope.json"))
            try blocked("foreign-stamp",.origin,metadata:true) { _ = try OfflineLibrary.launch(Policy(),scratch:scratch) }
            let after = try Data(contentsOf:old); precondition(original == after)
            try fm.moveItem(at:root,to:scratch.appendingPathComponent("quarantine"))
            let app = try OfflineLibrary.launch(Policy(),scratch:scratch)
            let first = try app.snapshot(); precondition(first.prompts.isEmpty && Audit.count("actual.open") == 1 && Audit.count("keychain.mock") == 0 && Audit.count("network.mock") == 0)
            Audit.report("empty-first-start")
            try app.add("sample-1"); try app.backup(); try app.add("sample-2")
            precondition(Audit.count("write") == 2 && Audit.count("backup.write") == 1 && Audit.count("keychain.mock") == 1)
            Audit.report("save-backup-edit")
        } else {
            let store = scratch.appendingPathComponent(Policy().directory + "/PromptDock Trial/default.store")
            let held = scratch.appendingPathComponent("held")
            try fm.moveItem(at:store,to:held)
            try fm.copyItem(at:scratch.appendingPathComponent("quarantine/PromptDock Trial/default.store"),to:store)
            try blocked("old-store-swapped",.origin,metadata:true) { _ = try OfflineLibrary.launch(Policy(),scratch:scratch) }
            try fm.removeItem(at:store); try fm.moveItem(at:held,to:store)
            let app = try OfflineLibrary.launch(Policy(),scratch:scratch)
            let two = try app.snapshot()
            precondition(Set(two.prompts.map(\.title)) == ["sample-1","sample-2"] && Audit.count("actual.open") == 1)
            let archive = try app.readArchive()
            Audit.report("new-process-reopen")
            var other = Policy(); other.library = "daily"
            let json = JSONEncoder(); json.outputFormatting = [.sortedKeys]
            let bare = try BackupService.encode(two)
            // Same synthetic key, same fields but wrong library: authentication must still fail.
            let foreign = try AES.GCM.seal(bare,using:SymmetricKey(data:SHA256.hash(data:Data("offline fixture \(device)".utf8))),authenticating:json.encode(other) + Data("current".utf8)).combined!
            try blocked("foreign-backup",.archive,metadata:true,key:true) { try app.restore(foreign) }
            try blocked("untagged-backup",.archive,metadata:true,key:true) { try app.restore(bare) }
            var broken = archive; broken[0] ^= 1
            try blocked("tampered",.archive,metadata:true,key:true) { try app.restore(broken) }
            try blocked("wrong-slot",.archive,metadata:true,key:true) { try app.restore(archive,safety:true) }
            let unchanged = try app.snapshot(); precondition(unchanged.prompts == two.prompts)
            let expected = canonical(two)
            let live = try app.mockRequest()
            try live(archive)
            let one = try app.snapshot(); precondition(one.prompts == expected.prompts.filter { $0.title == "sample-1" } && one.categories == expected.categories && Audit.count("write") == 1)
            Audit.report("live-reply-replace-and-safety-copy")
            try app.restore(app.readArchive(safety:true),safety:true)
            let restored = try app.snapshot(); precondition(restored.prompts == expected.prompts && restored.categories == expected.categories)
            Audit.report("undo-restore")
            let reply = try app.mockRequest(); precondition(Audit.count("network.mock") == 1)
            Audit.report("mock-request-only")
            app.invalidate()
            try blocked("late-success",.revoked) { try reply(archive) }
            try blocked("revoked-save",.revoked) { try app.add("stale") }
            try blocked("revoked-backup",.revoked) { try app.backup() }
            let checked = try OfflineLibrary.launch(Policy(),scratch:scratch).snapshot()
            precondition(checked.prompts == expected.prompts && checked.categories == expected.categories)
            Audit.report("final-reopen")
        }
        let bytes = try Data(contentsOf:trapFile); precondition(bytes == sentinel)
        precondition(tryNames(daily) == ["default.store"])
        Audit.report("sentinel-" + CommandLine.arguments[2])
    }
    static func tryNames(_ dir: URL) -> [String] { (try? fm.contentsOfDirectory(atPath:dir.path)) ?? [] }
    static func makeOldStore(_ url: URL) throws {
        let schema = Schema([Prompt.self,PromptCategory.self])
        let config = ModelConfiguration(schema:schema,url:url,cloudKitDatabase:.none)
        let old = try ModelContainer(for:schema,configurations:[config])
        old.mainContext.insert(Prompt(title:"legacy",category:"Old",content:"not for import"))
        try old.mainContext.save()
    }
}
