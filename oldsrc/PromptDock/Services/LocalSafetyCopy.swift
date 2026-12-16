import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// A rollback file, not a portable export. Only the existing installation needs
/// to be able to open it. Never rotate or remove a key when discarding a file.
enum LocalSafetyCopy {
    #if OFFLINE_APP
    static let directory = LabRecord.root.appendingPathComponent("PromptDock", isDirectory: true)
        .appendingPathComponent("Backups", isDirectory: true)
    #else
    static let directory = URL.applicationSupportDirectory
        .appending(path: "PromptDock/Backups", directoryHint: .isDirectory)
    #endif
    static let fileExtension = "pdsafety"
    private static let magic = Data("PDSAFE01".utf8)
    private static let maximumSize = BackupService.maximumBackupByteCount + 128

    static func recognizes(_ data: Data) -> Bool {
        data.starts(with: magic)
    }

    static func open(_ data: Data) throws -> Data {
        guard data.count <= maximumSize else { throw BackupError.fileTooLarge }
        guard recognizes(data), let source = data.dropFirst(magic.count).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let header = data.prefix(magic.count + 1)
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(header.count))
        let key: SymmetricKey
        switch source {
        case 1: key = try keychainKey(create: false)
        #if (DEBUG && os(macOS)) || targetEnvironment(simulator)
        case 2: key = try developmentKey(create: false)
        #endif
        default: throw CocoaError(.fileReadCorruptFile)
        }
        let json = try AES.GCM.open(box, using: key, authenticating: header)
        guard json.count <= BackupService.maximumBackupByteCount else { throw BackupError.fileTooLarge }
        return json
    }

    private static func seal(_ json: Data) throws -> Data {
        let key: SymmetricKey
        var header = magic
        #if (DEBUG && os(macOS)) || targetEnvironment(simulator)
        do {
            key = try keychainKey(create: true)
            header.append(1)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == Int(errSecMissingEntitlement) {
            // Ad hoc builds may lack an application identifier. Never fall back
            // on a locked keychain, corrupt key or other transient failure.
            key = try developmentKey(create: true)
            header.append(2)
        }
        #else
        key = try keychainKey(create: true)
        header.append(1)
        #endif
        guard let combined = try AES.GCM.seal(json, using: key, authenticating: header).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        return header + combined
    }

    enum Reason: String {
        case beforeImport = "Before Import"
        case beforeSync = "Before iCloud"
        case beforeMerge = "Before latest iCloud merge"
        case beforeRestore = "Before iCloud restore"
    }

    struct Entry: Identifiable, Equatable {
        let url: URL
        let date: Date?
        var id: URL { url }
    }

    static func entries(in support: URL = .applicationSupportDirectory) -> [Entry] {
        #if OFFLINE_APP
        guard BackupService.acceptsExternalImports else { return [] }
        Audit.hit("import.metadata")
        #endif
        let folder = support.appending(path: "PromptDock/Backups", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        var files = (try? FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        // Only this old rollback file is a backup; adjacent JSON files are sync receipts.
        files.append(support.appending(path: "PromptDock.backup.private/before-restore.json"))
        return files.compactMap { url -> Entry? in
            guard ["json", fileExtension].contains(url.pathExtension),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return Entry(url: url, date: values.contentModificationDate ?? values.creationDate)
        }.sorted {
            if $0.date == $1.date { return $0.url.lastPathComponent > $1.url.lastPathComponent }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
    }

    enum Protection: Equatable, Sendable { case encrypted, plaintext, unknown }

    // Check one file at a time off the UI actor. Neither the extension nor
    // the magic alone proves the file is a valid protected snapshot.
    actor Inspector {
        static let shared = Inspector()

        func protection(of url: URL) -> Protection {
            guard !Task.isCancelled else { return .unknown }
            do {
                #if OFFLINE_APP
                guard BackupService.acceptsExternalImports else { return .unknown }
                Audit.hit("import.read")
                #endif
                let bytes = try BoundedFileReader.read(url: url, maximumByteCount: LocalSafetyCopy.maximumSize)
                if LocalSafetyCopy.recognizes(bytes) {
                    _ = try BackupService.decode(LocalSafetyCopy.open(bytes))
                    return .encrypted
                }
                _ = try BackupService.decode(bytes)
                return .plaintext
            } catch { return .unknown }
        }
    }

    static func read(_ url: URL) throws -> PromptDockBackup {
        #if OFFLINE_APP
        guard BackupService.acceptsExternalImports else { throw Denial.archive }
        Audit.hit("import.read")
        #endif
        let bytes = try BoundedFileReader.read(url: url, maximumByteCount: maximumSize)
        return try BackupService.decode(open(bytes))
    }

    static func write(_ backup: PromptDockBackup, reason: Reason = .beforeImport,
                      in folder: URL = directory) throws -> URL {
        #if REOPEN_LAB && OFFLINE_APP
        let destination: URL
        switch reason {
        case .beforeSync:
            destination = LabRecord.root.appendingPathComponent("Backups", isDirectory: true)
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) == nil else { throw Denial.path }
        case .beforeRestore: destination = directory
        default: throw Denial.path
        }
        guard folder.absoluteString == destination.absoluteString else { throw Denial.path }
        let folder = destination
        #elseif OFFLINE_APP
        // Only the mock cloud consumer needs a local safety file. Use our own
        // destination, never a caller-supplied security-scoped URL.
        guard reason == .beforeRestore, folder.absoluteString == directory.absoluteString else { throw Denial.path }
        let folder = directory
        #endif
        let json = try BackupService.encode(backup)
        guard json.count <= BackupService.maximumBackupByteCount else { throw BackupError.fileTooLarge }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "\(reason.rawValue) \(formatter.string(from: .now))-\(UUID().uuidString)"
        let url = folder.appendingPathComponent(name).appendingPathExtension(fileExtension)
        let sealed = try seal(json)
        #if OFFLINE_APP
        Audit.hit("safety.write")
        #endif
        try store(sealed, at: url)
        do {
            // Use the final path and fetch the key again, exactly as recovery
            // will after a relaunch. Compare wire bytes, not rounded Date values.
            #if OFFLINE_APP
            // The public URL reader is disabled. Only reopen the private file
            // just published above, never a URL passed to an import API.
            Audit.hit("safety.read")
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try handle.seekToEnd() == UInt64(sealed.count) else { throw Denial.archive }
            try handle.seek(toOffset:0)
            guard let bytes = try handle.read(upToCount:sealed.count), bytes == sealed else { throw Denial.archive }
            #else
            let bytes = try BoundedFileReader.read(url: url, maximumByteCount: maximumSize)
            #endif
            let recovered = try open(bytes)
            guard recovered == json else { throw CocoaError(.fileReadCorruptFile) }
            _ = try BackupService.decode(recovered)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static func discard(_ url: URL) {
        #if OFFLINE_APP
        // The isolated rollback is owned and cleaned up by OfflineLibrary.
        guard BackupService.acceptsExternalImports else { return }
        Audit.hit("import.metadata")
        #endif
        guard url.pathExtension == fileExtension,
              url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func exclude(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        guard try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Publish only a complete, protected file. Unlike an atomic overwrite,
    /// moving the staged file fails if another writer already owns the name.
    private static func store(_ data: Data, at url: URL) throws {
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try exclude(folder)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        #if os(iOS)
        try data.write(to: temporary, options: [.withoutOverwriting, .completeFileProtection])
        #else
        try data.write(to: temporary, options: .withoutOverwriting)
        #endif
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try exclude(temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize()
        try handle.close()
        try manager.moveItem(at: temporary, to: url)
        do {
            try exclude(url)
        } catch {
            try? manager.removeItem(at: url)
            throw error
        }
    }

    private static func keychainKey(create: Bool) throws -> SymmetricKey {
        #if OFFLINE_APP
        return FakeKeychain.key()
        #endif
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "PromptDock.LocalSafetyCopy",
            kSecAttrAccount as String: "aes256-v1",
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = identity
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound && create {
            var item = identity
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecValueData as String] = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess || added == errSecDuplicateItem else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(added))
            }
            return try keychainKey(create: false)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let bytes = result as? Data, bytes.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        return SymmetricKey(data: bytes)
    }

    #if (DEBUG && os(macOS)) || targetEnvironment(simulator)
    private static func developmentKey(create: Bool) throws -> SymmetricKey {
        let url = URL.applicationSupportDirectory.appending(path: "PromptDock/LocalKeys/safety-v1")
        if create && !FileManager.default.fileExists(atPath: url.path) {
            let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            do {
                try store(bytes, at: url)
            } catch CocoaError.fileWriteFileExists {
                // Another writer published the installation key first.
            }
        }
        let bytes = try BoundedFileReader.read(url: url, maximumByteCount: 32)
        guard bytes.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        return SymmetricKey(data: bytes)
    }
    #endif
}
