#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import XCTest
@testable import PromptDockMobile

final class RecordConflictProbeTests: XCTestCase {
    private typealias Record = PromptDockBackup.PromptRecord

    private typealias Change = PromptDelta.Change

    private func prompt() -> Record {
        .init(id: UUID(), title: "Trip", category: "Plans", content: "Original",
              createdDate: .distantPast, updatedDate: .distantPast, isFavorite: false)
    }

    func testOfflineDeleteAndConcurrentEditInEitherOrderNeverResurrectOrDuplicate() {
        let base = prompt(), other = prompt()
        var edit = base
        edit.content = "Offline draft"
        let pair: [Change] = [.delete(base.id), .save(edit)]
        for changes in [pair, Array(pair.reversed())] {
            var probe = PromptDelta([base, other])
            probe.apply(changes)
            XCTAssertEqual(probe.live, [other.id: other])
            XCTAssertEqual(probe.deleted, [base.id])
            XCTAssertEqual(probe.recovery, [base.id: [edit]])
            let resolved = probe
            probe.apply([.save(base), .save(edit)])
            XCTAssertEqual(probe, resolved)
            probe.apply(changes)
            XCTAssertEqual(probe, resolved)
        }
    }

    func testConcurrentBodiesSurviveExactlyOnceAcrossReplay() {
        let base = prompt()
        var phone = base, mac = base
        phone.content = "Phone"
        mac.content = "Mac"
        phone.updatedDate = Date(timeIntervalSince1970: 100)
        mac.updatedDate = phone.updatedDate
        let pair: [Change] = [.save(phone), .save(mac)]
        for changes in [pair, Array(pair.reversed())] {
            var probe = PromptDelta([base])
            probe.apply(changes)
            XCTAssertEqual(probe.live, [base.id: phone])
            XCTAssertEqual(probe.recovery, [base.id: [mac]])
            let resolved = probe
            probe.apply(changes)
            XCTAssertEqual(probe, resolved)
        }
    }

    func testIndependentInsertsSurviveBadPayloadAndMismatchedWireID() throws {
        let base = prompt(), local = prompt(), remote = prompt()
        let payload = try PromptDelta.encode(remote)
        var probe = PromptDelta([base])
        probe.apply([.save(local)])
        XCTAssertThrowsError(try Change.decode(id: base.id, payload: Data([0xff])))
        XCTAssertThrowsError(try Change.decode(id: base.id, payload: payload))
        probe.apply([try Change.decode(id: remote.id, payload: payload)])
        XCTAssertEqual(probe.live, [base.id: base, local.id: local, remote.id: remote])
        XCTAssertTrue(probe.deleted.isEmpty)
        XCTAssertTrue(probe.recovery.isEmpty)
    }

    func testFavoriteAndBodyMergeWithoutConflictAndMissingFetchIsNotDeletion() {
        let base = prompt(), omitted = prompt()
        var favorite = base, body = base
        favorite.isFavorite = true
        body.content = "Revised"
        var expected = body
        expected.isFavorite = true
        let pair: [Change] = [.save(favorite), .save(body)]
        for changes in [pair, Array(pair.reversed())] {
            var probe = PromptDelta([base, omitted])
            probe.apply(changes)
            XCTAssertEqual(probe.live, [base.id: expected, omitted.id: omitted])
            XCTAssertTrue(probe.recovery.isEmpty)
            XCTAssertTrue(probe.deleted.isEmpty)
            probe.apply([.delete(omitted.id)])
            XCTAssertEqual(probe.live, [base.id: expected])
            XCTAssertEqual(probe.deleted, [omitted.id])
        }
    }
}
#endif
