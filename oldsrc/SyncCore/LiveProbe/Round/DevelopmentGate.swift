#if DEBUG && PD_ROUND
import Foundation
#if os(macOS)
import Security
#else
import MachO
#endif

enum DevelopmentGate {
    static func check(_ side: Lab.Side) throws {
        let app = Bundle.main
        guard app.object(forInfoDictionaryKey: "PDOnlineZone") as? String == Lab.zone,
              app.object(forInfoDictionaryKey: "PDRun") == nil else { throw Lab.Failure.scope }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              FileManager.default.fileExists(atPath: app.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path)
        else { throw Lab.Failure.permission }
        var ent: [String: Any] = [:]
        for key in ["com.apple.application-identifier", "com.apple.developer.team-identifier",
                    "com.apple.developer.icloud-container-environment", "com.apple.developer.icloud-container-identifiers",
                    "com.apple.developer.icloud-services", "com.apple.developer.aps-environment",
                    "com.apple.security.app-sandbox", "com.apple.security.network.client"] {
            ent[key] = SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        }
        #else
        guard app.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] == ["remote-notification"],
              app.url(forResource: "embedded", withExtension: "mobileprovision") != nil,
              let url = app.executableURL else { throw Lab.Failure.permission }
        let ent = try signedEntitlements(Data(contentsOf: url, options: .mappedIfSafe))
        #endif
        try Lab.validate(ent, bundle: app.bundleIdentifier, side: side)
    }

    #if os(iOS)
    // SecTask is not public on iOS. Read only the signed XML entitlement slot of
    // our single arm64 executable, never infer the environment from a profile.
    // The OS enforces the signature; the separate codesign preflight is mandatory.
    private static func signedEntitlements(_ bytes: Data) throws -> [String: Any] {
        let denied = Lab.Failure.permission
        func word(_ offset: Int, big: Bool = false) throws -> Int {
            guard offset >= 0, offset <= bytes.count - 4 else { throw denied }
            let n = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return Int(big ? n.bigEndian : n.littleEndian)
        }
        guard try word(0) == MH_MAGIC_64, try word(4) == CPU_TYPE_ARM64 else { throw denied }
        var pos = MemoryLayout<mach_header_64>.size
        let end = try pos + word(20)
        guard end <= bytes.count else { throw denied }
        for _ in 0..<(try word(16)) {
            let size = try word(pos + 4)
            guard size >= 8, pos + size <= end else { throw denied }
            defer { pos += size }
            guard try word(pos) == LC_CODE_SIGNATURE else { continue }
            guard size == 16 else { throw denied }
            let start = try word(pos + 8), length = try word(pos + 12)
            guard start >= end, start + length <= bytes.count, try word(start, big: true) == 0xfade0cc0 else { throw denied }
            let total = try word(start + 4, big: true), count = try word(start + 8, big: true)
            guard total <= length, 12 + count * 8 <= total else { throw denied }
            for i in 0..<count {
                let slot = start + 12 + i * 8
                guard try word(slot, big: true) == 5 else { continue }
                let blob = try start + word(slot + 4, big: true)
                guard blob >= start + 12 + count * 8, blob + 8 <= start + total,
                      try word(blob, big: true) == 0xfade7171 else { throw denied }
                let size = try word(blob + 4, big: true)
                guard size > 8, blob + size <= start + total,
                      let ent = try PropertyListSerialization.propertyList(from: bytes[(blob+8)..<(blob+size)], format: nil) as? [String: Any]
                else { throw denied }
                return ent
            }
        }
        throw denied
    }
    #endif
}
#endif
