import CommonCrypto
import CryptoKit
import Foundation
import Security

nonisolated enum PortableBackup {
    enum Kind: Sendable, Equatable { case encrypted, plain }
    enum Failure: Error, Equatable {
        case invalidPassword, unsupported, invalidFile, unlockFailed, tooLarge, failed
    }

    // v1: magic[8], version, KDF, cipher, flags, rounds[u32 BE], payload bytes[u32 BE],
    // salt[16], nonce[12], ciphertext, tag[16]. The first 48 bytes are GCM AAD.
    private static let magic = Data("PDBACKUP".utf8)
    private static let rounds: UInt32 = 600_000
    private static let suite = magic + Data([1, 1, 1, 0]) + bigEndianBytes(rounds)
    private static let saltBytes = 16
    private static let headerBytes = 48
    private static let overhead = headerBytes + 16
    static let maximumFileBytes = BackupService.maximumBackupByteCount + overhead

    private static func bigEndianBytes(_ number: UInt32) -> Data {
        withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }

    private static func normalized(_ password: String) -> String? {
        // Bound normalization work even for a single enormous grapheme cluster.
        let byteLimit = 1024 * 1024
        guard !password.isEmpty, password.utf8.count <= byteLimit else { return nil }
        let value = password.precomposedStringWithCanonicalMapping
        guard value.utf8.count <= byteLimit else { return nil }
        return value
    }

    static func validPassword(_ password: String) -> Bool { normalized(password) != nil }

    static func passwordsMatch(_ a: String, _ b: String) -> Bool {
        guard let first = normalized(a), let second = normalized(b) else { return false }
        return first.utf8.elementsEqual(second.utf8)
    }

    // Only identify the legacy shape here. The normal import path must still decode
    // and validate the actual library, including its inner format version.
    private struct LegacyShape: Decodable {
        enum Field: String, CodingKey { case formatVersion, prompts, categories }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            _ = try fields.decode(Int.self, forKey: .formatVersion)
            _ = try fields.nestedUnkeyedContainer(forKey: .prompts)
            _ = try fields.nestedUnkeyedContainer(forKey: .categories)
        }
    }

    static func classify(_ data: Data) throws -> Kind {
        guard data.count <= maximumFileBytes else { throw Failure.tooLarge }
        if data.starts(with: magic) {
            try validateEnvelope(data)
            return .encrypted
        }
        guard data.count <= BackupService.maximumBackupByteCount else { throw Failure.tooLarge }
        guard (try? JSONDecoder().decode(LegacyShape.self, from: data)) != nil else {
            throw Failure.invalidFile
        }
        return .plain
    }

    private static func validateEnvelope(_ data: Data) throws {
        guard data.count <= maximumFileBytes else { throw Failure.tooLarge }
        guard data.count > overhead, data.starts(with: magic) else { throw Failure.invalidFile }
        // Never use untrusted header values to select work factors or allocate storage.
        guard data.starts(with: suite) else { throw Failure.unsupported }
        let expected = bigEndianBytes(UInt32(data.count - overhead))
        guard data.dropFirst(suite.count).starts(with: expected) else { throw Failure.invalidFile }
    }

    // Serialize high-memory work away from MainActor. Actor hops preserve caller
    // cancellation; CommonCrypto and CryptoKit themselves are synchronous.
    private actor Worker {
        func run(_ operation: @Sendable () throws -> Data) throws -> Data {
            try Task.checkCancellation()
            let result = try operation()
            try Task.checkCancellation()
            return result
        }
    }
    private static let worker = Worker()

    static func seal(_ plaintext: Data, password: String) async throws -> Data {
        try await worker.run {
            guard !plaintext.isEmpty else { throw Failure.invalidFile }
            guard plaintext.count <= BackupService.maximumBackupByteCount else { throw Failure.tooLarge }
            var salt = [UInt8](repeating: 0, count: saltBytes)
            guard SecRandomCopyBytes(kSecRandomDefault, saltBytes, &salt) == errSecSuccess else {
                throw Failure.failed
            }
            let key = try derive(password, salt: salt)
            let nonce = AES.GCM.Nonce()
            var file = suite + bigEndianBytes(UInt32(plaintext.count))
            file.append(contentsOf: salt)
            file.append(contentsOf: nonce)
            do {
                let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: file)
                file.reserveCapacity(plaintext.count + overhead)
                file.append(box.ciphertext)
                file.append(box.tag)
                return file
            } catch {
                throw Failure.failed
            }
        }
    }

    static func open(_ data: Data, password: String) async throws -> Data {
        try await worker.run {
            try validateEnvelope(data)
            let header = data.prefix(headerBytes)
            let salt = Array(header.dropFirst(20).prefix(saltBytes))
            let key = try derive(password, salt: salt)
            do {
                // CryptoKit combined representation starts at the nonce.
                let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(36)))
                return try AES.GCM.open(box, using: key, authenticating: header)
            } catch {
                throw Failure.unlockFailed
            }
        }
    }

    private static func derive(_ password: String, salt: [UInt8]) throws -> SymmetricKey {
        guard let value = normalized(password) else { throw Failure.invalidPassword }
        var bytes = Data(value.utf8)
        var key = Data(count: 32)
        defer {
            bytes.resetBytes(in: bytes.indices)
            key.resetBytes(in: key.indices)
        }
        let status = bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            key.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                // Both buffers have guaranteed nonzero length. Pass a byte count, not strlen.
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), input.bindMemory(to: Int8.self).baseAddress!, input.count,
                    salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                    output.bindMemory(to: UInt8.self).baseAddress!, output.count
                )
            }
        }
        try Task.checkCancellation()
        guard status == kCCSuccess else { throw Failure.failed }
        return SymmetricKey(data: key)
    }
}
