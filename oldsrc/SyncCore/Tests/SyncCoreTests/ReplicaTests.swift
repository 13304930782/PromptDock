import XCTest
import SyncCore

final class ReplicaTests: XCTestCase {
    private let a = UUID(), b = UUID()
    private let mac = Replica(), phone = Replica()
    private let seed = Prompt(title: "行程", category: "旅行", content: "为{{姓名}}规划{{城市[]}}",
                              createdDate: Date(timeIntervalSince1970: 100),
                              updatedDate: Date(timeIntervalSince1970: 100))

    private func pair() throws -> (Session, Session) {
        mac.select(a)
        phone.select(a)
        let m = try mac.optIn(to: a), p = try phone.optIn(to: a)
        try mac.insert(seed, in: m)
        try phone.receive(mac.snapshot(m), in: p)
        return (m, p)
    }

    // Exchange the original snapshots in opposite directions, retry and
    // compare the entire version graph, not just the displayed values.
    private func exchange(_ m: Session, _ p: Session) throws -> Record {
        let left = try mac.snapshot(m), right = try phone.snapshot(p)
        try mac.receive(right, in: m)
        try phone.receive(left, in: p)
        let merged = try mac.snapshot(m)
        XCTAssertEqual(merged, try phone.snapshot(p))
        try mac.receive(right, in: m)
        try phone.receive(merged, in: p)
        XCTAssertEqual(merged, try mac.snapshot(m))
        XCTAssertEqual(merged, try phone.snapshot(p))
        return try XCTUnwrap(merged.records[seed.id])
    }

    func testPayloadAllowlistAndIndependentInserts() throws {
        let (m, p) = try pair()
        let data = try JSONEncoder().encode(seed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["id", "title", "category", "content", "createdDate", "updatedDate", "isFavorite"])
        XCTAssertEqual(json["content"] as? String, "为{{姓名}}规划{{城市[]}}")
        let other = Prompt(title: seed.title, category: "学习", content: "写提纲",
                           createdDate: seed.createdDate, updatedDate: seed.updatedDate, isFavorite: true)
        try phone.insert(other, in: p)
        XCTAssertEqual(try exchange(m, p), .live(seed))
        XCTAssertEqual(try mac.snapshot(m).records, [seed.id: .live(seed), other.id: .live(other)])
    }

    func testIndependentFieldsThenCausalEditAndLateRetry() throws {
        let (m, p) = try pair()
        try mac.edit(seed.id, in: m) { $0.content = "查{{城市[]}}天气"; $0.updatedDate.addTimeInterval(50) }
        let stale = try mac.snapshot(m)
        try phone.edit(seed.id, in: p) { $0.category = "出行"; $0.isFavorite = true }
        var expected = seed
        expected.content = "查{{城市[]}}天气"
        expected.updatedDate.addTimeInterval(50)
        expected.category = "出行"
        expected.isFavorite = true
        XCTAssertEqual(try exchange(m, p), .live(expected))
        try phone.edit(seed.id, in: p) { $0.content = "只查明天"; $0.updatedDate = self.seed.updatedDate }
        expected.content = "只查明天"
        expected.updatedDate = seed.updatedDate
        XCTAssertEqual(try exchange(m, p), .live(expected))
        try mac.receive(stale, in: m)
        XCTAssertEqual(try mac.snapshot(m).records[seed.id], .live(expected))
    }

    func testConcurrentEditsPreserveBothFullVersionsDespiteClockSkew() throws {
        let (m, p) = try pair()
        var left = seed, right = seed
        left.content = "Mac 草稿"
        left.updatedDate.addTimeInterval(5000)
        right.content = "iPhone 草稿"
        right.isFavorite = true
        try mac.edit(seed.id, in: m) { $0 = left }
        try phone.edit(seed.id, in: p) { $0 = right }
        guard case let .conflict(tips) = try exchange(m, p) else { return XCTFail("lost conflict") }
        XCTAssertEqual(tips.count, 2)
        XCTAssertTrue(tips.contains { $0.prompt == left })
        XCTAssertTrue(tips.contains { $0.prompt == right })
        XCTAssertEqual(tips[0].parents, tips[1].parents)
        XCTAssertEqual(tips[0].parents.count, 1)
        XCTAssertThrowsError(try mac.delete(seed.id, in: m))
    }

    func testTombstoneSurvivesOldSnapshotAndRejectsReuse() throws {
        let (m, p) = try pair()
        let stale = try phone.snapshot(p)
        try mac.delete(seed.id, in: m)
        XCTAssertEqual(try exchange(m, p), .deleted)
        try phone.receive(stale, in: p)
        XCTAssertThrowsError(try phone.insert(seed, in: p))
        XCTAssertThrowsError(try phone.edit(seed.id, in: p) { $0.title = "重建" })
        XCTAssertEqual(try phone.snapshot(p).records[seed.id], .deleted)
    }

    func testDeleteVsEditIsNeitherLiveNorLost() throws {
        let (m, p) = try pair()
        try phone.delete(seed.id, in: p)
        var edited = seed
        edited.title = "保留草稿"
        try mac.edit(seed.id, in: m) { $0 = edited }
        guard case let .conflict(tips) = try exchange(m, p) else { return XCTFail("lost conflict") }
        XCTAssertEqual(tips.compactMap(\.prompt), [edited])
        XCTAssertEqual(tips.filter { $0.prompt == nil }.count, 1)
    }

    func testSwitchAndReturnRejectsStaleCallbacksEvenWithSameAccount() throws {
        XCTAssertThrowsError(try mac.optIn(to: a))
        let (m, p) = try pair()
        try phone.edit(seed.id, in: p) { $0.title = "延迟到达" }
        let delayed = try phone.snapshot(p)
        mac.select(b)
        XCTAssertThrowsError(try mac.snapshot(m))
        XCTAssertThrowsError(try mac.optIn(to: a))
        let other = try mac.optIn(to: b)
        XCTAssertThrowsError(try mac.receive(delayed, in: other))
        XCTAssertThrowsError(try mac.insert(seed, in: m))
        XCTAssertTrue(try mac.snapshot(other).records.isEmpty)
        var privateB = seed
        privateB.title = "仅 B 可见"
        try mac.insert(privateB, in: other)
        mac.select(a)
        XCTAssertThrowsError(try mac.receive(delayed, in: m))
        let fresh = try mac.optIn(to: a)
        XCTAssertThrowsError(try mac.receive(delayed, in: m))
        XCTAssertThrowsError(try mac.snapshot(m))
        XCTAssertEqual(try mac.snapshot(fresh).records, [seed.id: .live(seed)])
        try mac.receive(delayed, in: fresh)
        XCTAssertEqual(try mac.snapshot(fresh), delayed)
        mac.optOut()
        XCTAssertThrowsError(try mac.snapshot(fresh))
        XCTAssertThrowsError(try mac.receive(delayed, in: fresh))
        mac.select(b)
        let returned = try mac.optIn(to: b)
        XCTAssertEqual(try mac.snapshot(returned).records, [seed.id: .live(privateB)])
        mac.select(nil)
        XCTAssertThrowsError(try mac.snapshot(returned))
    }
}
