import Photos
import PhotosUI
import SwiftUI
import UIKit

struct PhotoDay: Identifiable {
    let day: Date?
    var id: Date? { day }
    var assets: [PHAsset]
}

enum DeleteResult {
    case deleted, cancelled, failed(String)
}

@MainActor
final class PhotoLibraryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var days: [PhotoDay] = []
    @Published private(set) var albums: [PHAssetCollection] = []
    @Published private(set) var selected: Set<String> = []
    // Never persisted: every launch starts in viewing mode.
    @Published private(set) var mode: EditMode?
    // Previewed only; the library changes when they are saved.
    @Published private(set) var turns: [String: Int] = [:]
    @Published private(set) var revision = 0
    @Published private(set) var gridVersion = 0
    @Published private(set) var working = false
    @Published private(set) var cancelling = false
    @Published private(set) var processed = 0
    @Published private(set) var total = 0
    @Published private(set) var download: Double?
    @Published var report: BatchReport?
    @Published private(set) var deleting = false

    let images = PHCachingImageManager()
    private(set) var albumID: String?
    private(set) var newestFirst = true
    private var orderedIDs: [String] = []
    private var drag: DragSelection?
    private var lastRun: (action: EditAction, quality: Double)?
    private var selectedOrder: [String] = []
    private var work: Task<BatchReport, Never>?
    private var refreshTask: Task<Void, Never>?
    private var activeDownload: UUID?
    private var badgeRequests = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    var hasAccess: Bool { access == .authorized || access == .limited }
    var albumTitle: String { albums.first(where: { $0.localIdentifier == albumID })?.localizedTitle ?? "모든 사진" }

    func authorize() async {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        refresh()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.scheduleRefresh() }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func refresh() {
        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if working && hasAccess { return }
        if !hasAccess {
            cancel()
            albums = []
            selected = []
            selectedOrder = []
            turns = [:]
            mode = nil
            days = []
            orderedIDs = []
            drag = nil
            gridVersion += 1
        } else {
            let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            var list: [PHAssetCollection] = []
            collections.enumerateObjects { album, _, _ in list.append(album) }
            albums = list.sorted {
                ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "") == .orderedAscending
            }
            if !albums.contains(where: { $0.localIdentifier == albumID }) { albumID = nil }
            if !selected.isEmpty {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(selected), options: nil)
                var retained = Set<String>()
                fetch.enumerateObjects { asset, _, _ in retained.insert(asset.localIdentifier) }
                selected = retained
                selectedOrder.removeAll { !retained.contains($0) }
            }
            if !turns.isEmpty {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(turns.keys), options: nil)
                var found = Set<String>()
                fetch.enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) }
                turns = turns.filter { found.contains($0.key) }
            }
            loadGrid()
        }
        images.stopCachingImagesForAllAssets()
        revision += 1
    }

    func setAlbum(_ id: String?) {
        albumID = id
        loadGrid()
    }

    func setSort(newest: Bool) {
        newestFirst = newest
        loadGrid()
    }

    private func loadGrid() {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: !newestFirst)]
        let album = albums.first { $0.localIdentifier == albumID }
        let result = album.map { PHAsset.fetchAssets(in: $0, options: options) } ?? PHAsset.fetchAssets(with: options)
        let calendar = Calendar.current
        var groups: [PhotoDay] = []
        var ids: [String] = []
        result.enumerateObjects { asset, _, _ in
            let day = asset.creationDate.map { calendar.startOfDay(for: $0) }
            if let last = groups.indices.last, groups[last].day == day {
                groups[last].assets.append(asset)
            } else {
                groups.append(PhotoDay(day: day, assets: [asset]))
            }
            ids.append(asset.localIdentifier)
        }
        days = groups
        orderedIDs = ids
        drag = nil
        gridVersion += 1
    }

    var viewerIDs: [String] { ViewerOrder.chronological(orderedIDs, newestFirst: newestFirst) }

    // The only path that deletes. Photos asks the user again and keeps deleted items recoverable.
    func delete(_ ids: [String]) async -> DeleteResult {
        guard !working, !deleting, hasAccess, !ids.isEmpty else { return .cancelled }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var targets: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in
            if asset.canPerform(.delete) { targets.append(asset) }
        }
        guard targets.count == ids.count else {
            return .failed("삭제 권한이 없거나 이미 없는 사진이 있어 아무것도 삭제하지 않았어요.")
        }
        deleting = true
        defer { deleting = false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(targets as NSArray)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return .cancelled
        } catch {
            return .failed("사진 보관함에서 삭제하지 못했어요. 선택은 그대로예요.")
        }
        setSelected(ids, to: false)
        refresh()
        return .deleted
    }

    func setSelected(_ ids: some Sequence<String>, to value: Bool) {
        var updated = selected
        if value {
            for id in ids where updated.insert(id).inserted { selectedOrder.append(id) }
        } else {
            updated.subtract(ids)
            selectedOrder.removeAll { !updated.contains($0) }
        }
        if updated != selected { selected = updated }
    }

    func rotateSelected() { turns = PendingTurns.turned(turns, ids: selected) }
    func clearTurns() { turns = [:] }

    func toggle(_ id: String) { setSelected([id], to: !selected.contains(id)) }
    func clearSelection() { selected = []; selectedOrder = [] }
    // A mode button only switches its own mode; the other one has to be switched off first.
    // Leaving drops the selection and the unsaved turns, so the next time starts from nothing.
    func toggleMode(_ tapped: EditMode) {
        guard mode == nil || mode == tapped else { return }
        if mode == nil {
            mode = tapped
        } else {
            mode = nil
            clearSelection()
            clearTurns()
        }
    }

    // After a result: turns still waiting keep the mode, so that reading it never drops them.
    func endSelectionMode() {
        if turns.isEmpty { mode = nil }
        clearSelection()
    }

    // Indexes are positions in the visible grid, counted across date groups.
    func beginDrag(at index: Int) {
        guard orderedIDs.indices.contains(index) else { return }
        drag = DragSelection(base: selectedOrder, anchor: index, selects: !selected.contains(orderedIDs[index]))
        updateDrag(to: index)
    }

    func updateDrag(to index: Int) {
        guard let drag, orderedIDs.indices.contains(index) else { return }
        let order = drag.order(to: index, ids: orderedIDs)
        guard order != selectedOrder else { return }
        selectedOrder = order
        selected = Set(order)
    }

    func endDrag() { drag = nil }

    func selectedAssets() -> [PHAsset] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: selectedOrder, options: nil)
        var byID: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        return selectedOrder.compactMap { byID[$0] }
    }

    func badge(for asset: PHAsset) async -> Bool {
        guard PHAssetResource.assetResources(for: asset).contains(where: { $0.type == .adjustmentData }) else {
            return false
        }
        while badgeRequests >= 2 {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        guard !Task.isCancelled else { return false }
        badgeRequests += 1
        defer { badgeRequests -= 1 }
        let input = try? await PhotoRequests.input(for: asset, network: false, canHandle: { PhotoEditingService.adjustment($0) != nil })
        return PhotoEditingService.adjustment(input?.adjustmentData)?.mirrored == true
    }

    func manageLimitedAccess() {
        guard access == .limited,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              var controller = scene.windows.first(where: \.isKeyWindow)?.rootViewController else { return }
        while let presented = controller.presentedViewController { controller = presented }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var retryableIDs: [String] {
        report?.entries.compactMap { entry in
            switch entry.outcome {
            case .failed, .skipped: entry.id
            case .success, .cancelled: nil
            }
        } ?? []
    }

    func retry(includeLive: Bool, includePNG: Bool) {
        guard let lastRun else { return }
        run(action: lastRun.action, ids: retryableIDs, quality: lastRun.quality, includeLive: includeLive, includePNG: includePNG)
    }

    func run(action: EditAction, ids: [String], quality: Double, includeLive: Bool, includePNG: Bool = false) {
        guard !working, !deleting, hasAccess, !ids.isEmpty else { return }
        lastRun = (action, quality)
        working = true
        cancelling = false
        total = ids.count
        processed = 0
        report = nil
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "PhotoFlip edit") { [weak self] in
            Task { @MainActor in
                self?.cancel()
                self?.endBackgroundTask()
            }
        }

        let pending = turns
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let renderer = ImageTransformService()
            return await BatchProcessor.run(
                ids: ids, batchSize: 4,
                prepare: { id in
                    let token = UUID()
                    await self?.beginInput(token)
                    defer { Task { @MainActor [weak self] in self?.endInput(token) } }
                    if action == .rotate {
                        return try await PhotoRotationService.prepare(
                            id: id, turns: pending[id] ?? 0, quality: quality, renderer: renderer,
                            includeLive: includeLive, includePNG: includePNG
                        ) { [weak self] fraction in
                            Task { @MainActor in self?.updateDownload(fraction, token: token) }
                        }
                    }
                    return try await PhotoEditingService.prepare(
                        id: id, action: action, quality: quality, renderer: renderer, includeLive: includeLive, includePNG: includePNG
                    ) { [weak self] fraction in
                        Task { @MainActor in self?.updateDownload(fraction, token: token) }
                    }
                },
                commit: { await PhotoEditingService.commit($0) },
                failure: { $0.localizedDescription },
                progress: { count, _ in await self?.updateProcessed(count) }
            )
        }
        work = task
        Task {
            let result = await task.value
            let cancelled = cancelling
            work = nil
            working = false
            cancelling = false
            activeDownload = nil
            download = nil
            endBackgroundTask()
            setSelected(result.entries.lazy.filter { $0.outcome == .success }.map(\.id), to: false)
            if action == .rotate || action == .restoreOriginal {
                for entry in result.entries where entry.outcome == .success { turns[entry.id] = nil }
            }
            if (action == .flip || action == .rotate) && !cancelled && result.allSucceeded && selected.isEmpty {
                endSelectionMode()
            }
            refresh()
            report = result
        }
    }

    private func beginInput(_ token: UUID) {
        activeDownload = token
        download = nil
    }

    private func endInput(_ token: UUID) {
        guard activeDownload == token else { return }
        activeDownload = nil
        download = nil
    }

    private func updateDownload(_ value: Double, token: UUID) {
        guard activeDownload == token else { return }
        download = min(1, max(0, value))
    }

    private func updateProcessed(_ count: Int) { processed = count }

    func cancel() {
        guard working, !cancelling else { return }
        cancelling = true
        work?.cancel()
    }

    func memoryWarning() {
        images.stopCachingImagesForAllAssets()
        cancel()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
