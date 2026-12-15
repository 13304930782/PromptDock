import XCTest
#if os(macOS)
@testable import PromptDock
#else
@testable import PromptDockMobile
#endif

final class FeedbackTests: XCTestCase {
    func testDraftLimits() {
        XCTAssertFalse(FeedbackClient.valid(message: " \n\t", imageCount: 0))
        XCTAssertTrue(FeedbackClient.valid(message: "", imageCount: 1))
        XCTAssertFalse(FeedbackClient.valid(message: "建议", imageCount: 5))
        let limit = String(repeating: "好", count: 4000)
        XCTAssertTrue(FeedbackClient.valid(message: limit, imageCount: 4))
        XCTAssertFalse(FeedbackClient.valid(message: limit + "!", imageCount: 0))
    }

    @MainActor
    func testSubmissionContainsOnlyReportFieldsAndSelectedImages() async throws {
        let bytes = try FeedbackClient.payload(message: "建议", images: [Data([1, 2, 3])])
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(report.keys), ["message", "appVersion", "appBuild", "deviceModel", "osVersion", "locale", "images"])
        XCTAssertEqual(report["message"] as? String, "建议")
        XCTAssertEqual(report["images"] as? [[String: String]], [["mediaType": "image/jpeg", "data": "AQID"]])
        XCTAssertThrowsError(try FeedbackClient.payload(message: "", images: []))
    }
}
