#if REVIEW_PANEL
import Foundation

/// Offline checks only. Each scenario owns a fresh directory and a fixed clock.
enum ReviewChecks {
    private struct Problem: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ message: String) { description = message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Problem(message) }
    }

    private struct Frame: Encodable {
        let event: String
        let pair: RPair
        let completed: [String]
        let remaining: [String]
        let active: Bool
    }

    private struct Evidence: Encodable {
        var kinds: [String: RKind] = [:]
        var automatic: [String: RChoice] = [:]
        var confirmed: [String: RChoice] = [:]
        var backups: [RPair] = []
        var frames: [Frame] = []
    }

    private final class Scenario {
        let folder: URL
        let seed: RPair
        var vault: RVault
        var evidence = Evidence()

        init(_ folder: URL, _ seed: RPair) throws {
            self.folder = folder
            self.seed = seed
            vault = try Self.open(folder, seed)
            let rows = RPlan.rows(seed)
            for row in rows {
                evidence.kinds[row.id] = row.kind
                evidence.automatic[row.id] = row.automatic
            }
            try record("seed", seed)
        }

        static func open(_ folder: URL, _ seed: RPair) throws -> RVault {
            let vault = try RVault(root: folder, seed: seed)
            vault.now = { Date(timeIntervalSince1970: 1_800_000_000) }
            return vault
        }

        func files() throws -> [String: Data] {
            var result: [String: Data] = [:]
            for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                result[url.lastPathComponent] = try Data(contentsOf: url)
            }
            return result
        }

        func record(_ event: String, _ expected: RPair) throws {
            let pair = try vault.read()
            evidence.frames.append(Frame(event: event, pair: pair, completed: vault.completed,
                                         remaining: vault.remaining, active: vault.active))
            try check(pair == expected, "\(event): unexpected record, history, baseline, queue or metadata change")
        }

        func zero() throws {
            let initial = try files()
            let snapshot = try vault.read()
            try check(RPlan.rows(snapshot) == RPlan.rows(seed), "unstable preview")
            try record("preview", seed)
            try check(try files() == initial, "preview changed files")
            try vault.begin(snapshot: snapshot, confirmed: [:], confirmDeletes: false)
            try check(try vault.step(), "empty selection scheduled work")
            try record("zero approvals", seed)
            try check(!vault.active && vault.completed.isEmpty && vault.remaining.isEmpty, "unexpected journal")
            try check(try files() == initial, "empty selection wrote state or backups")
        }

        func reject(_ error: RVault.Failure, _ label: String, _ expected: RPair, _ action: () throws -> Void) throws {
            let before = try files()
            do {
                try action()
                throw Problem("\(label): accepted; expected \(error)")
            } catch let failure as RVault.Failure {
                try check(failure == error, "\(label): got \(failure), expected \(error)")
            }
            try record("\(label): \(error)", expected)
            // Corruption injection creates invalid copy files but must not publish a journal.
            let after = try files()
            try check(before.allSatisfy { after[$0.key] == $0.value }, "\(label): changed existing files")
            try check(error == .backupInvalid || error == .unverified || before == after, "\(label): unexpected new files")
        }

        func backup(_ expected: RPair) throws {
            let saved = try vault.backup()
            evidence.backups.append(saved)
            try check(saved == expected, "decoded local/cloud backup differs from pre-write pair")
        }

        func begin(_ choices: [String: RChoice], deletes: Bool = false) throws {
            evidence.confirmed = choices
            try vault.begin(snapshot: seed, confirmed: choices, confirmDeletes: deletes)
            try check(vault.active && vault.remaining == choices.keys.sorted() && vault.completed.isEmpty,
                      "journal differs from approvals")
            try backup(seed)
            try record("approved", seed)
        }

        // Independent oracle: import only the generated versions, not the planner's result.
        @discardableResult func prefix(_ count: Int, _ event: String) throws -> RPair {
            let actual = try vault.read()
            let keys = evidence.confirmed.keys.sorted()
            try check(vault.completed == Array(keys.prefix(count)) && vault.remaining == Array(keys.dropFirst(count)),
                      "\(event): unexpected receipts")
            var expected = seed
            for id in keys.prefix(count) {
                let choice = evidence.confirmed[id]
                let local = choice == .keepCloud || choice == .deleteLocal
                var target = local ? expected.local : expected.cloud
                let source = local ? seed.cloud : seed.local
                guard var item = source.records[id], let result = (local ? actual.local : actual.cloud).records[id],
                      !result.version.isEmpty, result.version != item.version,
                      result.version != target.records[id]?.version else { throw Problem("\(id): missing item or reused version") }
                item.version = result.version
                item.deleted = choice == .deleteLocal || choice == .deleteCloud
                target.records[id] = item
                target.history.insert(id)
                target.revision += 1
                if local { expected.local = target } else { expected.cloud = target }
                expected.base[id] = item
            }
            try record(event, expected)
            return actual
        }

        @discardableResult func finish() throws -> RPair {
            let count = evidence.confirmed.count
            for index in vault.completed.count..<count {
                try check(try vault.step() == (index + 1 == count), "wrong completion at operation \(index + 1)")
            }
            try check(!vault.active, "completed journal still active")
            return try prefix(count, "complete")
        }
    }

    static func run(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sample = RPair.sample()
        var lines: [String] = []
        func test(_ name: String, _ seed: RPair, _ detail: String, _ body: (Scenario) throws -> Void) throws {
            let directory = root.appendingPathComponent(name)
            let report = root.appendingPathComponent(name + ".json")
            let summary = root.appendingPathComponent("summary.txt")
            var scenario: Scenario?
            do {
                try check(!FileManager.default.fileExists(atPath: directory.path), "fresh case directory required")
                let s = try Scenario(directory, seed)
                scenario = s
                try body(s)
                try encoder.encode(s.evidence).write(to: report, options: .atomic)
                lines.append("PASS \(name): \(detail)")
            } catch {
                let failure = Problem("FAIL \(name): \(error)")
                if let scenario { try? encoder.encode(scenario.evidence).write(to: report, options: .atomic) }
                lines.append(failure.description)
                try? lines.joined(separator: "\n").write(to: summary, atomically: true, encoding: .utf8)
                throw failure
            }
            try (lines.joined(separator: "\n") + "\n").write(to: summary, atomically: true, encoding: .utf8)
        }

        for name in ["Control", "Legacy", "Edit"] {
            let old: RPair
            do { old = try RPair.fixture(name) } catch { throw Problem("OLD \(name) fixture: \(error)") }
            let title = name == "Control" ? "D" : "A"
            try test("OLD-" + name, old, "zero writes; then only \(title) from cloud") { s in
                try s.zero()
                try check(s.evidence.automatic.isEmpty, "incomplete OLD pair suggested an automatic change")
                let matches = old.cloud.records.values.filter { $0.title == title && !$0.deleted }
                guard matches.count == 1, let id = matches.first?.id, let local = old.local.records[id],
                      local.text != matches.first?.text else { throw Problem("expected one divergent \(title)") }
                try s.begin([id: .keepCloud])
                let synced = try s.finish()
                try s.backup(old)
                try s.vault.beginRestore(snapshot:synced,original:old,keys:["local|"+id],confirmDeletes:false)
                try check(try s.vault.step(),"old restore did not finish")
                var after=try s.vault.read()
                after.local.records[id]?.version=local.version
                try check(after.local.records==old.local.records && after.cloud==old.cloud && after.pending==old.pending && after.local.origin==old.local.origin,"OLD restore mismatch")
                try s.backup(synced)
            }
        }

        let both: [String: RChoice] = ["prompt:email": .keepLocal, "prompt:story": .keepCloud]
        let safe: [String: RChoice] = ["prompt:local": .keepLocal, "prompt:cloud": .keepCloud]
        try test("preview", sample, "read-only; empty selection; pending, links and unapproved removals blocked") { s in
            try s.zero()
            try check(s.evidence.kinds["prompt:brief"] == .conflict && s.evidence.kinds["prompt:lost"] == .unknown,
                      "conflict or missing item misclassified")
            func denied(_ id: String, _ choice: RChoice, deletes: Bool) throws {
                try s.reject(.invalidSelection, id, sample) {
                    try s.vault.begin(snapshot: sample, confirmed: ["prompt:email": .keepLocal, id: choice], confirmDeletes: deletes)
                }
            }
            try denied("prompt:queued", .keepLocal, deletes: true)
            try denied("category:linked", .deleteLocal, deletes: true)
            try denied("prompt:remove", .deleteLocal, deletes: false)
            try denied("prompt:lost", .deleteCloud, deletes: true)
        }
        try test("partial", sample, "only approved overwrites in both directions and explicit deletion") { s in
            var choices = both
            choices["prompt:remove"] = .deleteLocal
            try s.begin(choices, deletes: true)
            try s.finish()
            try s.backup(sample)
        }
        try test("automatic", sample, "only two isolated additions; missing records not deleted") { s in
            try check(s.evidence.automatic == safe, "unexpected auto-safe set")
            try s.begin(s.evidence.automatic)
            try s.finish()
        }
        var risky = sample
        risky.cloud.history.insert("prompt:local")
        risky.cloud.records["prompt:cloud"]?.title = "  会议纪要 "
        risky.local.records["prompt:course"]?.text = "changed but linked to a deleted category"
        try test("unsafe", risky, "deletion history, duplicate title and missing dependency") { s in
            try check(s.evidence.automatic.isEmpty, "history or duplicate title allowed automatic copy")
            try s.reject(.invalidSelection, "missing link target", risky) {
                try s.vault.begin(snapshot: risky, confirmed: ["prompt:course": .keepLocal], confirmDeletes: false)
            }
        }
        var incomplete = sample
        incomplete.cloud.complete = false
        try test("incomplete", incomplete, "partial inventory blocks automatic copies") { s in
            try check(s.evidence.automatic.isEmpty, "partial inventory allowed automatic copy")
            try s.zero()
        }
        try test("stale-before", sample, "edit after preview") { s in
            var changed = sample
            changed.cloud.records["prompt:email"]?.version = "external"
            try s.vault.simulateExternalChange(changed)
            try s.reject(.stale, "old snapshot", changed) {
                try s.vault.begin(snapshot: sample, confirmed: both, confirmDeletes: false)
            }
        }
        try test("stale-between", sample, "edit after first receipt") { s in
            try s.begin(both)
            _ = try s.vault.step()
            var changed = try s.prefix(1, "first")
            changed.local.records["prompt:story"]?.text = "new local edit"
            try s.vault.simulateExternalChange(changed)
            try s.reject(.stale, "second write", changed) { _ = try s.vault.step() }
        }
        try test("concurrent", sample, "two instances share one journal; stale writer rejected") { s in
            let other = try Scenario.open(s.folder, sample)
            try s.begin(both)
            try s.reject(.stale, "competing plan", sample) {
                try other.begin(snapshot: sample, confirmed: safe, confirmDeletes: false)
            }
            _ = try other.read()
            _ = try s.vault.step()
            let first = try s.prefix(1, "first")
            try s.reject(.stale, "competing step", first) { _ = try other.step() }
            try s.finish()
        }
        try test("account", sample, "changed identity invalidates approval") { s in
            try s.begin(both)
            var changed = sample
            changed.identity = "offline/other"
            try s.vault.simulateExternalChange(changed)
            try s.reject(.stale, "account switch", changed) { _ = try s.vault.step() }
        }
        try test("expired", sample, "approval rejected at expiry") { s in
            try s.begin(both)
            s.vault.now = { Date(timeIntervalSince1970: 1_800_000_900) }
            try s.reject(.expired, "expired", sample) { _ = try s.vault.step() }
        }
        for fault in [RVault.Fault.badLocalBackup, .badCloudBackup] {
            try test(String(describing: fault), sample, "unverified copy blocks writes") { s in
                s.vault.fault = fault
                try s.reject(.backupInvalid, "corrupt backup", sample) {
                    try s.vault.begin(snapshot: sample, confirmed: both, confirmDeletes: false)
                }
                try check(!s.vault.active && s.vault.completed.isEmpty, "published unverified run")
            }
        }
        try test("cancel", sample, "cancel after one; reopen stays stopped") { s in
            try s.begin(both)
            _ = try s.vault.step()
            let first = try s.prefix(1, "first")
            try s.vault.cancel()
            s.vault = try Scenario.open(s.folder, sample)
            try check(!s.vault.active && s.vault.completed == ["prompt:email"], "cancel lost on reload")
            try check(try s.vault.step(), "cancelled run resumed")
            try s.record("cancelled", first)
        }
        try test("interrupt", sample, "durable first receipt; resume once without replay") { s in
            try s.begin(both)
            s.vault.fault = .afterWrite
            do { _ = try s.vault.step(); throw Problem("missing interruption") }
            catch RVault.Failure.interrupted {}
            let first = try s.prefix(1, "interrupted")
            s.vault = try Scenario.open(s.folder, sample)
            try s.vault.reconcile()
            try check(s.vault.operations == both && s.vault.active && s.vault.remaining == ["prompt:story"], "wrong restart plan or cursor")
            try s.record("reopened", first)
            let final = try s.finish()
            try check(final.cloud == first.cloud, "first write replayed")
            try check(try s.vault.step(), "completed run resumed")
            try s.record("idle", final)
        }
        try test("restore", sample, "changed records only; removal approved; both generations retained") { s in
            var choices = both
            try check(s.evidence.automatic["prompt:local"] == .keepLocal, "expected safe addition for restore")
            choices["prompt:local"] = .keepLocal
            try s.begin(choices)
            let synced = try s.finish()
            let copies = try s.files().filter { $0.key.hasSuffix("-local.json") || $0.key.hasSuffix("-cloud.json") }
            try check(copies.count == 2, "expected two original backup files")
            let keys: Set<String> = ["cloud|prompt:email", "local|prompt:story", "cloud|prompt:local"]
            try s.reject(.invalidSelection, "unchanged record", synced) {
                try s.vault.beginRestore(snapshot: synced, original: sample, keys: ["local|prompt:email"], confirmDeletes: true)
            }
            try s.reject(.invalidSelection, "unapproved removal of addition", synced) {
                try s.vault.beginRestore(snapshot: synced, original: sample, keys: keys, confirmDeletes: false)
            }
            try s.vault.beginRestore(snapshot: synced, original: sample, keys: keys, confirmDeletes: true)
            try s.backup(synced)
            try s.record("restore approved", synced)
            for _ in keys.sorted() { _ = try s.vault.step() }
            try check(!s.vault.active && s.vault.completed == keys.sorted(), "wrong restore receipts")
            let result = try s.vault.read()
            var expected = synced
            for key in keys.sorted() {
                let local = key.hasPrefix("local|")
                let id = String(key.dropFirst(6))
                var side = local ? expected.local : expected.cloud
                var item = (local ? sample.local : sample.cloud).records[id]
                if item != nil {
                    guard let version = (local ? result.local : result.cloud).records[id]?.version,
                          !version.isEmpty, version != item?.version, version != side.records[id]?.version
                    else { throw Problem("\(key): missing fresh restore version") }
                    item?.version = version
                }
                side.records[id] = item
                side.revision += 1
                if local { expected.local = side } else { expected.cloud = side }
            }
            try s.record("restored", expected)
            let files = try s.files()
            try check(copies.allSatisfy { files[$0.key] == $0.value }, "original backups lost or overwritten")
            try s.backup(synced)
        }
        try test("restore-stale", sample, "new edits block restore even with refreshed snapshot") { s in
            try s.begin(both)
            var changed = try s.finish()
            changed.cloud.records["prompt:email"]?.text = "edit after sync"
            try s.vault.simulateExternalChange(changed)
            try s.reject(.stale, "restore over edit", changed) {
                try s.vault.beginRestore(snapshot: changed, original: sample, keys: ["cloud|prompt:email"], confirmDeletes: true)
            }
            try s.backup(sample)
        }
    }
}
#endif
