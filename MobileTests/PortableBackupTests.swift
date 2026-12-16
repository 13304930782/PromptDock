import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import PromptDockMobile

@MainActor
final class PortableBackupTests: XCTestCase {
    func testCancelledUnlockCannotReplaceNewFilePreview() async throws {
        var selection = BackupSelection()
        let old = selection.begin()
        let bytes = fixture
        let secret = password
        let delayed = Task { try await PortableBackup.open(bytes, password: secret) }
        selection.reset()
        XCTAssertThrowsError(try selection.check(old))
        let next = selection.begin()
        _ = try await delayed.value
        XCTAssertThrowsError(try selection.check(old))
        XCTAssertNoThrow(try selection.check(next))
        let third = selection.begin()
        XCTAssertThrowsError(try selection.check(next))
        XCTAssertNoThrow(try selection.check(third))
    }

    private typealias Backup = PortableBackup
    private let password = " café\u{0}backup "

    // Independent Node crypto fixture: pbkdf2Sync(NFC UTF-8, 00...0f, 600000, 32,
    // 'sha256'), AES-256-GCM with IV 10...1b and the full 48-byte header as AAD.
    private let fixture = Data(base64Encoded:
        "UERCQUNLVVABAQEAAAknwAAAAAwAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobR8tbb2BSduIgL/DTx5hGeDX5d27EihaxnQ4grA=="
    )!

    private func library(version: String = "test") -> PromptDockBackup {
        PromptDockBackup(formatVersion: 2, createdAt: Date(timeIntervalSince1970: 123),
                         appVersion: version, prompts: [], categories: [])
    }

    private func linkedLibrary() -> PromptDockBackup {
        var snapshot = library()
        let date = snapshot.createdAt
        let prompt = UUID(), tag = UUID()
        snapshot.categories = [.init(id: UUID(), name: "Café", systemImage: "folder", sortOrder: 0,
                                     createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)]
        snapshot.prompts = [.init(id: prompt, title: "Private title", category: " cafe ", content: "Private text",
                                  createdDate: date, updatedDate: date, isFavorite: true)]
        snapshot.versions = [.init(id: UUID(), promptID: prompt, title: "Old", category: "Historical only",
                                   content: "Private history", createdAt: date)]
        snapshot.tags = [.init(id: tag, name: "Private tag", color: .blue, promptIDs: [prompt], createdAt: date)]
        snapshot.smartCollections = [.init(id: UUID(), name: "Private rule", query: "Private query", category: "CAFÉ",
                                           tagIDs: [tag], favoriteOnly: true, updatedWithinDays: 7, matchAll: true, createdAt: date)]
        snapshot.variableDefinitions = [.init(id: UUID(), promptID: prompt, name: "Private variable", label: "Label",
                                              defaultValue: "Private value", order: 0, isRepeatable: false)]
        return snapshot
    }

    func testDiagnosticsAcceptValidLinksAndLeaveSnapshotIntact() throws {
        XCTAssertTrue(LibraryBackupValidation.issues(in: library()).isEmpty)
        var snapshot = linkedLibrary()
        for category in [snapshot.smartCollections[0].category, nil, ""] {
            snapshot.smartCollections[0].category = category
            let before = try BackupService.encode(snapshot)
            XCTAssertTrue(LibraryBackupValidation.issues(in: snapshot).isEmpty)
            XCTAssertEqual(try BackupService.encode(snapshot), before)
            XCTAssertNoThrow(try LibraryBackupValidation.validate(snapshot))
        }
    }

    func testDiagnosticsCountEveryBrokenLinkWithoutRepairOrDisclosure() {
        var snapshot = linkedLibrary()
        let absent = UUID()
        snapshot.prompts[0].category = "Private missing category"
        snapshot.versions[0].promptID = absent
        snapshot.tags[0].promptIDs += [absent, absent]
        snapshot.smartCollections[0].tagIDs += [absent, absent]
        snapshot.smartCollections[0].category = "Private missing rule"
        snapshot.variableDefinitions[0].promptID = absent
        snapshot.variableDefinitions[0].name = "  "
        snapshot.categories[0].sortOrder = Int.max
        let before = snapshot
        let expected = ["missingPromptCategory": 1, "orphanVersion": 1, "orphanVariable": 1,
                        "missingTagMember": 2, "duplicateTagMember": 1, "missingCollectionTag": 2,
                        "duplicateCollectionTag": 1, "missingCollectionCategory": 1,
                        "invalidOrder": 1, "emptyVariableName": 1]
        XCTAssertEqual(LibraryBackupValidation.issues(in: snapshot), expected)
        XCTAssertEqual(snapshot, before)
        XCTAssertThrowsError(try LibraryBackupValidation.validate(snapshot))
        XCTAssertTrue(LibraryBackupValidation.issues(in: linkedLibrary()).isEmpty)
    }

