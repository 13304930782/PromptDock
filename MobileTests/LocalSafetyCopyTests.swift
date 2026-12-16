import XCTest
@testable import PromptDockMobile

final class LocalSafetyCopyTests: XCTestCase {
    private func fixture() -> PromptDockBackup {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return PromptDockBackup(
            formatVersion: PromptDockBackup.currentFormatVersion, createdAt: date, appVersion: "test",
            prompts: [.init(id: UUID(), title: "Private draft", category: "Notes",
                            content: "Confidential text \(UUID().uuidString)", createdDate: date,
                            updatedDate: date, isFavorite: true)],
            categories: [.init(id: UUID(), name: "Notes", systemImage: "folder", sortOrder: 0,
                               createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)]
        )
    }

    func testLocalRecoveryAndDiscardPreserveEarlierCopy() throws {
        let backup = fixture()
        let json = try BackupService.encode(backup)
        XCTAssertFalse(LocalSafetyCopy.recognizes(json))
        XCTAssertThrowsError(try LocalSafetyCopy.open(json))
        let first = try LocalSafetyCopy.write(backup)
        defer { LocalSafetyCopy.discard(first) }
        let bytes = try Data(contentsOf: first)
        XCTAssertTrue(LocalSafetyCopy.recognizes(bytes))
        XCTAssertNil(bytes.range(of: Data(backup.prompts[0].content.utf8)))
        XCTAssertLessThanOrEqual(bytes.count, json.count + 128)
        for url in [first, first.deletingLastPathComponent()] {
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }

        let second = try LocalSafetyCopy.write(backup)
        defer { LocalSafetyCopy.discard(second) }
        XCTAssertNotEqual(second, first)
        let other = try Data(contentsOf: second)
        XCTAssertNotEqual(bytes, other)
        XCTAssertEqual(try LocalSafetyCopy.open(other), json)
        LocalSafetyCopy.discard(second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let retained = try Data(contentsOf: first)
        XCTAssertEqual(retained, bytes)
        XCTAssertEqual(try BackupService.decode(LocalSafetyCopy.open(retained)), backup)
    }

    func testMixedCopiesSortNewestFirstAndLeavePlaintextUntouched() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "PromptDock/Backups", directoryHint: .isDirectory)
        let receipts = root.appending(path: "PromptDock.backup.private", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.createDirectory(at: receipts, withIntermediateDirectories: true)
        let legacy = receipts.appendingPathComponent("before-restore.json")
        let old = folder.appendingPathComponent("Before latest iCloud merge.json")
        let original = fixture()
        let bytes = try BackupService.encode(original)
        try bytes.write(to: old)
        try bytes.write(to: legacy)
        try Data().write(to: receipts.appendingPathComponent("confirmed.json"))
        let new = try LocalSafetyCopy.write(fixture(), reason: .beforeRestore, in: folder)
        for (index, url) in [old, legacy, new].enumerated() {
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        XCTAssertEqual(LocalSafetyCopy.entries(in: root).map(\.url), [new, legacy, old])
        for url in [legacy, old] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertEqual(try BackupService.decode(Data(contentsOf: url)), original)
            XCTAssertThrowsError(try LocalSafetyCopy.read(url))
        }
    }

    func testProtectionRequiresVerifiedFileContentsRatherThanExtension() async throws {
        let backup = fixture()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try LocalSafetyCopy.write(backup, in: folder)
        let inspector = LocalSafetyCopy.Inspector.shared
        let encrypted = await inspector.protection(of: file)
        XCTAssertEqual(encrypted, .encrypted)
        var damaged = try Data(contentsOf: file)
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        let invalid = await inspector.protection(of: file)
        XCTAssertEqual(invalid, .unknown)
        try BackupService.encode(backup).write(to: file)
        let plaintext = await inspector.protection(of: file)
        XCTAssertEqual(plaintext, .plaintext)
    }

    func testCorruptionAndTruncationCannotYieldPartialRecovery() throws {
        let url = try LocalSafetyCopy.write(fixture())
        defer { LocalSafetyCopy.discard(url) }
        let bytes = try Data(contentsOf: url)
        for index in [0, bytes.count / 2, bytes.count - 1] {
            var damaged = bytes
            damaged[index] ^= 1
            XCTAssertThrowsError(try LocalSafetyCopy.open(damaged))
            XCTAssertThrowsError(try LocalSafetyCopy.open(bytes.prefix(index)))
        }
    }

    func testInvalidLibraryAbortsWithoutReplacingExistingFile() throws {
        var backup = fixture()
        let url = try LocalSafetyCopy.write(backup)
        defer { LocalSafetyCopy.discard(url) }
        let original = try Data(contentsOf: url)
        backup.prompts[0].title = ""
        XCTAssertThrowsError(try LocalSafetyCopy.write(backup))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
