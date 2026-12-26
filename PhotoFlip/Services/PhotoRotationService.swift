import CoreImage
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

// Turning, kept apart from the mirror: it uses the renderer and the commit as they are.
enum PhotoRotationService {
    // The EXIF value that shows the same stored pixels turned further clockwise.
    static func rotatedOrientation(_ orientation: CGImagePropertyOrientation, turns: Int) -> CGImagePropertyOrientation {
        let next: [UInt32] = [6, 7, 8, 5, 2, 3, 4, 1]
        var value = orientation.rawValue
        for _ in 0..<(turns % 4) { value = next[Int(value) - 1] }
        return CGImagePropertyOrientation(rawValue: value) ?? orientation
    }

    static let liveConsentReason = "Live Photo는 ‘Live Photo 포함’을 켜야 회전해요. 움직임은 유지되지만 편집본의 HDR 밝기와 인물 사진의 심도 정보는 사라지거나 줄 수 있어요."
    static let pngConsentReason = "PNG·WebP·TIFF는 ‘자동 변환’을 켜야 회전해요. 8비트는 JPEG, 그보다 깊은 색은 10비트 HEIC로 저장해 색 깊이가 줄고 화질이 조금 손실될 수 있어요. 최초 원본 복원은 가능해요."

    private static func saved(_ data: PHAdjustmentData) -> RotationAdjustment? {
        RotationAdjustment.read(identifier: data.formatIdentifier, version: data.formatVersion, data: data.data)
    }

    static func prepare(
        id: String, turns: Int, quality: Double, renderer: ImageTransformService,
        includeLive: Bool = false, includePNG: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Preparation<PendingEdit> {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              asset.mediaType == .image else { throw PhotoError.unavailable }
        guard asset.sourceType.contains(.typeUserLibrary), !asset.sourceType.contains(.typeCloudShared),
              asset.canPerform(.content) else {
            return .skip("공유 사진 또는 편집할 수 없는 사진입니다.")
        }
        let isLive = asset.mediaSubtypes.contains(.photoLive)
        if isLive && !includeLive { return .skip(liveConsentReason) }
        let types = [UTType.jpeg, .heic, .heif, .png, .webP, .tiff].map(\.identifier)
        guard let original = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
              types.contains(original.uniformTypeIdentifier) else {
            return .skip("RAW·ProRAW 및 기타 형식 원본은 화질 손실 없이 저장할 수 없어 지원하지 않아요.")
        }

        // Our earlier turn is taken over from its base, so that turning again loses no further quality.
        var offered: PHAdjustmentData?
        let input = try await PhotoRequests.input(for: asset, network: true, canHandle: {
            offered = $0
            return saved($0) != nil
        }, progress: progress)
        try Task.checkCancellation()
        let data = input.adjustmentData ?? offered
        let prior = PhotoEditingService.adjustment(data)
        if data?.formatIdentifier == FlipAdjustment.identifier && prior == nil {
            return .skip("현재 버전에서 해석할 수 없는 뽀또포토 편집입니다.")
        }
        // Earlier turns count only when the input is their base, which is when Photos hands the data over.
        let total = (input.adjustmentData.flatMap(saved) ?? RotationAdjustment(turns: 0)).adding(turns)

        guard let inputURL = input.fullSizeImageURL else { throw PhotoError.input }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let pending: PendingEdit
        if isLive {
            guard input.livePhoto != nil else { throw PhotoError.input }
            try await renderLive(input: input, output: output, turns: total)
            pending = PendingEdit(asset: asset, output: output)
        } else {
            var type = ImageTransformService.preferredType(of: inputURL)
            let renderedURL: URL
            let container = ImageTransformService.containerType(of: inputURL)
            let converts = container.map {
                [.png, .webP, .tiff].contains($0) && !output.supportedRenderedContentTypes.contains($0)
            } ?? false
            if !converts && output.supportedRenderedContentTypes.contains(type) {
                renderedURL = try output.renderedContentURL(for: type)
            } else if converts && !includePNG {
                return .skip(pngConsentReason)
            } else if converts, let reason = ImageTransformService.deepColorReason(of: inputURL) {
                guard output.supportedRenderedContentTypes.contains(.heic) else { return .skip(reason) }
                type = .heic
                renderedURL = try output.renderedContentURL(for: .heic)
            } else {
                type = .jpeg
                renderedURL = output.renderedContentURL
            }
            pending = PendingEdit(asset: asset, output: output, renderedURL: renderedURL)
            guard let orientation = CGImagePropertyOrientation(
                rawValue: UInt32(clamping: input.fullSizeImageOrientation)) else { throw PhotoError.input }
            do {
                try withExtendedLifetime(input) {
                    try renderer.render(
                        input: inputURL, orientation: Int32(rotatedOrientation(orientation, turns: total).rawValue),
                        output: renderedURL, quality: quality, mirrorPixels: false, as: type)
                }
            } catch PhotoError.unsupported(let reason) {
                return .skip(reason)
            }
        }
        try Task.checkCancellation()
        // A refused mirror edit already includes the earlier turns in its rendered pixels.
        // Keep the cumulative count for undo without rendering those turns a second time.
        let mirrored = prior?.mirrored == true
        let savedTurns = mirrored ? (data.flatMap(saved)?.adding(turns) ?? turns) : total
        let written = try RotationAdjustment.write(turns: savedTurns, mirrored: mirrored)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: written.identifier,
                                                 formatVersion: written.version, data: written.data)
        return .ready(pending)
    }

    private static func renderLive(input: PHContentEditingInput, output: PHContentEditingOutput,
                                   turns: Int) async throws {
        guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw PhotoError.input }
        // A turn has the same direction whichever way the frames are stored.
        let turn: CGImagePropertyOrientation = [.up, .right, .down, .left][turns]
        context.frameProcessor = { frame, _ in frame.image.oriented(turn) }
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
}
