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

    func testFullClaimAllowsSmallerFilesAndBoundsRetriesAfterRestart() throws {
        var index = linked(["large", "small", "bigger", "tiny"])
        let bytes = ["large": 400, "small": 40, "bigger": 500, "tiny": 10]
        var capacity = ClaimCapacity()
        var free = 50
        var claims: [String] = []
        var deferred: [String: Int] = [:]
        for item in index.uploads(album([])) {
            let id = item.photo.id
            let size = bytes[id]!
            XCTAssertTrue(capacity.canPrepare(id))
            if capacity.canClaim(id, bytes: size) {
                claims.append(id)
                if size <= free {
                    free -= size
                    continue
                }
                capacity.reject(id)
            }
            deferred[id] = size
        }
        XCTAssertEqual(claims, ["large", "small", "tiny"])
        XCTAssertEqual(free, 0)
        XCTAssertEqual(deferred, ["large": 400, "bigger": 500])
        index.sharing?.deferredClaimSizes = deferred
        let restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let retry = restored.uploads(album([row("small", 1), row("tiny", 2)]))
        XCTAssertEqual(retry.map(\.photo.id), ["large", "bigger"])
        var next = ClaimCapacity(sizes: restored.sharing!.deferredClaimSizes!)
        XCTAssertTrue(next.canPrepare("large"))
        XCTAssertTrue(next.canClaim("large", bytes: 400))
        next.reject("large")
        XCTAssertFalse(next.canPrepare("bigger"))
        XCTAssertTrue(next.canPrepare("new"))
        XCTAssertTrue(next.canClaim("new", bytes: 20))
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["large", "small", "bigger", "tiny"])
    }

    func testFullRetryProbesSmallestFirstAndLeavesRegisteredFilesIndependent() {
        var index = linked(["large", "small", "stored", "missing"])
        index.sharing?.deferredClaimSizes = ["large": 400, "small": 40]
        var stored = row("stored", 1, uploaded: false)
        stored.stored = true
        let retry = index.uploads(album([stored, row("missing", 2, uploaded: false)]))
        XCTAssertEqual(retry.map(\.step), [.confirm, .upload, .claim, .claim])
        XCTAssertEqual(retry.map(\.photo.id), ["stored", "missing", "small", "large"])
        var capacity = ClaimCapacity(sizes: index.sharing!.deferredClaimSizes!)
        XCTAssertTrue(capacity.canClaim("small", bytes: 40))
        capacity.reject("small")
        XCTAssertFalse(capacity.canPrepare("large"))
        XCTAssertFalse(capacity.canClaim("same", bytes: 40))
        XCTAssertTrue(ClaimCapacity(sizes: capacity.sizes).canPrepare("large"))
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

    func testSecondDeviceDoesNotOverwriteSharedOrderAcrossSyncs() throws {
        var index = MemoryIndex()
        index.append(photos("b1", "b2"), year: 2026, title: "여름")
        index.link()
        let state = album([row("a1", 1), row("a2", 2), row("b1", 3), row("b2", 4)])
        _ = index.merge(state, fetched: photos("a1", "a2").map { (2026, $0) })
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        _ = restored.merge(state, fetched: [])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["a1", "a2", "b1", "b2"])
        XCTAssertFalse(restored.sharing!.outbox.contains { $0.kind == .order })
    }

    func testAddingPhotosAfterLinkPreservesImportOrderOnRetry() throws {
        var index = linked(["old"])
        index.append(photos("a", "b", "c"), year: 2026, title: nil)
        let partial = album([row("old", 1), row("b", 2), row("c", 3)])
        _ = index.merge(partial, fetched: [])
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let retry = album([row("old", 1), row("b", 2), row("c", 3), row("a", 4)])
        _ = restored.merge(retry, fetched: [])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["old", "a", "b", "c"])
        XCTAssertTrue(restored.sharing!.outbox.contains { $0.kind == .order })
        let plan = restored.orderPlan(year: 2026, remote: retry)
        XCTAssertEqual(plan.expected, ["old", "b", "c", "a"])
        XCTAssertEqual(plan.target, ["old", "a", "b", "c"])
        _ = restored.merge(album([row("old", 1), row("a", 2), row("b", 3), row("c", 4)]), fetched: [])
        XCTAssertFalse(restored.sharing!.outbox.contains { $0.kind == .order })
    }

    func testConcurrentMovesKeepWinningServerOrderAndNewPhotos() throws {
        var first = linked(["a", "b", "c"])
        let initial = album([row("a", 1), row("b", 2), row("c", 3)])
        _ = first.merge(initial, fetched: [])
        var second = first
        first.move(year: 2026, from: IndexSet(integer: 0), to: 3)
        second.move(year: 2026, from: IndexSet(integer: 2), to: 0)
        let winner = first.orderPlan(year: 2026, remote: initial)
        XCTAssertEqual(winner.target, ["b", "c", "a"])
        XCTAssertEqual(second.orderPlan(year: 2026, remote: initial).target, ["c", "a", "b"])
        let updated = album([row("b", 1), row("c", 2), row("a", 3), row("new", 4)])
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(second))
        let conflict = restored.orderPlan(year: 2026, remote: updated)
        XCTAssertEqual(conflict.conflicts.count, 1)
        XCTAssertEqual(conflict.expected, conflict.target)
        _ = restored.merge(updated, fetched: [(2026, photos("new")[0])])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["b", "c", "a", "new"])
        XCTAssertTrue(restored.sharing!.outbox.isEmpty)
    }

    func testRepeatedMovesWithUnregisteredPhotoKeepLatestOrder() {
        let initial = album([row("b", 1), row("c", 2), row("d", 3)])
        var index = linked(["b", "c", "d"])
        _ = index.merge(initial, fetched: [])
        index.append(photos("x"), year: 2026, title: nil)
        index.prepareForUpload(initial)
        index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
        let first = index.orderPlan(year: 2026, remote: initial)
        XCTAssertEqual(first.target, ["c", "b", "d"])
        index.beginOrderWrite(year: 2026, plan: first)
        index.acknowledgeOrder(year: 2026, plan: first)
        XCTAssertEqual(index.sharing?.sharedOrders?[2026], first.target)
        XCTAssertNil(index.sharing?.pendingOrders?[2026])
        let applied = album([row("c", 1), row("b", 2), row("d", 3)])
        _ = index.merge(applied, fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 1), to: 3)
        let second = index.orderPlan(year: 2026, remote: applied)
        XCTAssertTrue(second.conflicts.isEmpty)
        XCTAssertEqual(second.target, ["c", "d", "b"])
        _ = index.merge(applied, fetched: [])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["c", "d", "b", "x"])
    }

    func testMoveDuringFinalPullIsNotDiscarded() {
        let initial = album([row("a", 1), row("b", 2), row("c", 3)])
        var index = linked(["a", "b", "c"])
        _ = index.merge(initial, fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
        let first = index.orderPlan(year: 2026, remote: initial)
        XCTAssertEqual(first.target, ["b", "a", "c"])
        index.beginOrderWrite(year: 2026, plan: first)
        index.acknowledgeOrder(year: 2026, plan: first)
        index.move(year: 2026, from: IndexSet(integer: 1), to: 3)
        let applied = album([row("b", 1), row("a", 2), row("c", 3)])
        _ = index.merge(applied, fetched: [])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "c", "a"])
        XCTAssertEqual(index.orderPlan(year: 2026, remote: applied).target, ["b", "c", "a"])
    }

    func testMoveDuringOrderRequestSurvivesSuccessAndLostReply() throws {
        for replyLost in [false, true] {
            let initial = album([row("a", 1), row("b", 2), row("c", 3)])
            var index = linked(["a", "b", "c"])
            _ = index.merge(initial, fetched: [])
            index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
            let first = index.orderPlan(year: 2026, remote: initial)
            index.beginOrderWrite(year: 2026, plan: first)
            index.move(year: 2026, from: IndexSet(integer: 1), to: 3)
            if !replyLost { index.acknowledgeOrder(year: 2026, plan: first) }
            var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
            XCTAssertEqual(restored.sharing?.pendingOrders?[2026]?.target, replyLost ? first.target : nil)
            let applied = album([row("b", 1), row("a", 2), row("c", 3), row("new", 4)])
            restored.prepareForUpload(applied)
            let retry = restored.orderPlan(year: 2026, remote: applied)
            XCTAssertTrue(retry.conflicts.isEmpty)
            XCTAssertEqual(retry.target, ["b", "c", "a", "new"])
            restored.beginOrderWrite(year: 2026, plan: retry)
            restored.acknowledgeOrder(year: 2026, plan: retry)
            XCTAssertEqual(restored.sharing?.sharedOrders?[2026], retry.target)
            XCTAssertTrue(restored.sharing!.outbox.isEmpty)
        }
    }

    func testLostMoveDuringTwoPartialImportsAndConcurrentPartnerEdit() throws {
        var index = linked(["old"])
        index.setCover(photoID: "old", year: 2026)
        let initial = album([row("old", 1)])
        _ = index.merge(initial, fetched: [])
        index.append(photos("a", "b"), year: 2026, title: nil)
        index.prepareForUpload(initial)
        let partial = album([row("old", 1), row("b", 2)])
        _ = index.merge(partial, fetched: [])
        index.append(photos("c", "d"), year: 2026, title: nil)
        index.prepareForUpload(partial)
        let registered = album(partial.photos! + [row("d", 3)])
        _ = index.merge(registered, fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 4), to: 0)
        let sent = index.orderPlan(year: 2026, remote: registered)
        XCTAssertEqual(sent.target, ["d", "old", "b"])
        index.beginOrderWrite(year: 2026, plan: sent)
        index.move(year: 2026, from: IndexSet(integer: 1), to: 5)
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let added = album([row("d", 1), row("old", 2), row("partner", 3), row("b", 4)])
        restored.prepareForUpload(added)
        XCTAssertNil(restored.sharing?.pendingOrders?[2026])
        XCTAssertEqual(restored.sharing?.sharedOrders?[2026], sent.target)
        let recovered = album(added.photos! + [row("c", 5), row("a", 6)])
        let retry = restored.orderPlan(year: 2026, remote: recovered)
        XCTAssertTrue(retry.conflicts.isEmpty)
        XCTAssertEqual(retry.target, ["d", "a", "partner", "b", "c", "old"])
        restored.beginOrderWrite(year: 2026, plan: retry)
        let winner = album([row("b", 1), row("old", 2), row("partner", 3), row("d", 4), row("c", 5), row("a", 6)])
        var accepted = restored
        accepted.acknowledgeOrder(year: 2026, plan: retry)
        let applied = album(retry.target.enumerated().map { row($0.element, Double($0.offset)) })
        _ = accepted.merge(applied, fetched: [(2026, photos("partner")[0])])
        XCTAssertEqual(accepted.year(2026)?.photos.map(\.id), retry.target)
        XCTAssertTrue(accepted.sharing!.outbox.isEmpty)
        restored.reconcileOrder(year: 2026, remote: winner)
        let conflict = restored.orderPlan(year: 2026, remote: winner)
        XCTAssertEqual(conflict.conflicts.count, 1)
        XCTAssertEqual(conflict.target, winner.order(in: 2026))
        _ = restored.merge(winner, fetched: [(2026, photos("partner")[0])])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), winner.order(in: 2026))
        XCTAssertEqual(restored.year(2026)?.coverID, "old")
        XCTAssertEqual(restored.year(2026)?.title, "여름")
        XCTAssertTrue(restored.sharing!.outbox.isEmpty)
    }

    func testUnappliedOrderRetriesButPartnerMoveIsNotOverwritten() {
        let initial = album([row("a", 1), row("b", 2), row("c", 3)])
        var index = linked(["a", "b", "c"])
        _ = index.merge(initial, fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
        let first = index.orderPlan(year: 2026, remote: initial)
        index.beginOrderWrite(year: 2026, plan: first)
        var stale = index
        index.prepareForUpload(initial)
        XCTAssertEqual(index.orderPlan(year: 2026, remote: initial).target, first.target)
        let changed = album([row("c", 1), row("b", 2), row("a", 3)])
        stale.prepareForUpload(changed)
        let plan = stale.orderPlan(year: 2026, remote: changed)
        XCTAssertEqual(plan.conflicts.count, 1)
        XCTAssertEqual(plan.target, ["c", "b", "a"])
    }

    func testMultipleImportsPreserveEarlierAndLaterBatchesAfterOfflineRetry() throws {
        var index = MemoryIndex()
        index.link()
        index.append(photos("a", "b"), year: 2026, title: "여름")
        index.prepareForUpload(album([]))
        let partial = album([row("b", 1)])
        _ = index.merge(partial, fetched: [])
        index.append(photos("c", "d"), year: 2026, title: nil)
        index.prepareForUpload(partial)
        let next = album([row("b", 1), row("c", 2), row("d", 3)])
        for id in index.orderPlan(year: 2026, remote: next).completed { index.finish(id) }
        _ = index.merge(next, fetched: [])
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let retry = album([row("b", 1), row("c", 2), row("d", 3), row("a", 4)])
        let plan = restored.orderPlan(year: 2026, remote: retry)
        XCTAssertEqual(plan.target, ["a", "b", "c", "d"])
        _ = restored.merge(retry, fetched: [])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(restored.year(2026)?.title, "여름")
    }

    func testStaggeredImportRetriesKeepPartnerSlotsAndCover() throws {
        var index = linked(["old"])
        index.setCover(photoID: "old", year: 2026)
        let initial = album([row("old", 1)])
        _ = index.merge(initial, fetched: [])
        index.append(photos("a", "b"), year: 2026, title: nil)
        index.prepareForUpload(initial)
        let first = album([row("old", 1), row("b", 2)])
        _ = index.merge(first, fetched: [])
        index.append(photos("c", "d"), year: 2026, title: nil)
        index.prepareForUpload(first)
        let second = album([row("old", 1), row("b", 2), row("partner", 3), row("d", 4)])
        _ = index.merge(second, fetched: [(2026, photos("partner")[0])])
        index.append(photos("e", "f"), year: 2026, title: nil)
        index.prepareForUpload(second)
        let retry = album(second.photos! + [row("e", 5), row("f", 6), row("c", 7)])
        let partial = index.orderPlan(year: 2026, remote: retry)
        XCTAssertEqual(partial.target, ["old", "b", "partner", "c", "d", "e", "f"])
        XCTAssertTrue(partial.completed.isEmpty)
        index.beginOrderWrite(year: 2026, plan: partial)
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let final = album(partial.target.enumerated().map { row($0.element, Double($0.offset)) } + [row("a", 8)])
        restored.prepareForUpload(final)
        let plan = restored.orderPlan(year: 2026, remote: final)
        XCTAssertEqual(plan.target, ["old", "a", "partner", "b", "c", "d", "e", "f"])
        XCTAssertTrue(plan.conflicts.isEmpty)
        restored.acknowledgeOrder(year: 2026, plan: plan)
        XCTAssertTrue(restored.sharing!.outbox.isEmpty)
        XCTAssertEqual(restored.year(2026)?.coverID, "old")
        XCTAssertEqual(restored.year(2026)?.title, "여름")
    }

    func testLostOrderReplyDoesNotResendAppliedMoveAfterRestart() throws {
        var index = linked(["a", "b", "c"])
        let initial = album([row("a", 1), row("b", 2), row("c", 3)])
        _ = index.merge(initial, fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 0), to: 3)
        let sent = index.orderPlan(year: 2026, remote: initial)
        XCTAssertEqual(sent.target, ["b", "c", "a"])
        let saved = try JSONEncoder().encode(index)
        let applied = album([row("b", 1), row("c", 2), row("a", 3), row("d", 4)])
        var resumed = try JSONDecoder().decode(MemoryIndex.self, from: saved)
        let retry = resumed.orderPlan(year: 2026, remote: applied)
        XCTAssertEqual(retry.target, retry.expected)
        XCTAssertTrue(retry.conflicts.isEmpty)
        XCTAssertEqual(retry.completed.count, 1)
        _ = resumed.merge(applied, fetched: [(2026, photos("d")[0])])
        XCTAssertEqual(resumed.year(2026)?.photos.map(\.id), ["b", "c", "a", "d"])
        XCTAssertFalse(resumed.sharing!.outbox.contains { $0.kind == .order })

        let changed = album([row("c", 1), row("a", 2), row("b", 3)])
        let stale = index.orderPlan(year: 2026, remote: changed)
        XCTAssertEqual(stale.conflicts.count, 1)
        XCTAssertEqual(stale.target, ["c", "a", "b"])
    }

    func testOfflineMoveAfterDeviceReplacementPreservesRemoteChangesAndDeletion() throws {
        var index = linked(["a", "b", "c"])
        _ = index.merge(album([row("a", 1), row("b", 2), row("c", 3)]), fetched: [])
        index.move(year: 2026, from: IndexSet(integer: 0), to: 3)
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let latest = album([row("c", 1), row("a", 2), row("b", 3, deleted: true), row("new", 4)])
        let plan = restored.orderPlan(year: 2026, remote: latest)
        XCTAssertEqual(plan.expected, ["c", "a", "new"])
        XCTAssertEqual(plan.target, plan.expected)
        let deleted = restored.merge(latest, fetched: [(2026, photos("new")[0])])
        XCTAssertEqual(deleted.map(\.id), ["b"])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["c", "a", "new"])
        XCTAssertTrue(restored.sharing!.outbox.isEmpty)
    }

    func testImportDoesNotMoveExistingPhotosOrOverwriteLaterPartnerChanges() {
        var index = MemoryIndex()
        index.append(photos("old2", "old1", "a", "b", "c"), year: 2026, title: "여름")
        index.link()
        index.prepareForUpload(album([row("old1", 1), row("old2", 2)]))
        let first = album([row("old2", 1), row("old1", 2), row("b", 3), row("partner", 4), row("c", 5)])
        _ = index.merge(first, fetched: [(2026, photos("partner")[0])])
        let retry = album([row("old1", 1), row("old2", 2), row("b", 3), row("partner", 4), row("c", 5), row("a", 6)])
        let plan = index.orderPlan(year: 2026, remote: retry)
        XCTAssertEqual(plan.target, ["old1", "old2", "a", "partner", "b", "c"])
        XCTAssertEqual(plan.completed.count, 1)
        XCTAssertTrue(plan.conflicts.isEmpty)
    }

    func testPartnerReorderingDuringPartialImportIsNotUndoneOnRetry() throws {
        var index = linked(["old"])
        index.append(photos("a", "b", "c"), year: 2026, title: nil)
        index.prepareForUpload(album([row("old", 1)]))
        _ = index.merge(album([row("old", 1), row("b", 2), row("c", 3)]), fetched: [])
        var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
        let changed = album([row("old", 1), row("c", 2), row("b", 3), row("a", 4)])
        let plan = restored.orderPlan(year: 2026, remote: changed)
        XCTAssertEqual(plan.conflicts.count, 1)
        XCTAssertEqual(plan.target, ["old", "c", "b", "a"])
        _ = restored.merge(changed, fetched: [])
        XCTAssertEqual(restored.year(2026)?.photos.map(\.id), ["old", "c", "b", "a"])
        XCTAssertTrue(restored.sharing!.outbox.isEmpty)
    }

    func testPermanentFailureStillAllowsReorderingAvailablePhotos() {
        var index = linked(["a", "b"])
        let initial = album([row("a", 1), row("b", 2)])
        _ = index.merge(initial, fetched: [])
        index.append(photos("unreadable"), year: 2026, title: nil)
        index.move(year: 2026, from: IndexSet(integer: 1), to: 0)
        var missing = row("missing", 3)
        missing.stored = false
        let state = album([row("a", 1), row("b", 2), missing])
        let plan = index.orderPlan(year: 2026, remote: state)
        XCTAssertEqual(plan.target, ["b", "a", "missing"])
        let changed = album([row("b", 1), row("a", 2), missing])
        _ = index.merge(changed, fetched: [])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "a", "unreadable"])
        XCTAssertEqual(index.orderPlan(year: 2026, remote: changed).target, ["b", "a", "missing"])
    }

    func testNoOpMoveAndLegacyOrderDoNotPublishLocalOrder() {
        var index = linked(["a", "b"])
        index.move(year: 2026, from: IndexSet(integer: 0), to: 1)
        XCTAssertTrue(index.sharing!.outbox.isEmpty)
        index.sharing?.outbox.append(SyncOp(kind: .order, year: 2026))
        let state = album([row("b", 1), row("a", 2)])
        let plan = index.orderPlan(year: 2026, remote: state)
        XCTAssertEqual(plan.target, ["b", "a"])
        _ = index.merge(state, fetched: [])
        XCTAssertEqual(index.year(2026)?.photos.map(\.id), ["b", "a"])
        XCTAssertTrue(index.sharing!.outbox.isEmpty)
    }

    func testResolvingTitleOfflineKeepsUnregisteredCover() throws {
        for choice in ["local", "shared", "edit"] {
            var index = MemoryIndex()
            index.append(photos("x", "b"), year: 2026, title: "로컬")
            index.setCover(photoID: "x", year: 2026)
            index.link()
            let pending = album([row("b", 1)], [RemoteYear(year: 2026, title: "공유", cover: nil)])
            _ = index.merge(pending, fetched: [])
            XCTAssertEqual(index.titleConflicts.first?.sharedTitle, "공유")
            if choice == "edit" {
                index.setTitle("새 제목", year: 2026)
                index.record(.title, year: 2026)
            } else {
                index.resolveTitle(year: 2026, keepLocal: choice == "local")
            }
            var restored = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
            let retry = album([row("b", 1), row("x", 2)], [RemoteYear(year: 2026, title: "공유", cover: nil)])
            _ = restored.merge(retry, fetched: [])
            XCTAssertEqual(restored.year(2026)?.coverID, "x", choice)
            XCTAssertTrue(restored.sharing!.outbox.contains { $0.kind == .cover }, choice)
            XCTAssertTrue(restored.titleConflicts.isEmpty)
        }
    }

    func testExplicitCoverChangeDuringTitleConflictSurvivesOfflineAndPartnerCover() throws {
        for keepLocal in [true, false] {
            var index = MemoryIndex()
            index.append(photos("a", "b", "x"), year: 2026, title: "로컬")
            index.setCover(photoID: "a", year: 2026)
            index.link()
            let partial = album([row("a", 1), row("b", 2)], [RemoteYear(year: 2026, title: "공유", cover: "b")])
            _ = index.merge(partial, fetched: [])
            XCTAssertEqual(index.titleConflicts.first?.sharedTitle, "공유")
            index.setCover(photoID: "x", year: 2026)
            index.record(.cover, year: 2026)
            index.resolveTitle(year: 2026, keepLocal: keepLocal)
            var resumed = try JSONDecoder().decode(MemoryIndex.self, from: JSONEncoder().encode(index))
            let latest = album([row("a", 1), row("b", 2), row("x", 3)],
                               [RemoteYear(year: 2026, title: "공유", cover: "a")])
            _ = resumed.merge(latest, fetched: [])
            XCTAssertEqual(resumed.year(2026)?.coverID, "x")
            XCTAssertEqual(resumed.year(2026)?.title, keepLocal ? "로컬" : "공유")
            XCTAssertTrue(resumed.titleConflicts.isEmpty)
            let covers = resumed.sharing!.outbox.filter { $0.kind == .cover }
            XCTAssertEqual(covers.count, 1)
            XCTAssertNotEqual(covers.first?.fillCoverOnly, true)
            XCTAssertEqual(resumed.sharing!.outbox.contains { $0.kind == .title }, keepLocal)
        }
    }

    func testCoverWaitingDoesNotCreateFalseTitleConflictOrReplacePartnersCover() {
        var index = MemoryIndex()
        index.append(photos("x", "b"), year: 2026, title: "여름")
        index.setCover(photoID: "x", year: 2026)
        index.link()
        let partial = album([row("b", 1)], [RemoteYear(year: 2026, title: "여름", cover: nil)])
        _ = index.merge(partial, fetched: [])
        let changed = album([row("b", 1)], [RemoteYear(year: 2026, title: "새 제목", cover: nil)])
        _ = index.merge(changed, fetched: [])
        XCTAssertTrue(index.titleConflicts.isEmpty)
        XCTAssertEqual(index.year(2026)?.title, "새 제목")
        XCTAssertEqual(index.year(2026)?.coverID, "x")
        let partnerChoice = album([row("b", 1)], [RemoteYear(year: 2026, title: "새 제목", cover: "b")])
        _ = index.merge(partnerChoice, fetched: [])
        XCTAssertEqual(index.year(2026)?.coverID, "b")
        XCTAssertFalse(index.sharing!.outbox.contains { $0.kind == .cover })
    }

    func testRegistrationKeepsLongTitlePrivateUntilShortened() {
        let valid = String(repeating: "가", count: 200)
        let long = valid + "나"
        var index = MemoryIndex()
        index.append(photos("a"), year: 2026, title: long)
        index.link()
        XCTAssertEqual(index.titleForRegistration(year: 2026), "")
        let fallback = MemoryYear.defaultTitle(2026)
        let state = album([row("a", 1)], [RemoteYear(year: 2026, title: fallback, cover: nil)])
        _ = index.merge(state, fetched: [])
        XCTAssertEqual(index.year(2026)?.title, long)
        XCTAssertEqual(index.titleConflicts.first?.sharedTitle, fallback)
        index.setTitle(valid, year: 2026)
        index.record(.title, year: 2026)
        XCTAssertEqual(index.titleForRegistration(year: 2026), valid)
        XCTAssertTrue(index.titleConflicts.isEmpty)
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
