import Foundation
import Photos
import UniformTypeIdentifiers

final class PendingEdit {
    let asset: PHAsset
    let output: PHContentEditingOutput?
    let renderedURL: URL?

    init(asset: PHAsset, output: PHContentEditingOutput? = nil) {
        self.asset = asset
        self.output = output
        renderedURL = output?.renderedContentURL
    }

    deinit {
        if let renderedURL { try? FileManager.default.removeItem(at: renderedURL) }
    }
}

enum PhotoEditingService {
    static func adjustment(_ data: PHAdjustmentData?) -> FlipAdjustment? {
        guard let data else { return nil }
        return FlipAdjustment.decode(identifier: data.formatIdentifier, version: data.formatVersion, data: data.data)
    }

    static func canResume(_ data: PHAdjustmentData, action: EditAction) -> Bool {
        FlipAdjustment.canResume(identifier: data.formatIdentifier, version: data.formatVersion, data: data.data, action: action)
    }

    static func prepare(
        id: String, action: EditAction, quality: Double, renderer: ImageTransformService,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Preparation<PendingEdit> {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              asset.mediaType == .image else { throw PhotoError.unavailable }
        guard asset.sourceType.contains(.typeUserLibrary), !asset.sourceType.contains(.typeCloudShared),
              asset.canPerform(.content) else {
            return .skip("공유 사진 또는 편집할 수 없는 사진입니다.")
        }
        let resources = PHAssetResource.assetResources(for: asset)
        if action == .restoreOriginal {
            guard resources.contains(where: { $0.type == .adjustmentData || $0.type == .fullSizePhoto }) else {
                return .skip("복원할 사진 편집이 확인되지 않았습니다.")
            }
            guard let original = resources.first(where: { $0.type == .photo }) else {
                return .skip("복원할 원본 리소스를 찾을 수 없습니다.")
            }
            try await PhotoRequests.original(for: original, progress: progress)
            try Task.checkCancellation()
            return .ready(PendingEdit(asset: asset))
        }

        guard asset.mediaSubtypes.intersection([.photoLive, .photoHDR, .photoDepthEffect]).isEmpty else {
            return .skip("Live Photo, HDR 및 인물 사진은 반전 대상에서 제외합니다.")
        }
        let originals = resources.filter { $0.type == .photo || $0.type == .alternatePhoto }
        guard originals.count == 1, let original = originals.first,
              [UTType.jpeg.identifier, UTType.heic.identifier].contains(original.uniformTypeIdentifier) else {
            return .skip("RAW, ProRAW, PNG 및 기타 유형의 원본은 반전 대상에서 제외합니다.")
        }

        let input = try await PhotoRequests.input(for: asset, network: true, canHandle: {
            // A mirrored edit must stay readable for .flip so the duplicate is skipped, not re-mirrored.
            canResume($0, action: action) || (action == .flip && adjustment($0)?.mirrored == true)
        }, progress: progress)
        try Task.checkCancellation()
        let data = input.adjustmentData
        let prior = adjustment(data)
        if data?.formatIdentifier == FlipAdjustment.identifier && prior == nil {
            return .skip("현재 버전에서 해석할 수 없는 PhotoFlip 편집입니다.")
        }
        if action == .flip && prior?.mirrored == true {
            return .skip("이미 좌우반전한 사진입니다. ‘좌우반전 되돌리기’를 사용하세요.")
        }
        if action == .undoFlip && prior?.mirrored != true {
            return .skip("되돌릴 PhotoFlip 좌우반전이 확인되지 않았습니다.")
        }

        // An accepted v2 undo renders the old base without a mirror. Legacy undo
        // applies a second mirror to the current render and remains v1 for that edit.
        let resumed = data.map { canResume($0, action: action) } ?? false
        let mirrorPixels = action == .flip || !resumed
        let version = action == .undoFlip && !resumed ? FlipAdjustment.legacyVersion : FlipAdjustment.version
        guard let inputURL = input.fullSizeImageURL else { throw PhotoError.input }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let pending = PendingEdit(asset: asset, output: output)
        guard let renderedURL = pending.renderedURL else { throw PhotoError.output }
        try withExtendedLifetime(input) {
            try renderer.render(input: inputURL, orientation: input.fullSizeImageOrientation,
                                output: renderedURL, quality: quality, mirrorPixels: mirrorPixels)
        }
        try Task.checkCancellation()
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: FlipAdjustment.identifier, formatVersion: version,
            data: try JSONEncoder().encode(FlipAdjustment(mirrored: action == .flip))
        )
        return .ready(pending)
    }

    static func commit(_ staged: [(String, PendingEdit)]) async -> [String: BatchOutcome] {
        let latest = PHAsset.fetchAssets(withLocalIdentifiers: staged.map { $0.0 }, options: nil)
        var current: [String: PHAsset] = [:]
        latest.enumerateObjects { asset, _, _ in current[asset.localIdentifier] = asset }
        var outcomes: [String: BatchOutcome] = [:]
        var changes: [(PHAsset, PHContentEditingOutput?)] = []
        for (id, pending) in staged {
            guard let asset = current[id], asset.canPerform(.content) else {
                outcomes[id] = .failed(PhotoError.unavailable.localizedDescription)
                continue
            }
            guard asset.modificationDate == pending.asset.modificationDate else {
                outcomes[id] = .failed(PhotoError.changed.localizedDescription)
                continue
            }
            changes.append((asset, pending.output))
        }
        guard !changes.isEmpty else { return outcomes }
        if Task.isCancelled {
            for (asset, _) in changes { outcomes[asset.localIdentifier] = .cancelled }
            return outcomes
        }
        let submitted = changes
        // Once submitted, wait for the authoritative transaction result even if cancelled.
        let outcome: BatchOutcome = await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                for (asset, output) in submitted {
                    let request = PHAssetChangeRequest(for: asset)
                    if let output { request.contentEditingOutput = output }
                    else { request.revertAssetContentToOriginal() }
                }
            } completionHandler: { success, error in
                let outcome: BatchOutcome = success ? .success : .failed(PhotoError.fromPhotos(error, fallback: .commit).localizedDescription)
                continuation.resume(returning: outcome)
            }
        }
        // Keep PhotoKit's staged output files alive through the completion handler.
        withExtendedLifetime(staged) {}
        for (asset, _) in submitted {
            outcomes[asset.localIdentifier] = outcome
        }
        return outcomes
    }
}
