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
        XCTAssertEqual(index.sharing?.outbox.map(\.kind), [.seed, .order])
    }

    func testPartialFirstUploadKeepsOrderAndReconcilesAliasOnRetry() {
        var index = MemoryIndex()
        index.append(photos("a", "b", "c"), year: 2026, title: "여름")
        index.link()
        let partial = album([row("b", 1), row("c", 2), row("twin", 3), row("other", 1, year: 2025)])
        XCTAssertFalse(index.canSendOrder(2026, in: partial))
        XCTAssertEqual(index.downloads(partial).map(\.id), ["twin", "other"])
        _ = index.merge(partial, fetched: [(2026, photos("twin")[0])])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["a", "b", "c", "twin"])
        index.adopt("a", as: "twin", year: 2026)
        XCTAssertTrue(index.canSendOrder(2026, in: partial))
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["twin", "b", "c"])
        XCTAssertEqual(index.year(2026)?.photos.first?.file, "a.jpg")
        XCTAssertTrue(index.uploads(partial).isEmpty)
        XCTAssertEqual(index.downloads(partial).map(\.id), ["other"])
        XCTAssertTrue(index.sharing?.outbox.contains { $0.kind == .order } == true)
    }

    func testUnregisteredPhotoDoesNotBlockOtherDownloadsInItsYear() {
        var index = linked(["missing", "ok"])
        index.setCover(photoID: "missing", year: 2026)
        index.record(.cover, year: 2026)
        index.record(.order, year: 2026)
        let state = album([row("ok", 1), row("partner", 2)],
                          [RemoteYear(year: 2026, title: "여름", cover: "ok")])
        XCTAssertEqual(index.uploads(state).map(\.photo.id), ["missing"])
        XCTAssertEqual(index.downloads(state).map(\.id), ["partner"])
        _ = index.merge(state, fetched: [(2026, photos("partner")[0])])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["missing", "ok", "partner"])
        XCTAssertEqual(index.year(2026)?.cover?.id, "missing")
        XCTAssertTrue(index.downloads(state).isEmpty)
        XCTAssertEqual(index.uploads(state).map(\.photo.id), ["missing"])
    }

    func testFailedDownloadDoesNotPublishPartialOrderOrReplaceCover() {
        var index = linked(["b", "a"])
        index.setCover(photoID: "b", year: 2026)
        index.record(.order, year: 2026)
        let state = album([row("a", 1), row("c", 2), row("b", 3), row("d", 4)],
                          [RemoteYear(year: 2026, title: "여름", cover: "c")])
        _ = index.merge(state, fetched: [(2026, photos("d")[0])])
        XCTAssertFalse(index.canSendOrder(2026, in: state))
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "a", "d"])
        XCTAssertEqual(index.year(2026)?.cover?.id, "b")
        XCTAssertEqual(index.downloads(state).map(\.id), ["c"])
        _ = index.merge(state, fetched: [(2026, photos("c")[0])])
        XCTAssertTrue(index.canSendOrder(2026, in: state))
        XCTAssertEqual(index.year(2026)?.cover?.id, "c")
        XCTAssertEqual(index.year(2026)?.title, "여름")
    }

    @MainActor
    func testUploadFailuresAreIndependentAndOnlyIncompletePhotosRetry() async throws {
        let index = linked(["large", "small", "bad", "huge", "refused", "last"])
        var transfers = PhotoTransfers()
        try await transfers.run(index.uploads(album([])), id: { $0.photo.id }) { item in
            switch item.photo.id {
            case "large": throw SharingError.full
            case "bad": return .unreadable
            case "huge": return .tooLarge
            case "refused": throw SharingError.failed(503)
            default: return .complete
            }
        }
        XCTAssertEqual(transfers.outcomes, ["large": .full, "small": .complete, "bad": .unreadable,
                                            "huge": .tooLarge, "refused": .failed, "last": .complete])
        let state = album([row("small", 1), row("last", 2)])
        XCTAssertEqual(index.uploads(state).map(\.photo.id), ["large", "bad", "huge", "refused"])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["large", "small", "bad", "huge", "refused", "last"])
    }

    @MainActor
    func testOfflineUploadRecoveryUsesRegisteredRowsWithoutClaimingAgain() async throws {
        let index = linked(["a", "b", "c", "d"])
        var transfers = PhotoTransfers()
        try await transfers.run(index.uploads(album([])), id: { $0.photo.id }) { item in
            if item.photo.id == "c" { throw SharingError.offline }
            return .complete
        }
        XCTAssertTrue(transfers.interrupted)
        XCTAssertNil(transfers.outcomes["d"])
        var stored = row("c", 3, uploaded: false)
        stored.stored = true
        let state = album([row("a", 1), row("b", 2, uploaded: false), stored])
        let retry = index.uploads(state)
        XCTAssertEqual(retry.map(\.photo.id), ["b", "c", "d"])
        XCTAssertEqual(retry.map(\.step), [.upload, .confirm, .claim])
        XCTAssertTrue(index.uploads(album([row("a", 1), row("b", 2), row("c", 3), row("d", 4)])).isEmpty)
    }

    @MainActor
    func testDownloadFailureAndOfflineResumePreserveCoverAndOrder() async throws {
        var index = linked(["a"])
        index.setCover(photoID: "a", year: 2026)
        let state = album([row("a", 1), row("b", 2), row("c", 3), row("d", 4), row("e", 5), row("C", 3)],
                          [RemoteYear(year: 2026, title: "여름", cover: "b")])
        var fetched: [(year: Int, photo: MemoryPhoto)] = []
        var transfers = PhotoTransfers()
        try await transfers.run(index.downloads(state), id: { $0.id }) { photo in
            if photo.id == "b" { throw SharingError.failed(500) }
            if photo.id == "d" { throw SharingError.offline }
            fetched.append((photo.year, photos(photo.id)[0]))
            return .complete
        }
        XCTAssertEqual(transfers.outcomes, ["b": .failed, "c": .complete, "d": .offline])
        _ = index.merge(state, fetched: fetched)
        XCTAssertEqual(index.year(2026)?.cover?.id, "a")
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["a", "c"])
        var resumed = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let retry = resumed.downloads(state)
        XCTAssertEqual(retry.map(\.id), ["b", "d", "e"])
        _ = resumed.merge(state, fetched: retry.map { ($0.year, photos($0.id)[0]) })
        XCTAssertEqual(resumed.year(2026)?.photos.map(\.id), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(resumed.year(2026)?.cover?.id, "b")
        XCTAssertEqual(resumed.year(2026)?.title, "여름")
        XCTAssertTrue(resumed.downloads(state).isEmpty)
    }

    @MainActor
    func testMembershipErrorsStillStopTheBatch() async throws {
        var transfers = PhotoTransfers()
        do {
            try await transfers.run(["a", "b"], id: { $0 }) { _ in throw SharingError.notMember }
            XCTFail("Membership failure must propagate")
        } catch SharingError.notMember {
            XCTAssertTrue(transfers.outcomes.isEmpty)
        }
    }

    func testMissingUploadedFileUsesExistingIDAndPreservesAlbum() {
        var index = linked(["A", "b"])
        index.setCover(photoID: "A", year: 2026)
        var missing = row("a", 1)
        missing.stored = false
        var remote = album([missing, row("b", 2)], [RemoteYear(year: 2026, title: "여름", cover: "a")])
        let retry = index.uploads(remote)
        XCTAssertEqual(retry.map(\.photo.id), ["A"])
        XCTAssertEqual(retry.map(\.step), [.upload])
        XCTAssertTrue(index.downloads(remote).isEmpty)
        _ = index.merge(remote, fetched: [])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["A", "b"])
        XCTAssertEqual(index.year(2026)?.cover?.id, "A")
        XCTAssertEqual(index.year(2026)?.title, "여름")
        remote.photos?[0].stored = true
        XCTAssertTrue(index.uploads(remote).isEmpty)
    }

    func testMissingFileWithoutLocalCopyWaitsForPartnerAndNeverRevivesDeletedPhoto() {
        var missing = row("missing", 1)
        missing.stored = false
        let index = linked(["a", "deleted"])
        let remote = album([missing, row("a", 2), row("deleted", 3, deleted: true), row("other", 4)])
        XCTAssertTrue(index.uploads(remote).isEmpty)
        XCTAssertEqual(index.downloads(remote).map(\.id), ["other"])
    }

    @MainActor
    func testCleanup503RetriesOnlyStoredTombstonesAndKeepsDownloads() async throws {
        var index = linked(["a"])
        let dead = row("DEAD", 1, deleted: true)
        var removed = row("removed", 2, deleted: true)
        removed.stored = false
        var remote = album([dead, row("dead", 1, deleted: true), removed, row("a", 3), row("b", 4)])
        let fetched = index.downloads(remote)
        XCTAssertEqual(fetched.map(\.id), ["b"])
        _ = index.merge(remote, fetched: fetched.map { ($0.year, photos($0.id)[0]) })
        var requests: [[String]] = []
        let cleaned = try await remote.cleanDeletedFiles { ids in
            requests.append(ids)
            throw SharingError.failed(503)
        }
        XCTAssertFalse(cleaned)
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["a", "b"])
        XCTAssertTrue(index.downloads(remote).isEmpty)
        let retried = try await remote.cleanDeletedFiles { requests.append($0) }
        XCTAssertTrue(retried)
        remote.photos = [removed, row("a", 3), row("b", 4)]
        let done = try await remote.cleanDeletedFiles { requests.append($0) }
        XCTAssertTrue(done)
        XCTAssertEqual(requests, [["dead"], ["dead"]])
    }

    @MainActor
    func testCleanupOfflineAndPermissionErrorsAreDistinctFrom503() async throws {
        let state = album([row("dead", 1, deleted: true)])
        for failure in [SharingError.offline, .failed(401), .failed(403), .notMember, .locked] {
            do {
                _ = try await state.cleanDeletedFiles { _ in throw failure }
                XCTFail("Expected \(failure)")
            } catch let error as SharingError {
                XCTAssertEqual(error, failure)
            }
        }
        let retried = try await state.cleanDeletedFiles { XCTAssertEqual($0, ["dead"]) }
        XCTAssertTrue(retried)
    }

    @MainActor
    func testPermissionFailureStopsTransfersBut503DoesNot() async throws {
        for code in [401, 403] {
            var batch = PhotoTransfers()
            do {
                try await batch.run(["first", "denied", "last"], id: { $0 }) { id in
                    if id == "denied" { throw SharingError.failed(code) }
                    return .complete
                }
                XCTFail("Expected permission failure")
            } catch let error as SharingError {
                XCTAssertTrue(error.isAccessDenied)
                XCTAssertEqual(batch.outcomes, ["first": .complete])
            }
        }
        var batch = PhotoTransfers()
        try await batch.run(["first", "failed", "last"], id: { $0 }) { id in
            if id == "failed" { throw SharingError.failed(503) }
            return .complete
        }
        XCTAssertEqual(batch.outcomes, ["first": .complete, "failed": .failed, "last": .complete])
    }

    @MainActor
    func testRepairRetriesAfterOfflineOr503AndSkipsCompletedFile() async throws {
        let index = linked(["a", "b"])
        var missing = row("a", 1)
        missing.stored = false
        let state = album([missing, row("b", 2)])
        for failure in [SharingError.offline, .failed(503)] {
            var batch = PhotoTransfers()
            try await batch.run(index.uploads(state), id: { $0.photo.id }) { item in
                XCTAssertEqual(item.step, .upload)
                throw failure
            }
            XCTAssertEqual(batch.failures, 1)
            XCTAssertEqual(batch.interrupted, failure == .offline)
            XCTAssertEqual(index.uploads(state).map(\.photo.id), ["a"])
        }
        XCTAssertTrue(index.uploads(album([row("a", 1), row("b", 2)])).isEmpty)
    }

    func testFirstSyncKeepsConflictingAndLongTitlesUntilChosen() throws {
        for title in ["우리 여행", String(repeating: "가", count: 201)] {
            var index = MemoryIndex()
            index.append(photos("a"), year: 2026, title: title)
            index.link()
            let shared = String(title.prefix(200)) == title ? "둘의 여름" : String(title.prefix(200))
            let state = album([row("a", 1)], [RemoteYear(year: 2026, title: shared, cover: nil)])
            _ = index.merge(state, fetched: [])
            var saved = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
            XCTAssertEqual(saved.year(2026)?.title, title)
            XCTAssertEqual(saved.titleConflicts.first?.sharedTitle, shared)
            saved.resolveTitle(year: 2026, keepLocal: false)
            XCTAssertEqual(saved.year(2026)?.title, shared)
            XCTAssertTrue(saved.titleConflicts.isEmpty)
        }
    }

    func testConfirmingLocalTitleQueuesAnExplicitChange() {
        var index = MemoryIndex()
        index.append(photos("a"), year: 2026, title: "여름")
        index.link()
        let state = album([row("a", 1)], [RemoteYear(year: 2026, title: "여행", cover: nil)])
        _ = index.merge(state, fetched: [])
        index.resolveTitle(year: 2026, keepLocal: true)
        XCTAssertEqual(index.year(2026)?.title, "여름")
        XCTAssertTrue(index.sharing?.outbox.contains { $0.kind == .title } == true)
        XCTAssertTrue(index.titleConflicts.isEmpty)
    }

    func testLongTitleEditStaysLocalUntilItIsShortened() {
        var index = linked(["a"])
        let title = String(repeating: "가", count: 201)
        index.setTitle(title, year: 2026)
        index.record(.title, year: 2026)
        let state = album([row("a", 1)], [RemoteYear(year: 2026, title: "여름", cover: nil)])
        _ = index.merge(state, fetched: [])
        XCTAssertEqual(index.titleConflicts.first?.sharedTitle, "여름")
        index.resolveTitle(year: 2026, keepLocal: true)
        XCTAssertEqual(index.year(2026)?.title, title)
        index.setTitle("짧은 제목", year: 2026)
        index.record(.title, year: 2026)
        XCTAssertTrue(index.titleConflicts.isEmpty)
        XCTAssertEqual(index.sharing?.outbox.map(\.kind), [.title])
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
