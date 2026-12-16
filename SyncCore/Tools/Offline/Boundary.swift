import Foundation
import CryptoKit
import SwiftData

// Test executable only. All identifiers and authorities here are fictitious.
#if os(iOS) && targetEnvironment(simulator)
let device = "phone"
#elseif os(macOS)
let device = "mac"
#else
#error("Offline harness is only for macOS and iPhone Simulator")
#endif

enum Denial: Error { case profile, path, origin, revoked, archive }
struct Policy: Equatable, Codable {
    var bundle = "invalid.example.offline." + device
    var containers = ["fixture-only"]
    var environment = "offline"
    var owner = "synthetic-A"
    var library = "isolated-v1"
    var groups: [String] = []
    var keyGroup = "private-" + device
    var legacySource: String? = nil
    var directory = "isolated-" + device
}

// Single-threaded CLI. The source extractor also instruments the original store method.
enum Audit {
    static var events: [String] = []
    static func hit(_ name: String) {
        events.append(name)
        #if OFFLINE_APP
        LabRecord.write("audit." + name)
        #endif
    }
    static func count(_ key: String) -> Int { events.filter { $0 == key }.count }
    static func report(_ label: String) {
        let keys = ["actual.open", "read", "write", "keychain.mock", "network.mock", "backup.read", "backup.write", "path", "marker", "mkdir", "stamp.write"]
        print("PASS \(device) \(label) " + keys.map { "\($0)=\(count($0))" }.joined(separator:" "))
        events.removeAll()
    }
}

struct FakeKeychain {
    static func key() -> SymmetricKey {
        Audit.hit("keychain.mock")
        // Reproducible across test processes, not a secret or a real credential.
        return SymmetricKey(data: SHA256.hash(data: Data("offline fixture \(device)".utf8)))
    }
}

