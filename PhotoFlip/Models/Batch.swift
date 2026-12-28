import Foundation

enum EditAction: Sendable {
    case flip, undoFlip, restoreOriginal
    // Saves the turns previewed on screen; handled by PhotoRotationService, apart from the mirror.
    case rotate

    var title: String {
        switch self {
        case .flip: "좌우반전"
        case .undoFlip: "좌우반전 되돌리기"
        case .restoreOriginal: "최초 원본으로 복원"
        case .rotate: "회전"
        }
    }
}

// The two editing modes. Only one is on at a time; nil is viewing.
enum EditMode: Sendable { case rotate, flip }

struct FlipAdjustment: Codable, Equatable {
    static let identifier = "com.photoflip.princess.horizontal-mirror"
    static let version = "2"
    static let legacyVersion = "1"
    let transform: String
    let mirrored: Bool

    init(mirrored: Bool) {
        transform = "horizontal-in-display-space"
        self.mirrored = mirrored
    }

    static func decode(identifier: String, version: String, data: Data) -> Self? {
        guard identifier == Self.identifier, [legacyVersion, Self.version].contains(version),
              let edit = try? JSONDecoder().decode(Self.self, from: data),
              edit.transform == "horizontal-in-display-space" else { return nil }
        return edit
    }

    // Version 2 describes the visible transform relative to the Photos editing base.
    // Version 1 toggled whatever was visible, so a false v1 edit can have a mirrored base.
    static func canResume(identifier: String, version: String, data: Data, action: EditAction) -> Bool {
        guard version == Self.version, let edit = decode(identifier: identifier, version: version, data: data) else {
            return false
        }
        switch action {
        case .flip: return !edit.mirrored
        case .undoFlip: return edit.mirrored
        case .restoreOriginal, .rotate: return false
        }
    }

}

enum BatchOutcome: Equatable, Sendable {
    case success, failed(String), skipped(String), cancelled
}

struct BatchEntry: Equatable, Sendable {
    let id: String
    let outcome: BatchOutcome
}

struct BatchReport: Sendable {
    let entries: [BatchEntry]

    func count(_ outcome: BatchOutcome) -> Int {
        entries.filter { $0.outcome == outcome }.count
    }

    var issues: [(reason: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in entries {
            switch entry.outcome {
            case .failed(let reason), .skipped(let reason): counts[reason, default: 0] += 1
            case .success, .cancelled: break
            }
        }
        return counts.map { (reason: $0.key, count: $0.value) }.sorted { $0.reason < $1.reason }
    }

    var failures: Int {
        entries.filter { if case .failed = $0.outcome { true } else { false } }.count
    }

    var allSucceeded: Bool { !entries.isEmpty && entries.allSatisfy { $0.outcome == .success } }

    var skipped: Int {
        entries.filter { if case .skipped = $0.outcome { true } else { false } }.count
    }
}

// What a turn leaves behind. A mirrored photo stays readable as a version 1 mirror edit, which is never
// resumed: the mirror button works on the picture as shown, and 1.2.2 still refuses to mirror it twice.
// Undoing that mirror after a turn needs this version (PhotoEditingService.prepare).
struct RotationAdjustment: Codable, Equatable {
    static let identifier = "com.photoflip.princess.rotation"
    static let version = "1"
    // Clockwise quarter turns from the editing base.
    let turns: Int

    // A quarter turn moves the original horizontal mirror to the vertical axis.
    var undoVertically: Bool { turns % 2 == 1 }

    func adding(_ additional: Int) -> Int { (turns + additional) % 4 }

    static func read(identifier: String, version: String, data: Data) -> Self? {
        let mirrorEdit = identifier == FlipAdjustment.identifier && version == FlipAdjustment.legacyVersion
        guard mirrorEdit || identifier == Self.identifier && version == Self.version,
              let saved = try? JSONDecoder().decode(Self.self, from: data), (0...3).contains(saved.turns) else { return nil }
        return saved
    }

