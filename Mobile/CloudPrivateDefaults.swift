#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import CryptoKit
import Foundation
import SwiftData

extension SixStore {
    // No private values in Ledger, projected rows or PromptDockBackup. Each
    // committed generation points at a local, backup-excluded ciphertext. The
    // random key in the journal is useless without the file on this device.
    private struct PrivateValue: Codable, Equatable {
        let prompt: UUID
        let name: String
        let value: String
    }
    private typealias Vault = [UUID: PrivateValue]

    private static func vaultURL(_ key: Data, creating: Bool = false) throws -> URL {
        let manager = FileManager.default
        var directory = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: creating)
            .appendingPathComponent("PromptDock/LocalVariableRecovery", isDirectory: true)
        if creating {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try directory.setResourceValues(flags)
        }
        let name = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    static func discardVault(_ key: Data?) {
        guard let key, let url = try? vaultURL(key) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func readVault() throws -> Vault {
        guard let key = state.privateGeneration else { return [:] }
        let ciphertext: Data
        do { ciphertext = try Data(contentsOf: Self.vaultURL(key)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] } // device backup restored without local files
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext),
                                     using: SymmetricKey(data: key), authenticating: Data(scope.utf8))
        return try JSONDecoder().decode(Vault.self, from: clear)
    }

    // Called after staging and before saving. Keep values while their model is
    // live, or while a redacted deleted relationship still references its ID.
    func checkpointDefaults(in next: inout Ledger) throws {
        let previous = try readVault()
        var values = Vault()
        for links in (next.removedLinks ?? [:]).values {
            for (key, row) in links where key.hasPrefix("variable:") {
                let field = try Self.decode(PromptDockBackup.VariableDefinitionRecord.self, from: row)
                if let saved = previous[field.id], saved.prompt == field.promptID, saved.name == field.name {
                    values[field.id] = saved
                }
            }
        }
        for field in try context.fetch(FetchDescriptor<TemplateVariableDefinition>()) {
            values[field.id] = field.defaultValue.isEmpty ? nil :
                PrivateValue(prompt: field.promptID, name: field.name, value: field.defaultValue)
        }
        guard previous != values else { return }
        guard !values.isEmpty else { next.privateGeneration = nil; return }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(JSONEncoder().encode(values), using: key, authenticating: Data(scope.utf8))
        guard let data = box.combined else { throw Problem.inconsistent }
        let url = try Self.vaultURL(raw, creating: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        next.privateGeneration = raw
    }

    // Only an explicit recovery of the same deleted definition may restore
    // its private value. Never copy to a matching name under another ID.
    func restorePrivateDefaults(_ changes: Rows) throws {
        let restoring = Set(changes.compactMap { key, row -> String? in
            key.hasPrefix("variable:") && row != .tombstone && state.known[key] == .tombstone ? key : nil
        })
        guard !restoring.isEmpty else { return }
        let saved = try readVault()
        for field in try context.fetch(FetchDescriptor<TemplateVariableDefinition>()) {
            guard restoring.contains("variable:" + field.id.uuidString), field.defaultValue.isEmpty,
                  let value = saved[field.id], value.prompt == field.promptID, value.name == field.name else { continue }
            field.defaultValue = value.value
        }
    }
}
#endif
