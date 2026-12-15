#if !os(macOS) || !DEBUG || !PD_DEVELOPMENT_PROBE || !PD_MAC_PAIR
#error("Mac development only")
#endif
import Foundation
import CloudKit
import CryptoKit
import Security
import Darwin

@main @MainActor struct PairMain {
    static func emit(_ s: String) {
        FileHandle.standardOutput.write(Data(("PAIR " + s + "\n").utf8))
    }
    static func main() async {
        let args = CommandLine.arguments
        let engine = ProbeEngine()
        guard args.count == 2, let phase = Int(args[1]), (1...4).contains(phase),
              let ticket = readLine(), ticket.count == 8,
              let url = Bundle.main.executableURL, let binary = try? Data(contentsOf: url, options: .mappedIfSafe),
              SHA256.hash(data: binary).prefix(4).map({String(format: "%02x", $0)}).joined() == ticket,
              Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.Direct",
              let run = Bundle.main.object(forInfoDictionaryKey:"PDRun") as? String, run.count == 32, run.allSatisfy({$0.isHexDigit}),
              let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String == "Development",
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String] == ["iCloud.com.banghequ.PromptDock"]
        else { emit("STOP 开发环境或签名不匹配"); exit(2) }
        do {
            emit("TRACE stage=account 核对当前账号")
            let container = CKContainer(identifier:"iCloud.com.banghequ.PromptDock")
            guard try await container.accountStatus() == .available else { emit("STOP iCloud 不可用"); exit(3) }
            let user = try await container.userRecordID()
            let digest = SHA256.hash(data: Data(user.recordName.utf8)).map {String(format: "%02x", $0)}.joined()
            emit("TRACE stage=storage 准备本轮独立库")
            let fm = FileManager.default
            let base = try fm.url(for:.applicationSupportDirectory, in:.userDomainMask, appropriateFor:nil, create:true)
            let role = phase % 2 == 1 ? "left" : "right"
            var folder = base.appendingPathComponent("PDPairOnly/\(run)/\(digest)/\(role)", isDirectory:true)
            guard fm.fileExists(atPath: folder.appendingPathComponent("probe.json").path) == (phase > 2) else { emit("STOP 本轮库状态不匹配"); exit(4) }
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            var flags = URLResourceValues(); flags.isExcludedFromBackup = true; try folder.setResourceValues(flags)
            try await engine.start(container:container,run:run,folder:folder,owner:user,phase:phase)
            let proof = try await engine.completePhase(phase)
            emit("OK \(phase) " + proof + " event=" + engine.accountEvent)
        } catch {
            let ns = error as NSError
            let domain = ns.domain == CKErrorDomain ? "CloudKit" : String(ns.domain.prefix(80).filter { $0.isLetter || $0.isNumber || ".-_".contains($0) })
            emit("STOP \(phase) \(engine.status) event=\(engine.accountEvent) stage=\(engine.operation) \(domain):\(ns.code)")
            exit(5)
        }
    }
}
