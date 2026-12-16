#if OFFLINE_APP && REOPEN_LAB && REVIEW_LAB
import Foundation

// Preview-only: no state (including an absent or unreadable veto) grants consent.
// This is separate from the library, its journal and its restore/undo archives.
enum SwitchGuard: String {
    case legacyUntrusted, disabled, invalid

    var enabled: Bool { false }

    private static var directory: URL {
        LabRecord.root.appendingPathComponent(Policy().directory, isDirectory: true)
    }
    private static var veto: URL { directory.appendingPathComponent("sync-off.v1") }
    private static func binding() throws -> Data {
        let nonce = try Data(contentsOf: directory.appendingPathComponent("instance"))
        guard nonce.count == 36, UUID(uuidString: String(decoding: nonce, as: UTF8.self)) != nil else {
            throw Denial.origin
        }
        return nonce
    }
    static func read() -> Self {
        do {
            let nonce = try binding()
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard files.contains(veto.lastPathComponent) else { return .legacyUntrusted }
            return try Data(contentsOf: veto) == nonce ? .disabled : .invalid
        } catch { return .invalid }
    }
    static func disable() throws {
        try binding().write(to: veto, options: .atomic)
        guard read() == .disabled else { throw Denial.origin }
    }
}
#endif