@MainActor final class OfflineLibrary {
    private let root: URL
    private let store: ModelContainer
    #if OFFLINE_APP
    var appContainer: ModelContainer { store }
    #endif
    private var token: UUID? = UUID()
    private let stamp: Data
    private var binding = Data()
    private init(root: URL, store: ModelContainer, stamp: Data) {
        self.root = root; self.store = store; self.stamp = stamp
    }
    private static func inspect(_ path: URL) throws {
        Audit.hit("path")
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: path.path)
        let kind = attrs[.type] as? FileAttributeType
        guard kind == .typeDirectory || (kind == .typeRegular && (attrs[.referenceCount] as? NSNumber)?.intValue == 1) else { throw Denial.path }
        if kind == .typeDirectory {
            for child in try fm.contentsOfDirectory(at: path, includingPropertiesForKeys: nil) { try inspect(child) }
        }
    }
    // scratch is the harness-owned, new per-run mktemp directory, never supplied by the profile.
    static func launch(_ input: Policy?, scratch: URL) throws -> OfflineLibrary {
        guard let p = input, p == Policy() else { throw Denial.profile }
        let fm = FileManager.default
        let root = scratch.appendingPathComponent(p.directory, isDirectory:true)
        let folder = root.appendingPathComponent("PromptDock Trial", isDirectory:true)
        let url = folder.appendingPathComponent("default.store")
        let marker = root.appendingPathComponent("scope.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let stamp = try encoder.encode(p)
        Audit.hit("path")
        let existing = try fm.contentsOfDirectory(atPath: scratch.path).contains(p.directory)
        if existing {
            try inspect(root)
            Audit.hit("marker")
            guard (try? Data(contentsOf: marker)) == stamp, fm.fileExists(atPath:url.path),
                  try identity(url) == Data(contentsOf: root.appendingPathComponent("identity")) else { throw Denial.origin }
        } else {
            Audit.hit("mkdir")
            try fm.createDirectory(at:root,withIntermediateDirectories:false)
            Audit.hit("mkdir")
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            Audit.hit("stamp.write")
            try stamp.write(to:marker, options:.withoutOverwriting)
        }
        let store = try openActualStore(url)
        let file = root.appendingPathComponent("identity")
        if !fm.fileExists(atPath:file.path) {
            Audit.hit("stamp.write")
            try identity(url).write(to:file,options:.withoutOverwriting)
        }
        let library = OfflineLibrary(root:root, store:store, stamp:stamp)
        #if OFFLINE_APP
        // Bind even identical policies and names to distinct private stores.
        let origin = root.appendingPathComponent("instance")
        if !existing {
            try Data(UUID().uuidString.utf8).write(to:origin,options:.withoutOverwriting)
        }
        let nonce = try Data(contentsOf:origin)
        guard nonce.count == 36 else { throw Denial.origin }
        library.binding = nonce + (try identity(url))
        #endif
        return library
    }
    private static func identity(_ url: URL) throws -> Data {
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        guard let number = attrs[.systemFileNumber] as? NSNumber, attrs[.type] as? FileAttributeType == .typeRegular else { throw Denial.origin }
        return Data(number.stringValue.utf8)
    }
    private func active() throws {
        guard token != nil else { throw Denial.revoked }
        try Self.inspect(root)
        Audit.hit("marker")
        guard (try? Data(contentsOf:root.appendingPathComponent("scope.json"))) == stamp,
              try Self.identity(root.appendingPathComponent("PromptDock Trial/default.store")) == Data(contentsOf:root.appendingPathComponent("identity")) else { throw Denial.origin }
    }
    func snapshot() throws -> PromptDockBackup {
        try active(); Audit.hit("read")
        return try BackupService.makeBackup(in: ModelContext(store))
    }
    func add(_ text: String) throws {
        try active(); Audit.hit("write")
        let context = ModelContext(store)
        Audit.hit("read")
        if try context.fetchCount(FetchDescriptor<PromptCategory>()) == 0 { context.insert(PromptCategory(name:"Fixture",sortOrder:0)) }
        context.insert(Prompt(title:text,category:"Fixture",content:"合成内容"))
        try context.save()
    }
    private func seal(_ value: PromptDockBackup, as name: String) throws -> URL {
        try active()
        let bytes = try BackupService.encode(value)
        let box = try AES.GCM.seal(bytes, using: FakeKeychain.key(), authenticating: stamp + binding + Data(name.utf8))
        guard let payload = box.combined else { throw Denial.archive }
        let path = root.appendingPathComponent(name)
        Audit.hit("backup.write"); try payload.write(to:path, options:.atomic)
        return path
    }
    func backup() throws { _ = try seal(snapshot(), as:"current") }
    func readArchive(safety: Bool = false) throws -> Data {
        try active(); Audit.hit("backup.read")
        return try Data(contentsOf:root.appendingPathComponent(safety ? "rollback" : "current"))
    }
    #if OFFLINE_APP
    private static var permit: ModelContext?
    static func consume(_ context: ModelContext) -> Bool {
        defer { permit = nil }
        return permit === context && Lab.isRestoring
    }
    enum Injected: Error { case save }
    func restoreSlot(undo: Bool) throws {
        try restore(readArchive(safety:undo),safety:undo)
    }
    #endif
    func restore(_ bytes: Data, safety: Bool = false) throws {
        try active()
        let raw: Data
        do {
            raw = try AES.GCM.open(AES.GCM.SealedBox(combined:bytes), using:FakeKeychain.key(), authenticating:stamp + binding + Data((safety ? "rollback" : "current").utf8))
        } catch { throw Denial.archive }
        let payload = try BackupService.decode(raw)
        let expected = try snapshot()
        #if OFFLINE_APP
        guard Lab.owns(self), Lab.isRestoring else { throw Denial.revoked }
        // Preserve the previous encrypted snapshot on any thrown error, including undo.
        let url = root.appendingPathComponent("rollback")
        let previous = FileManager.default.fileExists(atPath:url.path) ? try readArchive(safety:true) : nil
        let destination = store.mainContext
        do {
            Self.permit = destination
            defer { Self.permit = nil }
            try applyVerified(payload, to:destination, expected:expected)
        } catch {
            // Undo never rotates rollback. A rejected undo must not even rewrite identical bytes.
            if Lab.undoRequested { throw error }
            if let previous { try previous.write(to:url,options:.atomic) }
            else if FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
            throw error
        }
        #else
        try applyVerified(payload, to:store.mainContext, expected:expected)
        #endif
    }
    private func applyVerified(_ payload:PromptDockBackup, to destination:ModelContext, expected:PromptDockBackup) throws {
        _ = try BackupService.importBackup(payload, mode:.replace, in:destination, expectedLocal:expected, writeSafetyCopy: { [self] in
            #if OFFLINE_APP
            // Never rotate the sole undo file while an undo can still fail.
            if Lab.undoRequested { return try seal($0, as:"undo-staging") }
            #endif
            return try seal($0, as:"rollback") }, save: { [self] context in
            #if OFFLINE_APP
            #if REOPEN_LAB
            if Lab.injectUndoFailure && Lab.undoRequested { throw Injected.save }
            #endif
            if Lab.scenario == "failUndo" { throw Injected.save }
            #endif
            try active(); Audit.hit("write"); try context.save()
        })
    }
    func mockRequest() throws -> (Data) throws -> Void {
        try active(); Audit.hit("network.mock")
        let issued = token
        return { [weak self] data in
            guard let self, issued != nil, self.token == issued else { throw Denial.revoked }
            try self.restore(data)
        }
    }
    func invalidate() { token = nil }
}