    static func write(turns: Int, mirrored: Bool) throws -> (identifier: String, version: String, data: Data) {
        guard mirrored else {
            return (identifier, version, try JSONEncoder().encode(Self(turns: turns)))
        }
        struct Both: Encodable { let transform: String; let mirrored: Bool; let turns: Int }
        let flip = FlipAdjustment(mirrored: true)
        return (FlipAdjustment.identifier, FlipAdjustment.legacyVersion,
                try JSONEncoder().encode(Both(transform: flip.transform, mirrored: true, turns: turns)))
    }
}

// Unsaved quarter turns, kept per photo: turning some never touches the others.
enum PendingTurns {
    static func turned(_ turns: [String: Int], ids: some Sequence<String>) -> [String: Int] {
        var next = turns
        for id in ids {
            let value = ((next[id] ?? 0) + 1) % 4
            next[id] = value == 0 ? nil : value
        }
        return next
    }
}

// One drag is always recomputed from the selection at its start, so reversing shrinks the range.
struct DragSelection {
    let base: [String]
    let anchor: Int
    let selects: Bool

    func order(to current: Int, ids: [String]) -> [String] {
        let range = ids[min(anchor, current)...max(anchor, current)]
        guard selects else {
            let removed = Set(range)
            return base.filter { !removed.contains($0) }
        }
        var seen = Set(base)
        let added = current < anchor ? Array(range.reversed()) : Array(range)
        return base + added.filter { seen.insert($0).inserted }
    }
}

enum ViewerOrder {
    // The grid may be newest first; the viewer is always oldest first.
    static func chronological(_ ids: [String], newestFirst: Bool) -> [String] {
        newestFirst ? ids.reversed() : ids
    }

    // After a deletion the next newer photo takes its place, or the previous one at the end.
    static func index(afterRemoving removed: Int, remaining: Int) -> Int? {
        remaining > 0 ? min(removed, remaining - 1) : nil
    }
}

enum DeleteNotice {
    static func title(_ count: Int) -> String { "사진 \(count)장을 삭제할까요?" }
    static let message = "‘최근 삭제된 항목’으로 옮겨져요. iCloud 사진을 사용하면 동기화된 다른 기기에서도 삭제돼요."
}

enum GridHit {
    // Maps any point (tile, gap, date header, margin) to the item reached in reading order.
    static func index(at point: CGPoint, in frames: [(index: Int, frame: CGRect)]) -> Int? {
        let row = frames.filter { $0.frame.minY <= point.y && point.y <= $0.frame.maxY }
        if !row.isEmpty {
            return row.filter { $0.frame.minX <= point.x }.map(\.index).max() ?? row.map(\.index).min()
        }
        return frames.filter { $0.frame.maxY < point.y }.map(\.index).max() ?? frames.map(\.index).min()
    }
}

enum Preparation<Value> {
    case ready(Value), skip(String)
}

enum BatchProcessor {
    // Preparation is serial. Only these many rendered outputs can be staged at once.
    static func run<Value>(
        ids: [String],
        batchSize: Int,
        prepare: (String) async throws -> Preparation<Value>,
        commit: ([(String, Value)]) async -> [String: BatchOutcome],
        failure: (Error) -> String,
        progress: (Int, Int) async -> Void
    ) async -> BatchReport {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        let limit = max(1, batchSize)
        var results: [String: BatchOutcome] = [:]

        batches: for start in stride(from: 0, to: unique.count, by: limit) {
            if Task.isCancelled { break }
            var staged: [(String, Value)] = []
            for id in unique[start..<min(start + limit, unique.count)] {
                if Task.isCancelled { break }
                do {
                    switch try await prepare(id) {
                    case .ready(let value): staged.append((id, value))
                    case .skip(let reason): results[id] = .skipped(reason)
                    }
                } catch is CancellationError {
                    results[id] = .cancelled
                    break batches
                } catch {
                    results[id] = .failed(failure(error))
                }
                await progress(results.count, unique.count)
            }
            if Task.isCancelled { break }
            if !staged.isEmpty {
                let committed = await commit(staged)
                for (id, _) in staged {
                    results[id] = committed[id] ?? .failed("사진 보관함 변경 결과를 확인할 수 없습니다.")
                }
                await progress(results.count, unique.count)
            }
        }
        return BatchReport(entries: unique.map { BatchEntry(id: $0, outcome: results[$0] ?? .cancelled) })
    }
}
