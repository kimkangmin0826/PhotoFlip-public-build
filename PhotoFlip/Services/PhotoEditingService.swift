import CoreImage
import Foundation
import Photos
import UniformTypeIdentifiers

final class PendingEdit {
    let asset: PHAsset
    let output: PHContentEditingOutput?
    let renderedURL: URL?

    init(asset: PHAsset, output: PHContentEditingOutput? = nil, renderedURL: URL? = nil) {
        self.asset = asset
        self.output = output
        self.renderedURL = renderedURL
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
        includeLive: Bool = false,
        includePNG: Bool = false,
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

        let isLive = asset.mediaSubtypes.contains(.photoLive)
        if isLive && action != .restoreOriginal && !includeLive {
            return .skip(liveConsentReason)
        }
        // RAW+JPEG keeps the RAW file untouched; a RAW-only original would have to be developed into JPEG.
        let types = [UTType.jpeg, .heic, .heif, .png, .webP, .tiff].map(\.identifier)
        guard let original = resources.first(where: { $0.type == .photo }),
              types.contains(original.uniformTypeIdentifier) else {
            return .skip("RAW·ProRAW 및 기타 형식 원본은 화질 손실 없이 저장할 수 없어 지원하지 않아요.")
        }

        // A turned mirrored photo is a version 1 edit, refused so that the current picture comes back.
        // Photos then leaves its data out, so it is remembered here. Only photos the turn has written match.
        var legacy: PHAdjustmentData?
        let input = try await PhotoRequests.input(for: asset, network: true, canHandle: {
            if adjustment($0) != nil && RotationAdjustment.read(identifier: $0.formatIdentifier, version: $0.formatVersion,
                                                              data: $0.data) != nil { legacy = $0 }
            // A mirrored edit must stay readable for .flip so the duplicate is skipped, not re-mirrored.
            return canResume($0, action: action) || (action == .flip && adjustment($0)?.mirrored == true)
        }, progress: progress)
        try Task.checkCancellation()
        let data = input.adjustmentData ?? legacy
        let prior = adjustment(data)
        if data?.formatIdentifier == FlipAdjustment.identifier && prior == nil {
            return .skip("현재 버전에서 해석할 수 없는 뽀또포토 편집입니다.")
        }
        if action == .flip && prior?.mirrored == true {
            return .skip("이미 좌우반전한 사진입니다. ‘좌우반전 되돌리기’를 사용하세요.")
        }
        if action == .undoFlip && prior?.mirrored != true {
            return .skip("되돌릴 뽀또포토 좌우반전이 확인되지 않았습니다.")
        }

        // An accepted v2 undo renders the old base without a mirror. Legacy undo
        // applies a second mirror to the current render and remains v1 for that edit.
        let resumed = data.map { canResume($0, action: action) } ?? false
        let mirrorPixels = action == .flip || !resumed
        let verticalUndo = action == .undoFlip && data.map {
            RotationAdjustment.read(identifier: $0.formatIdentifier, version: $0.formatVersion,
                                    data: $0.data)?.undoVertically == true
        } == true
        let version = action == .undoFlip && !resumed ? FlipAdjustment.legacyVersion : FlipAdjustment.version
        guard let inputURL = input.fullSizeImageURL else { throw PhotoError.input }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let pending: PendingEdit
        if isLive {
            guard input.livePhoto != nil else { throw PhotoError.input }
            try await renderLive(input: input, output: output, asset: asset, mirror: mirrorPixels, vertical: verticalUndo)
            pending = PendingEdit(asset: asset, output: output)
        } else {
            var type = ImageTransformService.preferredType(of: inputURL)
            let renderedURL: URL
            // Photos cannot write PNG, WebP or TIFF back, so those become another format.
            let container = ImageTransformService.containerType(of: inputURL)
            let converts = container.map {
                [.png, .webP, .tiff].contains($0) && !output.supportedRenderedContentTypes.contains($0)
            } ?? false
            if !converts && output.supportedRenderedContentTypes.contains(type) {
                renderedURL = try output.renderedContentURL(for: type)
            } else if converts && !includePNG {
                // Any other container turns a lossless original into a lossy edit, so it needs consent.
                return .skip(pngConsentReason)
            } else if converts, let reason = ImageTransformService.deepColorReason(of: inputURL) {
                // JPEG would cut the picture to 8 bits; 10-bit HEIC is the only other thing Photos accepts.
                guard output.supportedRenderedContentTypes.contains(.heic) else { return .skip(reason) }
                type = .heic
                renderedURL = try output.renderedContentURL(for: .heic)
            } else {
                type = .jpeg
                renderedURL = output.renderedContentURL
            }
            pending = PendingEdit(asset: asset, output: output, renderedURL: renderedURL)
            do {
                try withExtendedLifetime(input) {
                    // A half turn followed by a horizontal mirror is a vertical mirror in display space.
                    var orientation = input.fullSizeImageOrientation
                    if verticalUndo {
                        guard let current = CGImagePropertyOrientation(rawValue: UInt32(clamping: orientation)) else {
                            throw PhotoError.input
                        }
                        orientation = Int32(PhotoRotationService.rotatedOrientation(current, turns: 2).rawValue)
                    }
                    try renderer.render(input: inputURL, orientation: orientation,
                                        output: renderedURL, quality: quality, mirrorPixels: mirrorPixels, as: type)
                }
            } catch PhotoError.unsupported(let reason) {
                return .skip(reason)
            }
        }
        try Task.checkCancellation()
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: FlipAdjustment.identifier, formatVersion: version,
            data: try JSONEncoder().encode(FlipAdjustment(mirrored: action == .flip))
        )
        return .ready(pending)
    }

    static let pngConsentReason = "PNG·WebP·TIFF는 ‘자동 변환’을 켜야 바꿔요. 8비트는 JPEG, 그보다 깊은 색은 10비트 HEIC로 저장해 색 깊이가 줄고 화질이 조금 손실될 수 있어요. 최초 원본 복원은 가능해요."

    static let liveConsentReason = "Live Photo는 ‘Live Photo 포함’을 켜야 반전해요. 움직임은 유지되지만 편집본의 HDR 밝기와 인물 사진의 심도 정보는 사라지거나 줄 수 있어요."

    // Frames may arrive in stored (rotated) orientation, where a display-space mirror is a vertical flip.
    static func liveFrame(_ image: CIImage, displayIsPortrait: Bool,
                          orientation: CGImagePropertyOrientation, vertical: Bool = false) -> CIImage {
        let bounds = image.extent
        // A square frame has no aspect to compare, so only the declared orientation can tell.
        let rotated = bounds.height == bounds.width
            ? orientation.rawValue >= 5
            : (bounds.height > bounds.width) != displayIsPortrait
        let flip = rotated != vertical
            ? CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.minY + bounds.maxY)
            : CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: bounds.minX + bounds.maxX, ty: 0)
        return image.transformed(by: flip)
    }

    private static func renderLive(input: PHContentEditingInput, output: PHContentEditingOutput,
                                   asset: PHAsset, mirror: Bool, vertical: Bool) async throws {
        guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw PhotoError.input }
        let portrait = asset.pixelHeight > asset.pixelWidth
        let orientation = context.orientation
        context.frameProcessor = { frame, _ in
            mirror ? liveFrame(frame.image, displayIsPortrait: portrait, orientation: orientation, vertical: vertical) : frame.image
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                context.saveLivePhoto(to: output, options: nil) { success, error in
                    if success { continuation.resume() }
                    else { continuation.resume(throwing: PhotoError.fromPhotos(error, fallback: .output)) }
                }
            }
        } onCancel: {
            context.cancel()
        }
        withExtendedLifetime(context) {}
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
        var result = await perform(submitted)
        // One rejected output fails its whole transaction, so find the culprit unless the user said no.
        if submitted.count > 1, result.error != nil, !declined(result.error) {
            var stopped = false
            for change in submitted {
                if stopped || Task.isCancelled {
                    outcomes[change.0.localIdentifier] = .cancelled
                    continue
                }
                result = await perform([change])
                outcomes[change.0.localIdentifier] = result.outcome
                stopped = declined(result.error)
            }
        } else {
            for (asset, _) in submitted { outcomes[asset.localIdentifier] = result.outcome }
        }
        // Keep PhotoKit's staged output files alive through the completion handler.
        withExtendedLifetime(staged) {}
        return outcomes
    }

    // The user answered "Don't Allow": asking again would be a second attempt to edit.
    private static func declined(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.userCancelled.rawValue
    }

    private static func perform(_ changes: [(PHAsset, PHContentEditingOutput?)]) async -> (outcome: BatchOutcome, error: Error?) {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                for (asset, output) in changes {
                    let request = PHAssetChangeRequest(for: asset)
                    if let output { request.contentEditingOutput = output }
                    else { request.revertAssetContentToOriginal() }
                }
            } completionHandler: { success, error in
                let outcome: BatchOutcome = success ? .success : .failed(PhotoError.fromPhotos(error, fallback: .commit).localizedDescription)
                continuation.resume(returning: (outcome, success ? nil : error))
            }
        }
    }
}
