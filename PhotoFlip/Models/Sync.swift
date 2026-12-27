// The rules for merging the device's memories with the shared album. No files, no network.
import Foundation

enum SharingError: Error, Equatable {
    case offline, full, locked, notMember, keychain, failed(Int)

    var isAccessDenied: Bool {
        self == .failed(401) || self == .failed(403) || self == .notMember
    }
}

// A fresh pull and the saved index determine the next batch, even after a restart.
// Only a lost connection stops the batch. Session and index errors still propagate.
struct PhotoTransfers {
    enum Outcome: Equatable {
        case complete, unreadable, tooLarge, full, diskFull, failed, offline
    }

    private(set) var outcomes: [String: Outcome] = [:]

    @MainActor
    mutating func run<Item>(_ items: [Item], id: (Item) -> String,
                            transfer: (Item) async throws -> Outcome) async throws {
        for item in items {
            let key = MemoryIndex.key(id(item))
            guard outcomes[key] == nil else { continue }
            do {
                outcomes[key] = try await transfer(item)
            } catch SharingError.failed(let status) where status != 401 && status != 403 {
                outcomes[key] = .failed
            } catch SharingError.full {
                outcomes[key] = .full
            } catch SharingError.offline {
                outcomes[key] = .offline
                break
            }
        }
    }

    var interrupted: Bool { outcomes.values.contains(.offline) }
    var failures: Int { outcomes.values.filter { $0 != .complete }.count }
}

struct SyncOp: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case delete, title, cover, order, seed }
    var id = UUID().uuidString
    var kind: Kind
    var year: Int
    var photoID: String? = nil
    // Retain both titles until the user chooses which one to share.
    var sharedTitle: String? = nil
}

struct Sharing: Codable, Equatable {
    // Changes the server has not confirmed yet, oldest first.
    var outbox: [SyncOp] = []
}

struct RemotePhoto: Codable, Equatable {
    var id: String
    var year: Int
    var position: Double
    var registered: Double
    var uploaded: Bool
    var deleted: Bool
    // The bucket still holds the file.
    var stored: Bool
}

struct RemoteYear: Codable, Equatable {
    var year: Int
    var title: String
    var cover: String?
}

struct RemoteState: Codable, Equatable {
    var status: String
    var couple: String? = nil
    var partner: Bool? = nil
    var years: [RemoteYear]? = nil
    var photos: [RemotePhoto]? = nil

    var missingFileIDs: Set<String> {
        Set((photos ?? []).filter { !$0.deleted && $0.uploaded && !$0.stored }.map { MemoryIndex.key($0.id) })
    }

    // Pull is the retry queue. A successful delete disappears from it when stored becomes false.
    @MainActor
    func cleanDeletedFiles(_ remove: ([String]) async throws -> Void) async throws -> Bool {
        let ids = Set((photos ?? []).filter { $0.deleted && $0.stored }.map { MemoryIndex.key($0.id) })
        guard !ids.isEmpty else { return true }
        do {
            try await remove(ids.sorted())
            return true
        } catch SharingError.failed(let status) where (500...599).contains(status) {
            return false
        }
    }
}

extension MemoryIndex {
    // The device writes UUIDs in capitals and the database answers in small letters.
    static func key(_ id: String) -> String { id.lowercased() }

    var photoKeys: Set<String> { Set(years.flatMap(\.photos).map { Self.key($0.id) }) }

    private var pendingDeletes: Set<String> {
        Set((sharing?.outbox ?? []).filter { $0.kind == .delete }.compactMap(\.photoID).map(Self.key))
    }

    private func pending(_ year: Int, _ kinds: [SyncOp.Kind]) -> Bool {
        sharing?.outbox.contains { $0.year == year && kinds.contains($0.kind) } ?? false
    }

    // Starts sharing: titles and covers chosen before are offered to the album once.
    mutating func link() {
        guard sharing == nil else { return }
        sharing = Sharing(outbox: visibleYears.flatMap {
            [SyncOp(kind: .seed, year: $0.year), SyncOp(kind: .order, year: $0.year)]
        })
    }

    var titleConflicts: [SyncOp] {
        sharing?.outbox.filter { $0.sharedTitle != nil && year($0.year) != nil } ?? []
    }

    mutating func resolveTitle(year: Int, keepLocal: Bool) {
        guard let conflict = titleConflicts.first(where: { $0.year == year }),
              let shared = conflict.sharedTitle, let local = self.year(year) else { return }
        if keepLocal && local.title.unicodeScalars.count > 200 { return }
        finish(conflict.id)
        if keepLocal {
            record(.title, year: year)
        } else {
            setTitle(shared, year: year)
        }
    }

    mutating func record(_ kind: SyncOp.Kind, year: Int, photoID: String? = nil) {
        if kind == .title {
            sharing?.outbox.removeAll { $0.year == year && ($0.sharedTitle != nil || $0.kind == .title) }
        }
        sharing?.outbox.append(SyncOp(kind: kind, year: year, photoID: photoID))
    }

    mutating func finish(_ opID: String) {
        sharing?.outbox.removeAll { $0.id == opID }
    }

    struct Upload {
        let year: Int
        let photo: MemoryPhoto
        enum Step { case claim, upload, confirm }
        let step: Step
    }

    // A registered row needs only its missing file or confirmation, never another claim.
    func uploads(_ remote: RemoteState) -> [Upload] {
        let rows = Dictionary((remote.photos ?? []).map { (Self.key($0.id), $0) }) { first, _ in first }
        return visibleYears.reversed().flatMap { memory in
            memory.photos.compactMap { photo in
                let row = rows[Self.key(photo.id)]
                guard row?.deleted != true, !(row?.uploaded == true && row?.stored == true) else { return nil }
                let step: Upload.Step = row == nil ? .claim : (row?.stored == true ? .confirm : .upload)
                return Upload(year: memory.year, photo: photo, step: step)
            }
        }
    }