    func testDiagnosticsContinueThroughDuplicateIdentitiesAndInvalidFields() {
        var snapshot = linkedLibrary()
        let original = snapshot
        snapshot.prompts += original.prompts
        snapshot.categories += original.categories
        snapshot.versions += original.versions + original.versions
        snapshot.tags += original.tags
        snapshot.smartCollections += original.smartCollections
        snapshot.variableDefinitions += original.variableDefinitions + original.variableDefinitions
        snapshot.variableDefinitions[1].id = UUID()
        snapshot.variableDefinitions[2].name = "Other name"
        snapshot.prompts[1].title = ""
        snapshot.categories[1].iconKind = .emoji
        let before = snapshot
        XCTAssertEqual(LibraryBackupValidation.issues(in: snapshot), [
            "duplicatePromptID": 1, "duplicateCategoryID": 1, "duplicateVersionID": 2,
            "duplicateTagID": 1, "duplicateCollectionID": 1, "duplicateVariableID": 1,
            "duplicateCategoryName": 1, "variableIDConflict": 1, "variableNameConflict": 1,
            "invalidPrompt": 1, "invalidEmoji": 1
        ])
        XCTAssertEqual(snapshot, before)
        XCTAssertThrowsError(try LibraryBackupValidation.validate(snapshot))
    }

    func testDiagnosticsKeepScanningAfterFormatFailure() {
        var snapshot = linkedLibrary()
        snapshot.formatVersion = PromptDockBackup.currentFormatVersion + 1
        snapshot.categories[0].iconKind = .localImage
        var extra = snapshot.categories[0]
        extra.id = UUID()
        extra.name = " "
        snapshot.categories.append(extra)
        snapshot.tags[0].promptIDs.append(UUID())
        XCTAssertEqual(LibraryBackupValidation.issues(in: snapshot), [
            "unsupportedVersion": 1, "invalidImage": 1, "invalidCategory": 1, "missingTagMember": 1
        ])
    }

    func testDiagnosticsDoNotReplaceMergeConflictChecks() {
        let local = linkedLibrary()
        var incoming = local
        XCTAssertNoThrow(try LibraryBackupValidation.validate(incoming, mergingWith: local))
        incoming.variableDefinitions[0].id = UUID()
        XCTAssertTrue(LibraryBackupValidation.issues(in: incoming).isEmpty)
        XCTAssertThrowsError(try LibraryBackupValidation.validate(incoming, mergingWith: local))
        incoming = local
        incoming.variableDefinitions[0].name = "Different"
        XCTAssertTrue(LibraryBackupValidation.issues(in: incoming).isEmpty)
        XCTAssertThrowsError(try LibraryBackupValidation.validate(incoming, mergingWith: local))
    }

    func testConfirmedArchiveOpensToExactOriginalJSON() async throws {
        let snapshot = library()
        let archive = try await BackupArchive(snapshot, password: password, confirmation: password)
        XCTAssertEqual(archive.type, .promptDockBackup)
        let opened = try await Backup.open(archive.data, password: password)
        XCTAssertEqual(opened, try BackupService.encode(snapshot))
    }

    func testPlainArchiveStillExportsOriginalJSONWithoutConfirmation() async throws {
        let snapshot = library()
        let archive = try await BackupArchive(snapshot, password: nil, confirmation: nil)
        XCTAssertEqual(archive.type, .json)
        XCTAssertEqual(archive.data, try BackupService.encode(snapshot))
    }

    func testFailedVerificationLeavesExistingDestinationUntouched() async throws {
        let snapshot = library()
        let original = try BackupService.encode(snapshot)
        let sealed = try await Backup.seal(original, password: password)
        try await BackupArchive.verify(sealed: sealed, original: original, confirmation: password)

        try await assertRejectedBeforeWrite {
            try await BackupArchive(snapshot, password: password, confirmation: password + " ").data
        }
        var damaged = sealed
        damaged[damaged.count - 1] ^= 1
        let other = try BackupService.encode(library(version: "next"))
        for (candidate, expected, confirmation) in [
            (sealed, original, password + " "), (damaged, original, password), (sealed, other, password)
        ] {
            try await assertRejectedBeforeWrite {
                try await BackupArchive.verify(sealed: candidate, original: expected, confirmation: confirmation)
                return candidate
            }
        }
    }

    private func assertRejectedBeforeWrite(line: UInt = #line, prepare: () async throws -> Data) async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = Data("existing backup".utf8)
        try previous.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        if let bytes = try? await prepare() {
            XCTFail("Unverified bytes reached the writer", line: line)
            try bytes.write(to: destination, options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: destination), previous, line: line)
    }

    func testInteroperabilityWithIndependentV1FileAndNonzeroDataIndices() async throws {
        let slice = (Data(repeating: 0xff, count: 23) + fixture).dropFirst(23)
        XCTAssertEqual(try Backup.classify(slice), .encrypted)
        let opened = try await Backup.open(slice, password: " cafe\u{301}\u{0}backup ")
        XCTAssertEqual(opened, Data("portable ✅".utf8))
    }

