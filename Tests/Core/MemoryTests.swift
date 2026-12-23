import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PhotoFlipCore
#else
@testable import PhotoFlip
#endif

final class MemoryTests: XCTestCase {
    private func photos(_ ids: String...) -> [MemoryPhoto] {
        ids.map { MemoryPhoto(id: $0, file: "\($0).jpg") }
    }

    func testMemoryFilesSortByNumber() {
        let names = ["추억_10.jpg", "추억_2.jpg", "추억_1.jpg"]
        XCTAssertEqual(MemoryOrder.byName(names) { $0 }, ["추억_1.jpg", "추억_2.jpg", "추억_10.jpg"])
    }

    func testRemovingTheLastPhotoHidesTheYear() {
        var index = MemoryIndex()
        index.append(photos("a"), year: 2025, title: nil)
        index.append(photos("b"), year: 2026, title: "  ")
        XCTAssertEqual(index.visibleYears.map(\.year), [2026, 2025])
        XCTAssertEqual(index.year(2026)?.title, MemoryYear.defaultTitle(2026))
        XCTAssertEqual(index.remove(photoID: "b", year: 2026)?.id, "b")
        XCTAssertEqual(index.visibleYears.map(\.year), [2025])
        XCTAssertNil(index.year(2026))
    }

    func testMovingAndChoosingACover() {
        var index = MemoryIndex()
        index.append(photos("a", "b", "c"), year: 2026, title: nil)
        index.move(year: 2026, from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "c", "a"])
        XCTAssertEqual(index.year(2026)?.cover?.id, "b")
        index.setCover(photoID: "c", year: 2026)
        XCTAssertEqual(index.year(2026)?.cover?.id, "c")
        index.remove(photoID: "c", year: 2026)
        XCTAssertEqual(index.year(2026)?.cover?.id, "b")
    }

    func testSlideshowAdvancesPausesAndFinishes() {
        var show = Slideshow(count: 2)
        show.tick(Slideshow.seconds)
        XCTAssertEqual(show.index, 1)
        show.toggle()
        show.tick(Slideshow.seconds)
        XCTAssertFalse(show.isFinished)
        show.toggle()
        show.tick(Slideshow.seconds)
        XCTAssertTrue(show.isFinished)
        XCTAssertFalse(show.isPlaying)
        XCTAssertEqual(show.fill(1), 1)
        show.toggle()
        XCTAssertEqual(show.index, 0)
        XCTAssertTrue(show.isPlaying)
    }
}
