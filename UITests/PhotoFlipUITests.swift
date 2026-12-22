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

        // Photo tiles only: date headers are cells to XCUI as well.
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        let tiles = photos.allElementsBoundByIndex.map(\.frame)
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func center(_ frame: CGRect) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        }
        func expect(_ count: Int) {
            XCTAssertTrue(app.staticTexts["선택 \(count)장"].waitForExistence(timeout: 5), "expected \(count)")
        }

        // A sideways drag selects without turning on any mode; the same drag again deselects.
        let first = tiles[0]
        let neighbour = tiles.count > 1 && tiles[1].minY == first.minY
        let side = center(first).withOffset(CGVector(dx: first.width * 1.1, dy: 0))
        center(first).press(forDuration: 0.05, thenDragTo: side)
        expect(neighbour ? 2 : 1)
        center(first).press(forDuration: 0.05, thenDragTo: side)
        expect(0)

        // With drag mode on, one stroke crosses rows and date headers without missing a photo.
        app.buttons["연속 선택 켜기"].tap()
        XCTAssertTrue(app.buttons["연속 선택 끄기"].waitForExistence(timeout: 5))
        let shown = photos.allElementsBoundByIndex.map(\.frame)
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        // Stay clear of the auto-scroll zone at the bottom edge.
        let last = shown.lastIndex { $0.midY < grid.frame.maxY - 110 } ?? 0
        XCTAssertGreaterThan(last, 0)
        center(shown[0]).press(forDuration: 0.05, thenDragTo: center(shown[last]))
        expect(last + 1)
        center(shown[0]).press(forDuration: 0.05, thenDragTo: center(shown[last]))
        expect(0)
        #endif
    }
}
