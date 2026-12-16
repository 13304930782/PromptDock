#if DEBUG && PD_SIX_DEMO
import XCTest
@testable import PromptDockMobile
final class SixDemoTests: XCTestCase {
    @MainActor func testEditorAndMetadataSavesReachSecondLibrary() async throws { try await SixDemo.verify() }
}
#endif
