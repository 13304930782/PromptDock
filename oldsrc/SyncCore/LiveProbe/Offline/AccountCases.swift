import Foundation
import CloudKit
@main struct LocalCases {
    static func main() {
        let a = CKRecord.ID(recordName: "fixture-a"), b = CKRecord.ID(recordName: "fixture-b")
        typealias Change = CKSyncEngine.Event.AccountChange.ChangeType
        typealias Gate = ProbeAccountGate
        let login = Change.signIn(currentUser: a)
        var checks = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name); checks += 1; print("PASS", name)
        }
        check(CKError.Code.operationCancelled.rawValue == 20, "CloudKit 20 = operationCancelled")
        var first = Gate(owner: a, fresh: true)
        check(first.inspect(login) == .initial && !first.stopped, "fresh matched sign-in")
        check(first.inspect(login) == .ambiguous && first.stopped, "repeated sign-in blocked")
        var mismatch = Gate(owner: a, fresh: true)
        check(mismatch.inspect(.signIn(currentUser: b)) == .mismatch && mismatch.stopped, "foreign sign-in blocked")
        var exited = Gate(owner: a, fresh: true)
        check(exited.inspect(.signOut(previousUser: a)) == .signedOut && exited.stopped, "sign-out blocked")
        var changed = Gate(owner: a, fresh: true)
        check(changed.inspect(.switchAccounts(previousUser: a, currentUser: b)) == .switched && changed.stopped, "switch blocked")
        check(changed.inspect(login) == .stopped, "A-B-A cannot resume")
        var restored = Gate(owner: a, fresh: false)
        check(restored.inspect(login) == .ambiguous && restored.stopped, "restored owner cannot be implicitly rebound")
        var late = Gate(owner: a, fresh: true); late.finishStartup()
        check(late.inspect(login) == .ambiguous && late.stopped, "late sign-in blocked")
        print("offline",checks,"/ 9")
    }
}
