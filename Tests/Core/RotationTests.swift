import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PhotoFlipCore
#else
@testable import PhotoFlip
#endif

final class RotationTests: XCTestCase {
    func testUndoAxisFollowsCumulativeTurns() {
        for turns in 0...3 {
            let edit = RotationAdjustment(turns: turns)
            XCTAssertEqual(edit.undoVertically, turns == 1 || turns == 3)
            XCTAssertEqual(edit.adding(1), (turns + 1) % 4)
        }
    }

    func testATurnedMirroredPhotoStaysAMirrorEditThatIsNeverResumed() throws {
        let written = try RotationAdjustment.write(turns: 3, mirrored: true)
        XCTAssertEqual(FlipAdjustment.decode(identifier: written.identifier, version: written.version,
                                             data: written.data)?.mirrored, true)
        for action in [EditAction.flip, .undoFlip, .restoreOriginal, .rotate] {
            XCTAssertFalse(FlipAdjustment.canResume(identifier: written.identifier, version: written.version,
                                                    data: written.data, action: action))
        }
        XCTAssertEqual(RotationAdjustment.read(identifier: written.identifier, version: written.version,
                                               data: written.data)?.turns, 3)
    }

    func testAPlainTurnIsNotAMirrorEdit() throws {
        let written = try RotationAdjustment.write(turns: 1, mirrored: false)
        XCTAssertNil(FlipAdjustment.decode(identifier: written.identifier, version: written.version, data: written.data))
        XCTAssertEqual(RotationAdjustment.read(identifier: written.identifier, version: written.version,
                                               data: written.data)?.turns, 1)
    }

    // What the mirror button saves must not be taken for a turn.
    func testMirrorEditsAreNotResumedByTheTurn() throws {
        let data = try JSONEncoder().encode(FlipAdjustment(mirrored: true))
        for version in [FlipAdjustment.legacyVersion, FlipAdjustment.version] {
            XCTAssertNil(RotationAdjustment.read(identifier: FlipAdjustment.identifier, version: version, data: data))
        }
    }

    func testTurningSomePhotosLeavesTheOthersAlone() {
        var turns = PendingTurns.turned([:], ids: ["a", "b"])
        turns = PendingTurns.turned(turns, ids: ["b"])
        XCTAssertEqual(turns, ["a": 1, "b": 2])
        for _ in 0..<3 { turns = PendingTurns.turned(turns, ids: ["a"]) }
        XCTAssertEqual(turns, ["b": 2])
    }
}
