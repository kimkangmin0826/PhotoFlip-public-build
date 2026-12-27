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

// "full" only tells us that a JPEG of this size did not fit. The bound expires on each pull.
struct ClaimCapacity {
    private var rejectedAt = Int.max
    private(set) var sizes: [String: Int]

    init(sizes: [String: Int] = [:]) {
        self.sizes = sizes
    }

    func canPrepare(_ id: String) -> Bool {
        (sizes[id] ?? 1) < rejectedAt
    }

    mutating func canClaim(_ id: String, bytes: Int) -> Bool {
        sizes[id] = bytes
        return bytes < rejectedAt
    }

    mutating func reject(_ id: String) {
        if let bytes = sizes[id] { rejectedAt = min(rejectedAt, bytes) }
    }
}

struct PhotoOrder: Codable, Equatable {
    // A move has a server baseline. An import only owns the positions of its own photos.
    var ids: [String]
    var base: [String]? = nil
    var firstPull = true

    func applying(to current: [String]) -> [String] {
        let members = Set(ids)
        let present = Set(current)
        var ordered = ids.filter(present.contains).makeIterator()
        return current.map { members.contains($0) ? ordered.next() ?? $0 : $0 }
    }

    func conflicts(with current: [String], previous: [String]?) -> Bool {
        // A partner can reorder the registered part of an import while another file is pending.
        guard let base = base ?? previous else { return false }
        let common = Set(base).intersection(ids).intersection(current)
        let remote = current.filter(common.contains)
        return remote != base.filter(common.contains) && remote != ids.filter(common.contains)
    }
}

struct SyncOp: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case delete, title, cover, order, seed }
    var id = UUID().uuidString
    var kind: Kind
    var year: Int
    var photoID: String? = nil
    // Retain both titles until the user chooses which one to share.
    var sharedTitle: String? = nil
    var order: PhotoOrder? = nil
    // An initial cover may fill a blank, but must never replace the partner's choice.
    var fillCoverOnly: Bool? = nil
}

struct Sharing: Codable, Equatable {
    // Changes the server has not confirmed yet, oldest first.
    var outbox: [SyncOp] = []
    var sharedOrders: [Int: [String]]? = nil
    // Saved before the request. A lost reply must not turn our own write into a partner conflict.
    var pendingOrders: [Int: MemoryIndex.OrderPlan]? = nil
    // Only sizes of deferred claims are saved, never the JPEGs or a stale capacity limit.
    var deferredClaimSizes: [String: Int]? = nil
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