    func testPasswordsAreNonemptyAndPreserveWhitespaceAndUnicode() {
        XCTAssertFalse(Backup.validPassword(""))
        for value in ["a", " ", "\n", "🔑", "密", "\u{0}"] {
            XCTAssertTrue(Backup.validPassword(value))
            XCTAssertTrue(Backup.passwordsMatch(value, value))
        }
        XCTAssertTrue(Backup.passwordsMatch("é", "e\u{301}"))
        XCTAssertFalse(Backup.passwordsMatch("a", "A"))
        XCTAssertFalse(Backup.passwordsMatch("a", "ａ"))
        XCTAssertFalse(Backup.passwordsMatch("a", "a "))
        XCTAssertFalse(Backup.passwordsMatch(" a", "a"))
        let limit = String(repeating: "é", count: 512 * 1024)
        XCTAssertTrue(Backup.validPassword(limit))
        XCTAssertFalse(Backup.validPassword(limit + "a"))
    }

    func testRandomizedSealingWithSingleSpaceAndOpaqueBinaryPayload() async throws {
        let secret = Data("confidential library contents that must not leak".utf8)
        let payload = (Data([42]) + secret + Data([0, 255])).dropFirst()
        let first = try await Backup.seal(payload, password: " ")
        let second = try await Backup.seal(payload, password: " ")
        XCTAssertEqual(first.count, payload.count + 64)
        XCTAssertNil(first.range(of: secret))
        XCTAssertNotEqual(first[20..<36], second[20..<36]) // salt
        XCTAssertNotEqual(first[36..<48], second[36..<48]) // nonce
        XCTAssertNotEqual(first.dropFirst(48), second.dropFirst(48))
        let result = try await Backup.open(first, password: " ")
        XCTAssertEqual(result, payload)
    }

    func testWrongPasswordAndAuthenticationFailuresAreIndistinguishable() async {
        await expect(.unlockFailed) { try await Backup.open(fixture, password: " café\u{0}changed ") }
        await expect(.unlockFailed) { try await Backup.open(fixture, password: "café\u{0}backup") }
        for offset in [20, 36, 48, fixture.count - 1] { // salt, nonce, ciphertext, tag
            var damaged = fixture
            damaged[offset] ^= 1
            await expect(.unlockFailed) { try await Backup.open(damaged, password: password) }
        }
    }

    func testRejectsEveryTruncationAndExtraBytes() throws {
        for count in 0..<fixture.count {
            XCTAssertThrowsError(try Backup.classify(fixture.prefix(count)))
        }
        XCTAssertThrowsError(try Backup.classify(fixture + Data([0])))
    }

    func testNoAlgorithmDowngradeOrUnboundedWorkFactorOrLength() async {
        for offset in 0..<20 {
            var changed = fixture
            changed[offset] = 255
            let failure: Backup.Failure = (8..<16).contains(offset) ? .unsupported : .invalidFile
            XCTAssertThrowsError(try Backup.classify(changed)) { error in
                XCTAssertEqual(error as? Backup.Failure, failure)
            }
            // Even with an invalid password, structural checks must win before the KDF.
            await expect(failure) { try await Backup.open(changed, password: "") }
        }
    }

    func testLegacyJSONClassificationNeverMakesOpenFallBackToPlaintext() async throws {
        let plain = Data("\u{feff} \n {\"formatVersion\":1,\"prompts\":[],\"categories\":[]}".utf8)
        XCTAssertEqual(try Backup.classify(plain), .plain)
        await expect(.invalidFile) { try await Backup.open(plain, password: password) }
        for text in ["", " ", "{}", "[]", "{broken", "{\"formatVersion\":1}", "not a backup"] {
            XCTAssertThrowsError(try Backup.classify(Data(text.utf8)))
        }
    }

    func testInvalidInputsAndLimits() async {
        await expect(.invalidPassword) { try await Backup.seal(fixture, password: "") }
        await expect(.invalidPassword) { try await Backup.open(fixture, password: "") }
        await expect(.invalidFile) { try await Backup.seal(Data(), password: password) }
        XCTAssertEqual(Backup.maximumFileBytes, BackupService.maximumBackupByteCount + 64)
        let oversized = Data(count: Backup.maximumFileBytes + 1)
        XCTAssertThrowsError(try Backup.classify(oversized)) { error in
            XCTAssertEqual(error as? Backup.Failure, .tooLarge)
        }
        await expect(.tooLarge) { try await Backup.open(oversized, password: password) }
        await expect(.tooLarge) { try await Backup.seal(oversized.dropLast(64), password: password) }
    }

    func testCancelledWorkReturnsNoBytes() async {
        let task = Task { () throws -> Data in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Backup.open(fixture, password: password)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled operation succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRecordProductionCostForOneMiB() async throws {
        let payload = Data(repeating: 42, count: 1024 * 1024)
        let start = ContinuousClock.now
        let file = try await Backup.seal(payload, password: password)
        let sealed = ContinuousClock.now
        let result = try await Backup.open(file, password: password)
        let end = ContinuousClock.now
        XCTAssertEqual(result, payload)
        let timing = XCTAttachment(string: "1 MiB seal: \(sealed - start); open: \(end - sealed)")
        timing.lifetime = .keepAlways
        add(timing)
    }

    private func expect(_ failure: Backup.Failure, operation: () async throws -> Data) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(failure)")
        } catch {
            XCTAssertEqual(error as? Backup.Failure, failure)
        }
    }
}
