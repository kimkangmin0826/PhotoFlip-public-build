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

}
