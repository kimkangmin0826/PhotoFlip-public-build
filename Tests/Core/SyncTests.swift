import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PhotoFlipCore
#else
@testable import PhotoFlip
#endif

final class SyncTests: XCTestCase {
    private func photos(_ ids: String...) -> [MemoryPhoto] {
        ids.map { MemoryPhoto(id: $0, file: "\($0).jpg") }
    }

    private func row(_ id: String, _ position: Double, year: Int = 2026, uploaded: Bool = true,
                     deleted: Bool = false) -> RemotePhoto {
        RemotePhoto(id: id, year: year, position: position, registered: 0, uploaded: uploaded,
                    deleted: deleted, stored: uploaded)
    }

    private func album(_ rows: [RemotePhoto], _ years: [RemoteYear] = []) -> RemoteState {
        RemoteState(status: "ok", years: years, photos: rows)
    }

    private func linked(_ ids: [String]) -> MemoryIndex {
        var index = MemoryIndex()
        index.append(ids.map { MemoryPhoto(id: $0, file: "\($0).jpg") }, year: 2026, title: "여름")
        index.link()
        index.sharing?.outbox = []
        return index
    }

    func testIndexFromVersion12StillDecodesAndStaysOnTheDevice() throws {
        let old = #"{"version":1,"years":[{"year":2026,"title":"t","photos":[{"id":"A","file":"A.jpg"}]}]}"#
        var index = try JSONDecoder().decode(MemoryIndex.self, from: Data(old.utf8))
        XCTAssertNil(index.sharing)
        index.record(.delete, year: 2026, photoID: "A")
        XCTAssertNil(index.sharing)
        index.link()
        XCTAssertEqual(index.sharing?.outbox.map(\.kind), [.seed])
    }

    func testCapitalIDsMatchTheServer() {
        var index = linked(["AB", "CD"])
        XCTAssertEqual(index.uploads(album([row("ab", 1)])).map(\.photo.id), ["CD"])
        XCTAssertTrue(index.downloads(album([row("ab", 1), row("cd", 2)])).isEmpty)
        let removed = index.merge(album([row("ab", 1, deleted: true)]), fetched: [])
        XCTAssertEqual(removed.map(\.id), ["AB"])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["CD"])
    }

    func testAnEmptyAlbumDeletesNothing() {
        var index = linked(["a", "b"])
        XCTAssertTrue(index.merge(album([]), fetched: []).isEmpty)
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["a", "b"])
        XCTAssertEqual(index.uploads(album([])).count, 2)
    }

    func testDeletedPhotosDoNotComeBack() {
        var index = linked(["a", "b"])
        index.remove(photoID: "a", year: 2026)
        index.record(.delete, year: 2026, photoID: "a")
        let state = album([row("a", 1), row("b", 2)])
        XCTAssertTrue(index.downloads(state).isEmpty)
        _ = index.merge(state, fetched: [(2026, photos("a")[0])])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b"])
        XCTAssertTrue(index.uploads(album([row("b", 2, deleted: true)])).isEmpty)
    }

    func testPartnerPhotosOrderTitleAndCoverArrive() {
        var index = linked(["a", "b"])
        let state = album([row("c", 1), row("b", 2), row("a", 3), row("d", 1, year: 2025)],
                          [RemoteYear(year: 2026, title: "함께", cover: "c"),
                           RemoteYear(year: 2025, title: "작년", cover: nil)])
        XCTAssertEqual(index.downloads(state).map(\.id), ["c", "d"])
        _ = index.merge(state, fetched: [(2026, photos("c")[0]), (2025, photos("d")[0])])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(index.year(2026)?.title, "함께")
        XCTAssertEqual(index.year(2026)?.cover?.id, "c")
        XCTAssertEqual(index.year(2025)?.title, "작년")
    }

    func testUnsentChangesSurviveAMerge() {
        var index = linked(["a", "b"])
        index.setTitle("새 제목", year: 2026)
        index.record(.title, year: 2026)
        index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
        index.record(.order, year: 2026)
        _ = index.merge(album([row("a", 1), row("b", 2)], [RemoteYear(year: 2026, title: "옛", cover: nil)]), fetched: [])
        XCTAssertEqual(index.year(2026)?.title, "새 제목")
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "a"])
    }

    func testTheSamePictureTakesTheAlbumID() {
        var index = linked(["A", "B"])
        index.setCover(photoID: "A", year: 2026)
        index.adopt("A", as: "z", year: 2026)
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["z", "B"])
        XCTAssertEqual(index.year(2026)?.cover?.id, "z")
        index.adopt("B", as: "z", year: 2026)
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["z"])
        XCTAssertEqual(index.sharing?.outbox.count, 0)
    }

    func testMergingDuplicatesKeepsTheOriginalFile() {
        var index = linked(["original"])
        index.append([MemoryPhoto(id: "z", file: "z.jpg")], year: 2026, title: nil)
        let dropped = index.adopt("original", as: "z", year: 2026)
        XCTAssertEqual(index.year(2026)?.photos, [MemoryPhoto(id: "z", file: "original.jpg")])
        XCTAssertEqual(dropped.map(\.file), ["z.jpg"])
    }

    func testRemovalDuringAClaimAlsoRemovesTheTwin() {
        for removed in ["a", "z"] {
            var index = linked(["a"])
            index.append(photos("z"), year: 2026, title: nil)
            index.remove(photoID: removed, year: 2026)
            index.record(.delete, year: 2026, photoID: removed)
            index.adopt("a", as: "z", year: 2026)
            XCTAssertNil(index.year(2026), removed)
            XCTAssertTrue(index.sharing?.outbox.contains { $0.photoID == "z" } == true, removed)
        }
    }

    func testRemovalDuringAClaimReachesTheAlbumID() {
        var index = linked(["a", "b"])
        index.remove(photoID: "a", year: 2026)
        index.record(.delete, year: 2026, photoID: "a")
        index.adopt("a", as: "z", year: 2026)
        XCTAssertEqual(index.sharing?.outbox.compactMap(\.photoID), ["z"])
        index.sharing?.outbox = []
        index.adopt("gone", as: "y", year: 2026)
        XCTAssertEqual(index.sharing?.outbox.compactMap(\.photoID), ["y"])
    }
}
