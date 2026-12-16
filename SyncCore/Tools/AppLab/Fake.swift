import CloudKit
import Foundation

@MainActor final class FakeBackup: BackupStore {
    static let shared = FakeBackup()

    private typealias Entry = (item: CloudSnapshot, value: CloudLibrary)
    private var head: CloudLibrary?
    func seed(_ value: CloudLibrary) { head = value }
    private var history: [Entry] = []
    private var staged: Entry?
    var stagedNewRevision: Bool? { staged != nil }

    private var didHold = false
    private var held: CheckedContinuation<Void, Error>?

    func account() async throws -> String {
        try Lab.authorize("mock.account")
        return "app-lab-synthetic"
    }

    func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
        try Lab.authorize("mock.legacy")
        return (nil, nil)
    }

    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
        try Lab.authorize("mock.write")
        // Backup must never write the legacy sync record.
        throw CKError(.permissionFailure)
    }

    func current(account: String) async throws -> (CloudLibrary?, CKRecord?) {
        try Lab.authorize("mock.current")
        let captured = head
        if Lab.scenario == "late", !didHold {
            didHold = true
            try await withCheckedThrowingContinuation { continuation in
                held = continuation
                Lab.log("held")
            }
            Lab.log("delivered")
            // Deliver the stale non-empty result to the real consumer, not an error.
        }
        return (captured, nil)
    }

    func release() {
        let continuation = held
        held = nil
        continuation?.resume()
    }

    func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
        try Lab.authorize("mock.publish")
        head = value
    }

    func snapshots(account: String) async throws -> [CloudSnapshot] {
        try Lab.authorize("mock.snapshots")
        return history.map { $0.item }
    }

    func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary {
        try Lab.authorize("mock.snapshot")
        if let staged, staged.item == item { return staged.value }
        guard let entry = history.first(where: { $0.item == item }) else { throw CKError(.unknownItem) }
        return entry.value
    }

    func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
        try Lab.authorize("mock.archive")
        staged = nil
        let items = history.map { $0.item }
        if history.first?.value.sameContent(as: library) == true { return items }
        let item = CloudSnapshot(id: UUID().uuidString, date: .now, count: library.library.prompts.count)
        staged = (item, library)
        return [item] + Array(items.prefix(CloudArchivePolicy.capacity - 1))
    }

    func commitArchive(_ item: CloudSnapshot, account: String) async throws {
        try Lab.authorize("mock.commitArchive")
        if history.first?.item == item { return }
        guard let staged, staged.item == item else { throw CKError(.serverRecordChanged) }
        history.insert(staged, at: 0)
        if history.count > CloudArchivePolicy.capacity { history.removeLast() }
        self.staged = nil
    }
}
