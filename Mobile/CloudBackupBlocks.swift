import CloudKit
import Combine
import Foundation

extension CloudTransport {
    private static let blockBatchSize = 32

    private func blockID(_ digest: String, account: String) -> CKRecord.ID {
        #if PD_MAIN_LAB
        let prefix = MainLabScope.cloudPrefix
        #else
        let prefix = "PDLibrary"
        #endif
        return CKRecord.ID(recordName: "\(prefix)-\(account)-blockV1-\(digest)")
    }

    func fetchBlocks(_ ids: [String], account: String) async throws -> [String: Data] {
        try check()
        let unique = Array(Set(ids))
        guard unique.allSatisfy({ id in
            id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }) else { throw Failure.invalidPayload }

        try await verify(account)
        var blocks: [String: Data] = [:]
        var remaining = Self.maximumBytes
        for start in stride(from: 0, to: unique.count, by: Self.blockBatchSize) {
            let batch = Array(unique[start...].prefix(Self.blockBatchSize))
            let missing = try await readBlockBatch(batch, account: account, limit: remaining) { id, data in
                blocks[id] = data
                remaining -= data.count
            }
            guard missing.isEmpty else { throw Failure.invalidRecord }
        }
        try await verify(account)
        return blocks
    }

    func ensureBlocks(_ blocks: [String: Data], account: String) async throws {
        var remaining = Self.maximumBytes
        for (id, data) in blocks {
            try check()
            guard !data.isEmpty, data.count <= remaining, BackupTree.digest(data) == id
            else { throw Failure.invalidCandidate }
            remaining -= data.count
        }

        try await verify(account)
        let ids = Array(blocks.keys)
        for start in stride(from: 0, to: ids.count, by: Self.blockBatchSize) {
            let batch = Array(ids[start...].prefix(Self.blockBatchSize))
            let compare: (String, Data) throws -> Void = { id, data in
                guard blocks[id] == data else { throw Failure.invalidPayload }
            }
            let missing = try await readBlockBatch(batch, account: account, limit: Self.maximumBytes, consume: compare)
            guard !missing.isEmpty else { continue }
            try await createBlocks(missing, from: blocks, account: account)
            // A save response may point to the staged file. Fetch the server assets
            // again, including any concurrent writer's winning records.
            let absent = try await readBlockBatch(missing, account: account, limit: Self.maximumBytes, consume: compare)
            guard absent.isEmpty else { throw Failure.invalidRecord }
        }
        try await verify(account)
    }

    // Only an explicit per-record unknownItem permits creation. Validate and
    // consume one asset at a time so an inventory doesn't retain a second tree.
    private func readBlockBatch(_ ids: [String], account: String, limit: Int,
                                consume: (String, Data) throws -> Void) async throws -> [String] {
        try check()
        let keys = ids.map { blockID($0, account: account) }
        let results = try await container.privateCloudDatabase.records(for: keys, desiredKeys: ["payload"])
        try check()
        guard results.count == keys.count else { throw Failure.invalidRecord }
        var missing: [String] = []
        var remaining = limit
        for (id, key) in zip(ids, keys) {
            try check()
            guard let record = try Self.archiveRecord(key, in: results) else {
                missing.append(id)
                continue
            }
            guard record.recordID == key, record.recordType == "PDLibrary",
                  record.recordChangeTag?.isEmpty == false,
                  let asset = record["payload"] as? CKAsset,
                  let url = asset.fileURL, url.isFileURL else { throw Failure.invalidRecord }
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= remaining
            else { throw Failure.invalidPayload }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: size + 1), data.count == size,
                  BackupTree.digest(data) == id else { throw Failure.invalidPayload }
            remaining -= size
            try consume(id, data)
        }
        return missing
    }

    private func createBlocks(_ ids: [String], from blocks: [String: Data], account: String) async throws {
        var files: [URL] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        let records = try ids.map { id -> CKRecord in
            try check()
            guard let data = blocks[id] else { throw Failure.invalidCandidate }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            files.append(url)
            do { try data.write(to: url, options: .atomic) }
            catch { throw Failure.localStaging }
            let record = CKRecord(recordType: "PDLibrary", recordID: blockID(id, account: account))
            record["payload"] = CKAsset(fileURL: url)
            return record
        }

        let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: nil)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = false
        let cancellation = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable _ in operation.cancel() }
        defer { cancellation.cancel() }
        try await verify(account)
        do {
            try await withTaskCancellationHandler {
                try check()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    operation.modifyRecordsResultBlock = { continuation.resume(with: $0) }
                    container.privateCloudDatabase.add(operation)
                }
            } onCancel: {
                operation.cancel()
            }
        } catch let error as CKError {
            try check()
            if error.code == .partialFailure, let failures = error.partialErrorsByItemID, !failures.isEmpty {
                for cause in failures.values where (cause as? CKError)?.code != .serverRecordChanged {
                    throw cause
                }
            } else if error.code != .serverRecordChanged {
                throw error
            }
        }
        try await verify(account)
    }
}