    func order(in year: Int) -> [String] {
        var seen = Set<String>()
        return (photos ?? []).filter { !$0.deleted && $0.year == year }
            .sorted { $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position }
            .map { MemoryIndex.key($0.id) }
            .filter { seen.insert($0).inserted }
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

    // An empty seed leaves the server title alone until a valid title is chosen.
    func titleForRegistration(year: Int) -> String {
        guard let title = self.year(year)?.title, title.unicodeScalars.count <= 200 else { return "" }
        return title
    }

    private var pendingDeletes: Set<String> {
        Set((sharing?.outbox ?? []).filter { $0.kind == .delete }.compactMap(\.photoID).map(Self.key))
    }

    private func pending(_ year: Int, _ kinds: [SyncOp.Kind]) -> Bool {
        sharing?.outbox.contains { $0.year == year && kinds.contains($0.kind) } ?? false
    }

    // Starts sharing: titles and covers chosen before are offered to the album once.
    mutating func link() {
        guard sharing == nil else { return }
        sharing = Sharing()
        for memory in visibleYears {
            record(.seed, year: memory.year)
            recordImport(memory.photos, year: memory.year)
            preserveInitialCover(year: memory.year)
        }
    }

    private mutating func preserveInitialCover(year: Int) {
        guard pending(year, [.seed]), !pending(year, [.cover]), let id = self.year(year)?.coverID else { return }
        sharing?.outbox.append(SyncOp(kind: .cover, year: year, photoID: id, fillCoverOnly: true))
    }

    mutating func recordImport(_ photos: [MemoryPhoto], year: Int) {
        guard sharing != nil, !photos.isEmpty else { return }
        let order = PhotoOrder(ids: photos.map { Self.key($0.id) })
        sharing?.outbox.append(SyncOp(kind: .order, year: year, order: order))
    }

    mutating func recordMove(year: Int, previous: [MemoryPhoto]) {
        guard let memory = self.year(year), let sharing else { return }
        let prior = sharing.outbox.first { $0.year == year && $0.order?.base != nil }?.order?.base
        let base = prior ?? sharing.sharedOrders?[year] ?? previous.map { Self.key($0.id) }
        let order = PhotoOrder(ids: memory.photos.map { Self.key($0.id) }, base: base, firstPull: false)
        self.sharing?.outbox.removeAll { $0.kind == .order && $0.year == year }
        self.sharing?.outbox.append(SyncOp(kind: .order, year: year, order: order))
    }

    // Capture existing album rows before the first claim. They never belong to an import.
    mutating func prepareForUpload(_ remote: RemoteState) {
        for memory in visibleYears {
            reconcileOrder(year: memory.year, remote: remote)
            preserveInitialCover(year: memory.year)
            let existing = Set(remote.order(in: memory.year))
            for i in sharing?.outbox.indices ?? 0..<0 where sharing?.outbox[i].year == memory.year {
                guard var change = sharing?.outbox[i].order, change.firstPull else { continue }
                change.ids.removeAll(where: existing.contains)
                change.firstPull = false
                sharing?.outbox[i].order = change
            }
        }
    }

    var titleConflicts: [SyncOp] {
        sharing?.outbox.filter { $0.sharedTitle != nil && year($0.year) != nil } ?? []
    }

    mutating func resolveTitle(year: Int, keepLocal: Bool) {
        guard let conflict = titleConflicts.first(where: { $0.year == year }),
              let shared = conflict.sharedTitle, let local = self.year(year) else { return }
        if keepLocal && local.title.unicodeScalars.count > 200 { return }
        preserveInitialCover(year: year)
        finish(conflict.id)
        if keepLocal {
            record(.title, year: year)
        } else {
            setTitle(shared, year: year)
        }
    }

    mutating func record(_ kind: SyncOp.Kind, year: Int, photoID: String? = nil) {
        if kind == .title {
            preserveInitialCover(year: year)
            sharing?.outbox.removeAll { $0.year == year && ($0.sharedTitle != nil || $0.kind == .title) }
        }
        if kind == .cover {
            sharing?.outbox.removeAll { $0.year == year && $0.kind == .cover }
        }
        if kind == .order {
            recordMove(year: year, previous: [])
            return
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
        let items: [Upload] = visibleYears.reversed().flatMap { memory in
            memory.photos.compactMap { photo in
                let row = rows[Self.key(photo.id)]
                guard row?.deleted != true, !(row?.uploaded == true && row?.stored == true) else { return nil }
                let step: Upload.Step = row == nil ? .claim : (row?.stored == true ? .confirm : .upload)
                return Upload(year: memory.year, photo: photo, step: step)
            }
        }
        guard let sizes = sharing?.deferredClaimSizes, !sizes.isEmpty else { return items }
        // Try the smallest known deferred claim first. Only the transfer queue changes.
        func priority(_ item: Upload) -> Int {
            item.step == .claim ? sizes[Self.key(item.photo.id)] ?? Int.max : 0
        }
        return items.sorted { priority($0) < priority($1) }
    }

    // A partial local list must never be sent as a replacement for the whole album.
    func canSendOrder(_ year: Int, in remote: RemoteState) -> Bool {
        let local = Set((self.year(year)?.photos ?? []).map { Self.key($0.id) })
        let rows = (remote.photos ?? []).filter { $0.year == year && !$0.deleted }
        let registered = Set(rows.map { Self.key($0.id) })
        return local.isSubset(of: registered) && rows.allSatisfy { !$0.uploaded || !$0.stored || local.contains(Self.key($0.id)) }
    }

    struct OrderPlan: Codable, Equatable {
        let expected: [String]
        var target: [String]
        var completed: [String] = []
        var conflicts: [String] = []
    }

    mutating func beginOrderWrite(year: Int, plan: OrderPlan) {
        if sharing?.pendingOrders == nil { sharing?.pendingOrders = [:] }
        sharing?.pendingOrders?[year] = plan
    }

    mutating func acknowledgeOrder(year: Int, plan: OrderPlan) {
        sharing?.pendingOrders?[year] = nil
        for id in plan.conflicts + plan.completed { finish(id) }
        if sharing?.sharedOrders == nil { sharing?.sharedOrders = [:] }
        sharing?.sharedOrders?[year] = plan.target
        // A newer move can replace the submitted operation while the RPC is suspended.
        for i in sharing?.outbox.indices ?? 0..<0 where sharing?.outbox[i].year == year {
            if sharing?.outbox[i].order?.base != nil {
                sharing?.outbox[i].order?.base = plan.target
            }
        }
    }

    mutating func reconcileOrder(year: Int, remote: RemoteState) {
        guard let sent = sharing?.pendingOrders?[year] else { return }
        let current = remote.order(in: year)
        let retained = Set(current)
        let submitted = Set(sent.target)
        // A later addition or deletion does not invalidate the relative order we sent.
        if current.filter(submitted.contains) == sent.target.filter(retained.contains) {
            acknowledgeOrder(year: year, plan: sent)
        } else {
            sharing?.pendingOrders?[year] = nil
        }
    }

    // Project each edit onto its own slots. Include unseen rows in every server write.
    func orderPlan(year: Int, remote: RemoteState) -> OrderPlan {
        let current = remote.order(in: year)
        let registered = Set(current)
        let local = Set((self.year(year)?.photos ?? []).map { Self.key($0.id) })
        var plan = OrderPlan(expected: current, target: current)
        var imports: [String] = []
        var importIDs: [String] = []
        for op in sharing?.outbox ?? [] where op.kind == .order && op.year == year {
            // Old indexes did not distinguish an import from a move. Never publish an ambiguous order.
            guard let change = op.order else {
                plan.completed.append(op.id)
                continue
            }
            if change.conflicts(with: current, previous: sharing?.sharedOrders?[year]) {
                plan.conflicts.append(op.id)
                continue
            }
            if change.base == nil {
                imports += change.ids
                importIDs.append(op.id)
                continue
            }
            plan.target = change.applying(to: plan.target)
            if change.ids.allSatisfy({ registered.contains($0) || !local.contains($0) }) {
                plan.completed.append(op.id)
            }
        }
        // Keep later batches until the oldest missing photo can return to its original slot.
        if !imports.isEmpty {
            plan.target = PhotoOrder(ids: imports).applying(to: plan.target)
        }
        if imports.allSatisfy({ registered.contains($0) || !local.contains($0) }) {
            plan.completed += importIDs
        }
        return plan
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
        for at in sharing?.outbox.indices ?? 0..<0 {
            guard var order = sharing?.outbox[at].order, order.ids.contains(oldKey) else { continue }
            // An alias is already in the album. Its position belongs to the existing row.
            order.ids.removeAll { $0 == oldKey }
            sharing?.outbox[at].order = order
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
            append([item.photo], year: item.year, title: nil, fromAlbum: true)
        }
        years.removeAll { $0.photos.isEmpty }

        for at in years.indices {
            let year = years[at].year
            preserveInitialCover(year: year)
            reconcileOrder(year: year, remote: remote)
            let plan = orderPlan(year: year, remote: remote)
            if sharing?.sharedOrders == nil { sharing?.sharedOrders = [:] }
            sharing?.sharedOrders?[year] = plan.expected
            let local = years[at].photos
            let registered = Set(plan.expected)
            let byID = Dictionary(local.map { (Self.key($0.id), $0) }) { first, _ in first }
            let localIDs = local.map { Self.key($0.id) }
            var ids = plan.expected.filter { byID[$0] != nil }
            ids += localIDs.filter { !registered.contains($0) }
            if pending(year, [.order]) && !canSendOrder(year, in: remote) {
                // Keep local slots for pending imports; other photos follow the shared order.
                let pendingIDs = Set((sharing?.outbox ?? []).filter { $0.year == year }
                    .flatMap { $0.order?.ids ?? [] })
                var other = ids.filter { !pendingIDs.contains($0) }.makeIterator()
                ids = localIDs.map { pendingIDs.contains($0) ? $0 : other.next() ?? $0 }
            }
            var imports: [String] = []
            for op in sharing?.outbox ?? [] where op.year == year && op.kind == .order && !plan.conflicts.contains(op.id) {
                guard let change = op.order else { continue }
                if change.base == nil {
                    imports += change.ids
                } else {
                    ids = change.applying(to: ids)
                }
            }
            if !imports.isEmpty { ids = PhotoOrder(ids: imports).applying(to: ids) }
            years[at].photos = ids.compactMap { byID[$0] }
            if plan.target == plan.expected {
                for id in plan.completed { finish(id) }
            }
            for id in plan.conflicts { finish(id) }
            guard let shared = remote.years?.first(where: { $0.year == year }) else { continue }
            if shared.cover != nil {
                sharing?.outbox.removeAll { $0.year == year && $0.fillCoverOnly == true }
            }
            if let seed = sharing?.outbox.firstIndex(where: { $0.year == year && $0.kind == .seed }) {
                let local = years[at].title
                if local == shared.title || local == MemoryYear.defaultTitle(year) || pending(year, [.title]) {
                    sharing?.outbox.remove(at: seed)
                } else {
                    sharing?.outbox[seed].sharedTitle = shared.title
                }
            }
            if years[at].title.unicodeScalars.count > 200,
               let edit = sharing?.outbox.firstIndex(where: { $0.year == year && $0.kind == .title }) {
                sharing?.outbox[edit].sharedTitle = shared.title
            }
            if !pending(year, [.title, .seed]) { years[at].title = shared.title }
            if !pending(year, [.cover]) {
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
