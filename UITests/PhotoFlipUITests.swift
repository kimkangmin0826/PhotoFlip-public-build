import XCTest

final class PhotoFlipUITests: XCTestCase {
    private static var photoAccessAnswered = false

    // The app asks for photo access on launch, even with -ui-test-no-permission, and any test can be the
    // first one (run alone, renamed or newly added). So no test may rely on another having answered.
    override func setUp() {
        super.setUp()
        #if targetEnvironment(simulator)
        // XCTest would otherwise answer a late dialog with "Don't Allow".
        addUIInterruptionMonitor(withDescription: "photo access") { alert in
            let allow = alert.buttons["Allow Full Access"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
        // testGrantFullPhotoLibraryAccess answers the dialog itself and checks the result.
        guard !Self.photoAccessAnswered, !name.contains("testGrantFullPhotoLibraryAccess") else { return }
        let app = XCUIApplication()
        app.launch()
        allowPhotoAccessIfAsked()
        app.terminate()
        #endif
    }

    private func allowPhotoAccessIfAsked() {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        if allow.waitForExistence(timeout: 12) {
            allow.tap()
        }
        Self.photoAccessAnswered = true
    }

    func testMemoriesSwitchKeepsGalleryState() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        grid.swipeUp()
        app.buttons["선택 모드 켜기"].tap()
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        let tile = photos.allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(tile)
        tile?.tap()
        XCTAssertTrue(app.staticTexts["선택 1장"].waitForExistence(timeout: 5))
        let before = photos.element(boundBy: 0).frame

        app.buttons["memories-tab"].tap()
        XCTAssertTrue(app.staticTexts["우리의 추억"].waitForExistence(timeout: 5))
        let hand = app.buttons["선택 모드 끄기"]
        XCTAssertFalse(hand.exists && hand.isHittable, "gallery tools must be hidden")
        XCTAssertTrue(app.buttons["settings"].isHittable)

        app.buttons["home-title"].tap()
        XCTAssertTrue(app.buttons["선택 모드 끄기"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["선택 1장"].exists)
        XCTAssertEqual(photos.element(boundBy: 0).frame, before, "the grid must not have moved")
        #endif
    }

    func testSlideshowPlaysAndCloses() {
        let app = XCUIApplication()
        app.launchArguments += ["-ui-test-no-permission", "-ui-test-memories"]
        app.launch()
        let tab = app.buttons["memories-tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.tap()
        let card = app.descendants(matching: .any)["memory-year-2026"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        card.tap()
        let position = app.descendants(matching: .any)["slideshow-position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 8))
        func expect(_ text: String, timeout: TimeInterval = 5) {
            let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: position)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: timeout), .completed, "expected \(text)")
        }
        // Advances by itself.
        expect("2 / 3", timeout: 12)
        app.buttons["slideshow-toggle"].tap()
        app.buttons["slideshow-next"].tap()
        expect("3 / 3")
        app.buttons["slideshow-previous"].tap()
        expect("2 / 3")
        app.buttons["slideshow-restart"].tap()
        expect("1 / 3")
        app.buttons["slideshow-close"].tap()
        XCTAssertTrue(app.buttons["memory-add"].waitForExistence(timeout: 5))
    }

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
        allowPhotoAccessIfAsked()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let blocked = app.staticTexts["사진 접근 권한이 필요해요"]
        let accessGranted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: blocked)
        XCTAssertEqual(XCTWaiter.wait(for: [accessGranted], timeout: 30), .completed)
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
        XCTAssertFalse(bar.exists, "the app must start in viewing mode")
        app.buttons["선택 모드 켜기"].tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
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

        // A sideways drag selects; the same drag again deselects.
        let first = tiles[0]
        let neighbour = tiles.count > 1 && tiles[1].minY == first.minY
        let side = center(first).withOffset(CGVector(dx: first.width * 1.1, dy: 0))
        center(first).press(forDuration: 0.05, thenDragTo: side)
        expect(neighbour ? 2 : 1)
        center(first).press(forDuration: 0.05, thenDragTo: side)
        expect(0)

        // One stroke crosses rows and date headers without missing a photo.
        let shown = photos.allElementsBoundByIndex.map(\.frame)
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        // Stay clear of the auto-scroll zone at the bottom edge.
        // The stroke must start more sideways than downwards.
        let last = shown.lastIndex {
            $0.midY < grid.frame.maxY - 110 && $0.midX - shown[0].midX > $0.midY - shown[0].midY + 10
        } ?? 0
        XCTAssertGreaterThan(last, 0)
        center(shown[0]).press(forDuration: 0.05, thenDragTo: center(shown[last]))
        expect(last + 1)
        center(shown[0]).press(forDuration: 0.05, thenDragTo: center(shown[last]))
        expect(0)

        // A vertical stroke scrolls and selects nothing.
        let low = center(shown[last])
        func rows() -> [CGFloat] { photos.allElementsBoundByIndex.map(\.frame.minY) }
        let before = rows()
        low.press(forDuration: 0.05, thenDragTo: low.withOffset(CGVector(dx: 0, dy: -200)))
        expect(0)
        XCTAssertNotEqual(rows(), before, "the grid did not scroll")
        #endif
    }

