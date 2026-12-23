import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PhotoFlipCore
#else
@testable import PhotoFlip
#endif

final class BatchTests: XCTestCase {
    func testSizesAndBoundedBatches() async {
        for total in [1, 10, 100, 1000] {
            let ids = (0..<total).map(String.init)
            var commits: [[String]] = []
            var processed = 0
            let report = await BatchProcessor.run(ids: ids, batchSize: 4, prepare: { .ready($0) },
                commit: { items in
                    commits.append(items.map(\.0))
                    return Dictionary(uniqueKeysWithValues: items.map { ($0.0, .success) })
                }, failure: { _ in "오류" }, progress: { count, expected in
                    XCTAssertEqual(expected, total)
                    XCTAssertGreaterThanOrEqual(count, processed)
                    processed = count
                })
            XCTAssertEqual(commits.flatMap { $0 }, ids)
            XCTAssertTrue(commits.allSatisfy { (1...4).contains($0.count) })
            XCTAssertEqual(report.count(.success), total)
            XCTAssertEqual(processed, total)
        }
    }

    func testOnlyAFullySuccessfulBatchCounts() {
        func report(_ outcomes: [BatchOutcome]) -> BatchReport {
            BatchReport(entries: outcomes.enumerated().map { BatchEntry(id: String($0.offset), outcome: $0.element) })
        }
        XCTAssertTrue(report([.success, .success]).allSucceeded)
        XCTAssertFalse(report([]).allSucceeded)
        for other in [BatchOutcome.failed("x"), .skipped("y"), .cancelled] {
            XCTAssertFalse(report([.success, other]).allSucceeded)
        }
    }

    func testDeduplicationAndPartialFailures() async {
        struct FixtureError: Error {}
        let report = await BatchProcessor.run(
            ids: ["a", "a", "b", "c", "d", "e"], batchSize: 4,
            prepare: { id -> Preparation<String> in
                if id == "b" { return .skip("지원 안 함") }
                if id == "c" { throw FixtureError() }
                return .ready(id)
            }, commit: { items in
                Dictionary(uniqueKeysWithValues: items.map { ($0.0, $0.0 == "d" ? .failed("저장 실패") : .success) })
            }, failure: { _ in "읽기 실패" }, progress: { _, _ in })
        XCTAssertEqual(report.entries.map(\.id), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(report.count(.success), 2)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.failures, 2)
        XCTAssertEqual(report.issues.count, 3)
    }

    func testCancellationKeepsSubmittedResultsAndDiscardsUnsubmittedBatch() async {
        let task = Task {
            await BatchProcessor.run(ids: ["a", "b", "c", "d", "e"], batchSize: 2,
                prepare: { id -> Preparation<String> in
                    if id == "d" {
                        withUnsafeCurrentTask { $0?.cancel() }
                        try Task.checkCancellation()
                    }
                    return .ready(id)
                }, commit: { items in
                    XCTAssertEqual(items.map(\.0), ["a", "b"])
                    return ["a": .success, "b": .success]
                }, failure: { _ in "오류" }, progress: { _, _ in })
        }
        let report = await task.value
        XCTAssertEqual(report.count(.success), 2)
        XCTAssertEqual(report.count(.cancelled), 3)
    }

