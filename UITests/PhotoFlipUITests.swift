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

    func testSelectionBarSitsBelowGridAndDragSelects() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let bar = app.descendants(matching: .any)["selection-bar"].firstMatch
        XCTAssertTrue(bar.exists)
        let window = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(grid.frame.maxY, bar.frame.minY + 1)
        XCTAssertLessThanOrEqual(window.maxY - bar.frame.maxY, 40)

        // A sideways drag selects without turning on any mode; the same drag again deselects.
        let first = grid.cells.element(boundBy: 0)
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        let start = first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: first.frame.width * 1.1, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertTrue(app.staticTexts["선택 2장"].waitForExistence(timeout: 5))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertTrue(app.staticTexts["선택 0장"].waitForExistence(timeout: 5))
        #endif
    }
}
