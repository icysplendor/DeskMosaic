import XCTest
@testable import MACAssistant

final class PermissionGuideTests: XCTestCase {
    func testResetsOnlyTheSelectedServiceForTheApp() {
        let id = "com.macassistant.app"
        XCTAssertEqual(MacPermission.screenCapture.resetArguments(bundleID: id), ["reset", "ScreenCapture", id])
        XCTAssertEqual(MacPermission.accessibility.resetArguments(bundleID: id), ["reset", "Accessibility", id])
    }

    func testMissingOrInvalidIdentifierNeverFallsBackToGlobalReset() {
        for id: String? in [nil, "", " ", "-help", "*"] {
            XCTAssertNil(MacPermission.screenCapture.resetArguments(bundleID: id))
            XCTAssertNil(MacPermission.accessibility.resetArguments(bundleID: id))
        }
    }
}