    func testCancellationDuringCommitWaitsForItsOutcome() async {
        let task = Task {
            await BatchProcessor.run(ids: ["a", "b", "c"], batchSize: 2, prepare: { .ready($0) },
                commit: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return ["a": .success, "b": .failed("저장 실패")]
                }, failure: { _ in "오류" }, progress: { _, _ in })
        }
        let report = await task.value
        XCTAssertEqual(report.entries.map(\.outcome), [.success, .failed("저장 실패"), .cancelled])
    }

    func testCancellationErrorStopsEvenWithoutTaskFlag() async {
        let report = await BatchProcessor.run(
            ids: ["a", "b", "c", "d"], batchSize: 2,
            prepare: { id -> Preparation<String> in
                if id == "b" { throw CancellationError() }
                return .ready(id)
            }, commit: { _ in
                XCTFail("취소된 작업은 제출할 수 없습니다.")
                return [:]
            }, failure: { _ in "오류" }, progress: { _, _ in })
        XCTAssertEqual(report.count(.cancelled), 4)
    }

    func testVersionedFlipAdjustment() throws {
        let original = FlipAdjustment(mirrored: true)
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(FlipAdjustment.decode(identifier: FlipAdjustment.identifier, version: "1", data: data), original)
        XCTAssertNil(FlipAdjustment.decode(identifier: FlipAdjustment.identifier, version: "3", data: data))
        XCTAssertNil(FlipAdjustment.decode(identifier: "other", version: "1", data: data))
        XCTAssertNil(FlipAdjustment.decode(identifier: FlipAdjustment.identifier, version: "1", data: Data()))
        let unsupported = Data(#"{"transform":"vertical","mirrored":true}"#.utf8)
        XCTAssertNil(FlipAdjustment.decode(identifier: FlipAdjustment.identifier, version: "1", data: unsupported))
    }
    func testResumingOnlyKnownStableBasesInTheRequestedDirection() throws {
        let id = FlipAdjustment.identifier
        let flipped = try JSONEncoder().encode(FlipAdjustment(mirrored: true))
        let unflipped = try JSONEncoder().encode(FlipAdjustment(mirrored: false))

        XCTAssertTrue(FlipAdjustment.canResume(identifier: id, version: "2", data: flipped, action: .undoFlip))
        XCTAssertTrue(FlipAdjustment.canResume(identifier: id, version: "2", data: unflipped, action: .flip))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: id, version: "2", data: flipped, action: .flip))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: id, version: "2", data: unflipped, action: .undoFlip))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: id, version: "2", data: flipped, action: .restoreOriginal))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: id, version: "1", data: flipped, action: .undoFlip))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: "foreign", version: "2", data: flipped, action: .undoFlip))
        XCTAssertFalse(FlipAdjustment.canResume(identifier: id, version: "2", data: Data(), action: .undoFlip))
    }


    func testDragSelectsAndShrinksWhenReversed() {
        let ids = ["a", "b", "c", "d", "e"]
        let drag = DragSelection(base: ["e"], anchor: 1, selects: true)
        XCTAssertEqual(drag.order(to: 3, ids: ids), ["e", "b", "c", "d"])
        XCTAssertEqual(drag.order(to: 2, ids: ids), ["e", "b", "c"])
        XCTAssertEqual(drag.order(to: 0, ids: ids), ["e", "b", "a"])
        XCTAssertEqual(drag.order(to: 4, ids: ids), ["e", "b", "c", "d"])
    }

    func testDragDeselectsOnlyTheCurrentRange() {
        let ids = ["a", "b", "c", "d"]
        let drag = DragSelection(base: ids, anchor: 1, selects: false)
        XCTAssertEqual(drag.order(to: 2, ids: ids), ["a", "d"])
        XCTAssertEqual(drag.order(to: 1, ids: ids), ["a", "c", "d"])
    }

    func testDragAcrossThousandPhotos() {
        let ids = (0..<1000).map(String.init)
        let drag = DragSelection(base: [], anchor: 0, selects: true)
        let start = Date()
        for index in stride(from: 0, to: 1000, by: 7) {
            XCTAssertEqual(drag.order(to: index, ids: ids).count, index + 1)
        }
        XCTAssertEqual(drag.order(to: 999, ids: ids), ids)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testGridHitInGapsHeadersAndMargins() {
        // Two rows of two tiles, then a header gap and one tile in the next group.
        let frames = [(0, 8, 0), (1, 112, 0), (2, 8, 104), (3, 112, 104), (4, 8, 250)].map {
            (index: $0.0, frame: CGRect(x: $0.1, y: $0.2, width: 100, height: 100))
        }
        func hit(_ x: Double, _ y: Double) -> Int? { GridHit.index(at: CGPoint(x: x, y: y), in: frames) }
        XCTAssertEqual(hit(50, 50), 0)
        XCTAssertEqual(hit(110, 50), 0)
        XCTAssertEqual(hit(200, 102), 1)
        XCTAssertEqual(hit(2, 150), 2)
        XCTAssertEqual(hit(150, 230), 3)
        XCTAssertEqual(hit(300, 300), 4)
        XCTAssertEqual(hit(50, -20), 0)
        XCTAssertNil(GridHit.index(at: .zero, in: []))
    }

    func testViewerOrderIsOldestFirstAndSurvivesDeletion() {
        XCTAssertEqual(ViewerOrder.chronological(["new", "old"], newestFirst: true), ["old", "new"])
        XCTAssertEqual(ViewerOrder.chronological(["old", "new"], newestFirst: false), ["old", "new"])
        XCTAssertEqual(ViewerOrder.index(afterRemoving: 1, remaining: 3), 1)
        XCTAssertEqual(ViewerOrder.index(afterRemoving: 3, remaining: 3), 2)
        XCTAssertNil(ViewerOrder.index(afterRemoving: 0, remaining: 0))
    }
}