    // Leaving selection mode drops the selection, including check marks on tiles that are off screen.
    func testSelectionStateSurvivesScrolling() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let tiles = grid.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '사진,'"))
        XCTAssertTrue(tiles.firstMatch.waitForExistence(timeout: 8))
        func expectAll(selected: Bool) {
            let visible = tiles.allElementsBoundByIndex.filter { $0.isHittable }
            XCTAssertFalse(visible.isEmpty)
            XCTAssertTrue(visible.allSatisfy { $0.isSelected == selected }, "stale check mark, expected \(selected)")
        }

        grid.swipeUp()
        grid.swipeDown()
        // Tree order is not reliable after cells are reused.
        func frames() -> [CGRect] {
            tiles.allElementsBoundByIndex.map(\.frame).sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        }
        let before = frames()
        let first = frames().first
        app.buttons["선택 모드 켜기"].tap()
        XCTAssertEqual(frames().first, first, "entering the mode moved the grid")
        // Selects past the screen, so that cells out of view carry a check mark too.
        dragToBottom(app, grid)
        XCTAssertFalse(app.staticTexts["선택 0장"].exists, "the stroke selected nothing")
        app.buttons["선택 모드 끄기"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["selection-bar"].firstMatch.exists)
        expectAll(selected: false)
        // Extra swipes only bounce at the top.
        for _ in 0..<8 { grid.swipeDown() }
        expectAll(selected: false)
        XCTAssertEqual(frames(), before, "leaving the mode moved the grid")
        grid.swipeUp()
        expectAll(selected: false)
        grid.swipeDown()
        app.buttons["선택 모드 켜기"].tap()
        XCTAssertTrue(app.staticTexts["선택 0장"].waitForExistence(timeout: 5))
        expectAll(selected: false)
        #endif
    }

    // CI seeds 60 photos first, so the grid is longer than the screen.
    func testHoldingAtEdgeScrollsAndSelects() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        app.buttons["선택 모드 켜기"].tap()
        XCTAssertTrue(app.buttons["선택 모드 끄기"].waitForExistence(timeout: 5))

        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { origin.withOffset(CGVector(dx: x, dy: y)) }
        func selected() -> Int {
            let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '선택 '")).firstMatch.label
            return Int(label.filter(\.isNumber)) ?? -1
        }
        func shownFrames() -> [CGRect] {
            photos.allElementsBoundByIndex.map(\.frame)
                .filter { grid.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) }
                .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        }
        func dragAndHold(from tile: CGRect, to end: CGPoint) {
            // A selecting stroke must start more sideways than up or down.
            XCTAssertGreaterThan(abs(end.x - tile.midX), abs(end.y - tile.midY))
            point(tile.midX, tile.midY).press(forDuration: 0.05, thenDragTo: point(end.x, end.y),
                                              withVelocity: .default, thenHoldForDuration: 3)
        }

        let before = shownFrames()
        let low = CGPoint(x: grid.frame.maxX - 30, y: grid.frame.maxY - 8)
        guard let start = before.firstIndex(where: { low.x - $0.midX > low.y - $0.midY + 20 }) else {
            return XCTFail("no tile can start a sideways stroke to the bottom edge")
        }
        dragAndHold(from: before[start], to: low)
        let downward = selected()
        XCTAssertGreaterThan(downward, before.count - start, "holding at the bottom edge did not scroll and select: \(downward) selected from tile \(start) of \(before.count)")

        // Starting on a selected tile, holding at the top edge scrolls back and deselects.
        let high = CGPoint(x: grid.frame.minX + 30, y: grid.frame.minY + 8)
        let visible = shownFrames()
        let onScreen = photos.allElementsBoundByIndex.filter { grid.frame.intersects($0.frame) }.count
        guard let end = visible.last(where: { $0.midX - high.x > $0.midY - high.y + 20 }) else {
            return XCTFail("no tile can start a sideways stroke to the top edge")
        }
        dragAndHold(from: end, to: high)
        let upward = selected()
        XCTAssertLessThan(upward, downward, "holding at the top edge did not scroll and deselect")
        // A stroke confined to the current screen can deselect at most the visible cells.
        XCTAssertGreaterThan(downward - upward, onScreen, "holding at the top did not reach earlier rows")
        #endif
    }

    // CI seeds 60 photos, so there is something to scroll and to swipe to.
    func testViewerOpensSwipesAndKeepsScroll() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        grid.swipeUp()
        sleep(2)
        // Where cells are on screen, to the point. The order of the element tree is not what is checked.
        func positions() -> [String] {
            photos.allElementsBoundByIndex.map { "\(Int($0.frame.minY.rounded())),\(Int($0.frame.minX.rounded()))" }.sorted()
        }
        let before = positions()
        photos.allElementsBoundByIndex.first { $0.isHittable }?.tap()

        let position = app.staticTexts["viewer-position"]
        XCTAssertTrue(position.waitForExistence(timeout: 8))
        let opened = place(position)
        app.swipeRight()
        expect(position, opened - 1, "swiping right must show the older photo")
        app.swipeLeft()
        expect(position, opened, "swiping left must show the newer photo")

        app.tap()
        XCTAssertTrue(app.buttons["닫기"].waitForNonExistence(timeout: 5))
        app.tap()
        XCTAssertTrue(app.buttons["닫기"].waitForExistence(timeout: 5))

        app.swipeDown()
        XCTAssertTrue(position.waitForNonExistence(timeout: 5))
        // The closing transition can still be moving a cell right after the viewer is gone.
        var after = positions()
        for _ in 0..<5 where after != before {
            sleep(1)
            after = positions()
        }
        XCTAssertEqual(after, before, "the grid lost its scroll position")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '선택 '")).firstMatch.exists)
        #endif
    }

    func testRotateAndMirrorModesAreSeparate() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        // One per photo. Matching by label would count a tile's container and its content as two photos.
        let tiles = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(tiles.element(boundBy: 1).waitForExistence(timeout: 8))
        let sort = app.buttons["정렬"], rotate = app.buttons["회전 모드 켜기"], drag = app.buttons["선택 모드 켜기"]
        XCTAssertLessThanOrEqual(sort.frame.maxX, rotate.frame.minX + 1)
        XCTAssertLessThanOrEqual(rotate.frame.maxX, drag.frame.minX + 1)
        XCTAssertTrue(rotate.isEnabled)
        XCTAssertTrue(drag.isEnabled)
        XCTAssertFalse(app.buttons["전체 선택 관리"].exists)

        func value(_ index: Int) -> String {
            let cell = tiles.element(boundBy: index)
            return ([cell] + cell.descendants(matching: .any).allElementsBoundByIndex)
                .compactMap { $0.value as? String }.joined(separator: " ")
        }
        let save = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '회전 저장'")).firstMatch
        let turn = app.buttons["90도 회전"]

        rotate.tap()
        XCTAssertTrue(app.buttons["회전 취소"].waitForExistence(timeout: 5))
        XCTAssertTrue(save.exists)
        XCTAssertFalse(save.isEnabled)
        XCTAssertFalse(app.buttons["미리보기"].exists)
        XCTAssertFalse(app.buttons["좌우반전"].exists)
        XCTAssertFalse(drag.isEnabled)

        // Turning the second photo leaves the first one's preview as it was.
        tiles.element(boundBy: 0).tap()
        turn.tap()
        tiles.element(boundBy: 0).tap()
        tiles.element(boundBy: 1).tap()
        turn.tap()
        turn.tap()
        XCTAssertTrue(app.buttons["회전 저장 2장"].waitForExistence(timeout: 5))
        XCTAssertTrue(value(0).contains("90도 회전"), value(0))
        XCTAssertTrue(value(1).contains("180도 회전"), value(1))

        // Switching the mode off drops the unsaved turns and the selection.
        app.buttons["회전 모드 끄기"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["selection-bar"].firstMatch.exists)
        XCTAssertFalse(value(0).contains("회전"), value(0))
        XCTAssertTrue(drag.isEnabled)
        rotate.tap()
        XCTAssertTrue(app.staticTexts["선택 0장"].waitForExistence(timeout: 5))
        app.buttons["회전 모드 끄기"].tap()

        drag.tap()
        XCTAssertTrue(app.buttons["미리보기"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["좌우반전"].exists)
        XCTAssertFalse(app.buttons["회전 취소"].exists)
        XCTAssertFalse(save.exists)
        XCTAssertFalse(turn.exists)
        XCTAssertFalse(rotate.isEnabled)
        app.buttons["선택 모드 끄기"].tap()
        XCTAssertTrue(rotate.isEnabled)
        #endif
    }

    // The seeded photos are PNG: by default the first request converts them, switched off they are skipped.
    func testResultConfirmationEndsSelectionMode() {
        #if targetEnvironment(simulator)
        for consent in [false, true] {
            let app = XCUIApplication()
            // No argument for the first case: the stored or default setting must be on.
            if !consent { app.launchArguments += ["-convertLosslessFormats", "NO"] }
            app.launch()
            let grid = app.collectionViews["photo-grid"]
            XCTAssertTrue(grid.waitForExistence(timeout: 12))
            let photos = grid.cells.matching(identifier: "photo-cell")
            XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
            app.buttons["선택 모드 켜기"].tap()
            photos.element(boundBy: 0).tap()
            XCTAssertTrue(app.staticTexts["선택 1장"].waitForExistence(timeout: 5))
            app.buttons["좌우반전"].firstMatch.tap()
            XCTAssertTrue(app.navigationBars["좌우반전"].waitForExistence(timeout: 5))
            app.scrollViews.buttons["좌우반전"].firstMatch.tap()
            // iOS asks before modifying only in some configurations; a pending dialog would keep the result from showing.
            if consent {
                let modify = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                    .buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Modify")).firstMatch
                if modify.waitForExistence(timeout: 8) { modify.tap() }
            }
            let done = app.buttons["확인"]
            XCTAssertTrue(done.waitForExistence(timeout: 30))
            if consent {
                // Shown only when every photo succeeded; a failed, skipped or cancelled one changes the text.
                XCTAssertTrue(app.staticTexts["짜잔! 사진 편집이 완료됐어요 💕"].waitForExistence(timeout: 5),
                              "the conversion must succeed with the setting on")
            }
            if !consent {
                // A retry keeps its targets: the skipped photo is run again and reported again.
                let retry = app.buttons["실패·건너뜀 1장 다시 시도"]
                XCTAssertTrue(retry.waitForExistence(timeout: 5))
                retry.tap()
                XCTAssertTrue(retry.waitForExistence(timeout: 30), "the retry lost its target")
            }
            done.tap()
            XCTAssertTrue(app.buttons["선택 모드 켜기"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.descendants(matching: .any)["selection-bar"].firstMatch.exists)
            app.terminate()
        }
        #endif
    }

    func testSettingAutoConvertSurvivesRelaunch() {
        let app = XCUIApplication()
        app.launchArguments += ["-ui-test-no-permission"]
        func openToggle() -> XCUIElement {
            app.launch()
            XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 8))
            app.buttons["settings"].tap()
            let toggle = app.switches["auto-convert"]
            for _ in 0..<4 where !toggle.isHittable { app.swipeUp() }
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            return toggle
        }
        func flipSwitch(_ toggle: XCUIElement) {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        var toggle = openToggle()
        // No earlier test stores this setting on the freshly created simulator.
        XCTAssertEqual(toggle.value as? String, "1", "conversion must be on by default")
        flipSwitch(toggle)
        let after = toggle.value as? String
        XCTAssertEqual(after, "0")
        app.terminate()
        toggle = openToggle()
        XCTAssertEqual(toggle.value as? String, after, "the choice was not kept")
        flipSwitch(toggle)
    }

    // Named to run last: it removes seeded photos.
    func testZDeleteAsksAndKeepsPhotosWhenRefused() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        // Viewer: refusing keeps the photo, allowing removes exactly one.
        photos.element(boundBy: 0).tap()
        let position = app.staticTexts["viewer-position"]
        XCTAssertTrue(position.waitForExistence(timeout: 8))
        let total = Int(position.label.split(separator: " ").last ?? "") ?? 0
        app.buttons["viewer-delete"].tap()
        app.alerts.buttons["취소"].tap()
        app.buttons["viewer-delete"].tap()
        confirm(app)
        answerSystem(app, "Don")
        XCTAssertTrue(position.label.hasSuffix("/ \(total)"))
        app.buttons["viewer-delete"].tap()
        confirm(app)
        answerSystem(app, "Delete")
        let fewer = NSPredicate(format: "label ENDSWITH %@", "/ \(total - 1)")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: fewer, object: position)], timeout: 10), .completed)
        app.buttons["닫기"].tap()

        // Grid: refusing keeps the selection, allowing empties it.
        app.buttons["선택 모드 켜기"].tap()
        photos.element(boundBy: 0).tap()
        photos.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["선택 2장"].waitForExistence(timeout: 5))
        app.buttons["delete-selected"].tap()
        confirm(app)
        answerSystem(app, "Don")
        XCTAssertTrue(app.staticTexts["선택 2장"].waitForExistence(timeout: 5))
        app.buttons["delete-selected"].tap()
        confirm(app)
        answerSystem(app, "Delete")
        XCTAssertTrue(app.staticTexts["선택 0장"].waitForExistence(timeout: 10))
        #endif
    }

    // Named to run after the other delete test: it leaves the library empty. Split for the per test time limit.
    func testZEmptyingTheLibraryClosesTheViewer() {
        #if targetEnvironment(simulator)
        let app = XCUIApplication()
        app.launch()
        let grid = app.collectionViews["photo-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 12))
        let photos = grid.cells.matching(identifier: "photo-cell")
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))

        // All but one in bulk, then the very last one from the viewer.
        func deleteSelected() {
            app.buttons["delete-selected"].tap()
            confirm(app)
            answerSystem(app, "Delete")
            XCTAssertTrue(app.staticTexts["선택 0장"].waitForExistence(timeout: 20))
        }
        app.buttons["선택 모드 켜기"].tap()
        // One stroke takes everything below the screen; the few that are left are tapped.
        dragToBottom(app, grid)
        deleteSelected()
        let left = photos.count
        if left > 1 {
            for index in 1..<left { photos.element(boundBy: index).tap() }
            deleteSelected()
        }
        app.buttons["선택 모드 끄기"].tap()
        XCTAssertTrue(photos.element(boundBy: 0).waitForExistence(timeout: 8))
        XCTAssertEqual(photos.count, 1)
        photos.element(boundBy: 0).tap()
        let position = app.staticTexts["viewer-position"]
        XCTAssertTrue(position.waitForExistence(timeout: 8))
        XCTAssertEqual(position.label, "1 / 1")
        app.buttons["viewer-delete"].tap()
        confirm(app)
        answerSystem(app, "Delete")
        XCTAssertTrue(position.waitForNonExistence(timeout: 10), "the viewer must close with nothing left")
        XCTAssertTrue(app.staticTexts["표시할 사진이 없어요"].waitForExistence(timeout: 10))
        #endif
    }

    // A sideways stroke from a lower tile to the bottom edge, held until the grid stops at its end.
    private func dragToBottom(_ app: XCUIApplication, _ grid: XCUIElement) {
        let end = CGPoint(x: grid.frame.maxX - 30, y: grid.frame.maxY - 8)
        let frames = grid.cells.matching(identifier: "photo-cell").allElementsBoundByIndex.map(\.frame)
            .filter { grid.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        guard let start = frames.first(where: { end.x - $0.midX > end.y - $0.midY + 20 }) else {
            return XCTFail("no tile can start a sideways stroke to the bottom edge")
        }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: start.midX, dy: start.midY))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: end.x, dy: end.y)),
                   withVelocity: .default, thenHoldForDuration: 5)
    }

    private func answerSystem(_ app: XCUIApplication, _ prefix: String) {
        let predicate = NSPredicate(format: "label BEGINSWITH %@", prefix)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(predicate).firstMatch
        if system.waitForExistence(timeout: 8) { system.tap() }
        else { app.buttons.matching(predicate).firstMatch.tap() }
    }

    private func confirm(_ app: XCUIApplication) {
        let button = app.alerts.buttons["삭제"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    private func place(_ position: XCUIElement) -> Int {
        Int(position.label.split(separator: " ").first ?? "") ?? -1
    }

    private func expect(_ position: XCUIElement, _ value: Int, _ message: String) {
        let predicate = NSPredicate(format: "label BEGINSWITH %@", "\(value) /")
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: position)], timeout: 8)
        XCTAssertEqual(result, .completed, message)
    }
}
