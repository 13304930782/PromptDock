import CloudKit
import Combine
import CryptoKit
import Foundation
import os

/// Call only after opt-in. Use the same transport for a read and its conditional write.
@MainActor
final class CloudTransport {
    private enum Failure: Error {
        case invalidPayload, invalidRecord, staleAccount, unavailableAccount
    }

    private static let maximumBytes = 32 * 1024 * 1024
    private static let recordType = "PDLibrary"
    private lazy var container = CKContainer(identifier: "iCloud.com.banghequ.PromptDock")
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    private let observer: AnyCancellable
    private var lastRead: (account: String, changeTag: String?)?

    init() {
        // Invalidate synchronously on the posting thread, even for A → B → A.
        observer = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable [invalidated] _ in invalidated.withLock { $0 = true } }
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !invalidated.withLock({ $0 }) else { throw Failure.staleAccount }
    }

    func account() async throws -> String {
        #if targetEnvironment(simulator)
        throw Failure.unavailableAccount
        #else
        try check()
        let status = try await container.accountStatus()
        try check()
        guard status == .available else { throw Failure.unavailableAccount }
        let name = try await container.userRecordID().recordName
        try check()
        guard !name.isEmpty, name != CKCurrentUserDefaultName else { throw Failure.unavailableAccount }
        return SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        #endif
    }

    private func verify(_ expected: String) async throws {
        try check()
        let current = try await account()
        try check()
        guard current == expected else { throw Failure.staleAccount }
    }

    private func recordID(_ account: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "PDLibrary-" + account)
    }

    func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
        lastRead = nil
        try await verify(account)
        try check()
        let id = recordID(account)
        let record: CKRecord?
        do {
            record = try await container.privateCloudDatabase.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            record = nil
        }
        try check()
        let library = try record.map { try decode($0, id: id) }
        try await verify(account)
        try check()
        lastRead = (account, record?.recordChangeTag)
        return (library, record)
    }

    private func decode(_ record: CKRecord, id: CKRecord.ID) throws -> CloudLibrary {
        guard record.recordID == id, record.recordType == Self.recordType,
              record.recordChangeTag != nil,
              let asset = record["payload"] as? CKAsset,
              let url = asset.fileURL, url.isFileURL else { throw Failure.invalidRecord }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize,
              (1...Self.maximumBytes).contains(size) else { throw Failure.invalidPayload }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: size + 1), data.count == size,
              let library = try? JSONDecoder().decode(CloudLibrary.self, from: data)
        else { throw Failure.invalidPayload }
        return library
    }

    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
        // Even initial creation requires a confirmed miss, never a failed fetch.
        guard let read = lastRead, read.account == account, read.changeTag == record?.recordChangeTag
        else { throw Failure.invalidRecord }
        lastRead = nil
        try check()
        let id = recordID(account)
        let target = record ?? CKRecord(recordType: Self.recordType, recordID: id)
        guard target.recordID == id, target.recordType == Self.recordType,
              target.changedKeys().isEmpty,
              record == nil || target.recordChangeTag != nil else { throw Failure.invalidRecord }

        let data = try JSONEncoder().encode(library)
        guard (1...Self.maximumBytes).contains(data.count) else { throw Failure.invalidPayload }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url, options: .atomic)
        target["payload"] = CKAsset(fileURL: url)
        let operation = CKModifyRecordsOperation(recordsToSave: [target], recordIDsToDelete: nil)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = false // Default zone; surface the single record's error below.
        let cancellation = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable _ in operation.cancel() }
        defer { cancellation.cancel() }

        try await verify(account)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                operation.modifyRecordsResultBlock = { result in
                    if case .failure(let error as CKError) = result,
                       let itemError = error.partialErrorsByItemID?[id] {
                        continuation.resume(throwing: itemError)
                    } else {
                        continuation.resume(with: result)
                    }
                }
                do {
                    try check()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                container.privateCloudDatabase.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
        try await verify(account)
        try check()
    }
}
