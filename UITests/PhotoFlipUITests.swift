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
        let version = app.staticTexts["버전"]
        for _ in 0..<4 where !version.isHittable { app.swipeUp() }
        XCTAssertTrue(version.isHittable)
    }
}
