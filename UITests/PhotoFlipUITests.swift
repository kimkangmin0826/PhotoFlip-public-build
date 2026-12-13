import XCTest

final class PhotoFlipUITests: XCTestCase {
    func testSettingsShowsAppVersionAndPrivacy() {
        let app = XCUIApplication()
        app.launchArguments += ["-ui-test-no-permission"]
        app.launch()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["설정"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["현재 접근"].exists)
        let version = app.descendants(matching: .any)["app-version"].firstMatch
        for _ in 0..<4 where !version.exists { app.swipeUp() }
        XCTAssertTrue(version.exists)
    }

    func testGrantFullPhotoLibraryAccess() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = springboard.buttons["Allow Full Access"]
        if fullAccess.waitForExistence(timeout: 12) {
            fullAccess.tap()
        }
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let blocked = app.staticTexts["사진 접근 권한이 필요해요"]
        let accessGranted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: blocked)
        XCTAssertEqual(XCTWaiter.wait(for: [accessGranted], timeout: 8), .completed)
        #else
        // The real device owner grants photo access during the installation check.
        #endif
    }

}