    // Sending a partial order would move the missing photos to the end on the server.
    func canSendOrder(_ year: Int, in remote: RemoteState) -> Bool {
        let local = Set((self.year(year)?.photos ?? []).map { Self.key($0.id) })
        let rows = (remote.photos ?? []).filter { $0.year == year && !$0.deleted }
        let registered = Set(rows.map { Self.key($0.id) })
        return local.isSubset(of: registered) && rows.allSatisfy { !$0.uploaded || local.contains(Self.key($0.id)) }
    }

    func downloads(_ remote: RemoteState) -> [RemotePhoto] {
        var seen = photoKeys.union(pendingDeletes)
        return (remote.photos ?? []).filter {
            !$0.deleted && $0.uploaded && $0.stored && seen.insert(Self.key($0.id)).inserted
        }
    }

    // The album already had this picture as `new`. Every reference moves at once.
    // Returns the entries that dropped out, so that their files can be kept for a while.
    @discardableResult
    mutating func adopt(_ old: String, as new: String, year: Int) -> [MemoryPhoto] {
        let oldKey = Self.key(old), newKey = Self.key(new)
        guard oldKey != newKey else { return [] }
        var claimed = false
        var dropped: [MemoryPhoto] = []
        for at in years.indices {
            guard let position = years[at].photos.firstIndex(where: { Self.key($0.id) == oldKey }) else { continue }
            if years[at].coverID.map(Self.key) == oldKey { years[at].coverID = new }
            years[at].photos[position].id = new
            claimed = true
            // The entry being claimed holds the original file; an entry already under the album id
            // may be only the smaller downloaded copy, so that one goes.
            let kept = years[at].photos[position].file
            dropped += years[at].photos.filter { Self.key($0.id) == newKey && $0.file != kept }
            years[at].photos.removeAll { Self.key($0.id) == newKey && $0.file != kept }
        }
        for at in sharing?.outbox.indices ?? 0..<0 where sharing?.outbox[at].photoID.map(Self.key) == oldKey {
            sharing?.outbox[at].photoID = new
        }
        // Removed by the user while it was being claimed: the same picture goes under the album id too.
        if !claimed && !pendingDeletes.contains(newKey) { record(.delete, year: year, photoID: new) }
        if pendingDeletes.contains(newKey) {
            for at in years.indices {
                dropped += years[at].photos.filter { Self.key($0.id) == newKey }
                years[at].photos.removeAll { Self.key($0.id) == newKey }
            }
            years.removeAll { $0.photos.isEmpty }
        }
        return dropped
    }

    // Applies the album to the device and returns the photos the other side deleted.
    // A photo goes only on an explicit deletion mark, never because the album does not list it.
    mutating func merge(_ remote: RemoteState, fetched: [(year: Int, photo: MemoryPhoto)]) -> [MemoryPhoto] {
        let rows = Dictionary((remote.photos ?? []).map { (Self.key($0.id), $0) }) { first, _ in first }
        var removed: [MemoryPhoto] = []
        for at in years.indices {
            removed += years[at].photos.filter { rows[Self.key($0.id)]?.deleted == true }
            years[at].photos.removeAll { rows[Self.key($0.id)]?.deleted == true }
        }

        let skip = pendingDeletes
        for item in fetched where !skip.contains(Self.key(item.photo.id)) && !photoKeys.contains(Self.key(item.photo.id)) {
            append([item.photo], year: item.year, title: nil)
        }
        years.removeAll { $0.photos.isEmpty }

        for at in years.indices {
            let year = years[at].year
            let hasUnregistered = years[at].photos.contains { rows[Self.key($0.id)] == nil }
            if !hasUnregistered && !pending(year, [.order]) {
                // Listed photos follow the album; photos it has not seen stay behind them.
                years[at].photos = years[at].photos.enumerated().sorted { left, right in
                    let a = rows[Self.key(left.element.id)]?.position ?? .infinity
                    let b = rows[Self.key(right.element.id)]?.position ?? .infinity
                    return a == b ? left.offset < right.offset : a < b
                }.map(\.element)
            }
            guard let shared = remote.years?.first(where: { $0.year == year }) else { continue }
            let cover = years[at].coverID
            let waitingForCover = cover.map { rows[Self.key($0)] == nil } ?? false
            if let seed = sharing?.outbox.firstIndex(where: { $0.year == year && $0.kind == .seed }) {
                let local = years[at].title
                if local == shared.title || local == MemoryYear.defaultTitle(year) || pending(year, [.title]) {
                    if !waitingForCover || shared.cover != nil {
                        sharing?.outbox.remove(at: seed)
                    }
                } else {
                    sharing?.outbox[seed].sharedTitle = shared.title
                }
            }
            if years[at].title.unicodeScalars.count > 200,
               let edit = sharing?.outbox.firstIndex(where: { $0.year == year && $0.kind == .title }) {
                sharing?.outbox[edit].sharedTitle = shared.title
            }
            if !pending(year, [.title, .seed]) { years[at].title = shared.title }
            if !pending(year, [.cover]) && !waitingForCover {
                if let id = shared.cover {
                    // Keep the current cover while its replacement is still downloading.
                    if let photo = years[at].photos.first(where: { Self.key($0.id) == Self.key(id) }) {
                        years[at].coverID = photo.id
                    }
                } else {
                    years[at].coverID = nil
                }
            }
        }
        return removed
    }
}
