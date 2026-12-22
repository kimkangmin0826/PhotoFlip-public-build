import AVFoundation
import CoreImage
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

final class ImageTransformService {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    static func mirrored(_ source: CIImage, orientation: CGImagePropertyOrientation) -> CIImage {
        let upright = source.oriented(orientation)
        let bounds = upright.extent
        let flip = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: bounds.maxX + bounds.minX, ty: 0)
        return upright.transformed(by: flip)
    }

    // Auxiliary data that must survive an edit. Both gain map flavours count as one.
    static func auxiliaryKinds(of source: CGImageSource) -> Set<String> {
        var types: [(String, CFString)] = [
            ("HDR", kCGImageAuxiliaryDataTypeHDRGainMap), ("depth", kCGImageAuxiliaryDataTypeDepth),
            ("disparity", kCGImageAuxiliaryDataTypeDisparity), ("portrait", kCGImageAuxiliaryDataTypePortraitEffectsMatte),
            ("hair", kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte),
            ("skin", kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte),
            ("teeth", kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte),
            ("glasses", kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte),
            ("sky", kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte)
        ]
        if #available(iOS 18, *) { types.append(("HDR", kCGImageAuxiliaryDataTypeISOGainMap)) }
        return Set(types.filter { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0.1) != nil }.map { $0.0 })
    }

    // The EXIF value that shows the same stored pixels mirrored left to right.
    static func mirroredOrientation(_ orientation: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        let pairs: [UInt32] = [2, 1, 4, 3, 6, 5, 8, 7]
        return CGImagePropertyOrientation(rawValue: pairs[Int(orientation.rawValue) - 1]) ?? orientation
    }

    // A colour gain map would be flattened to monochrome; only the single channel form is safe to rewrite.
    private static func hasColourOnlyGainMap(_ source: CGImageSource) -> Bool {
        guard #available(iOS 18, *),
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) == nil,
              let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [String: Any],
              let description = info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any],
              let format = (description["PixelFormat"] as? NSNumber)?.uint32Value else { return false }
        return format != 0x4C303038 // 'L008'
    }

    // Keeps the container of the input so that PNG stays lossless and HEIC stays HEIC.
    static func preferredType(of input: URL) -> UTType {
        let type = CGImageSourceCreateWithURL(input as CFURL, nil).flatMap(CGImageSourceGetType) as String?
        switch type {
        case UTType.png.identifier: return .png
        case UTType.heic.identifier, UTType.heif.identifier: return .heic
        default: return .jpeg
        }
    }

    func render(input: URL, orientation: Int32, output: URL, quality: Double, mirrorPixels: Bool = true,
                as outputType: UTType = .jpeg) throws {
        try autoreleasepool {
            guard let orientation = CGImagePropertyOrientation(rawValue: UInt32(clamping: orientation)),
                  let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                  let type = CGImageSourceGetType(source) else { throw PhotoError.input }
            let supported = [UTType.jpeg, .heic, .heif, .png].map(\.identifier)
            guard supported.contains(type as String),
                  CGImageSourceGetCount(source) == 1,  // spatial HEIC and animations hold more than one
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
                throw PhotoError.unsupported("JPEG, HEIC, PNG 사진만 반전할 수 있어요. 공간 사진·애니메이션·RAW 형식은 지원하지 않아요.")
            }
            guard let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  width > 0, height > 0, max(width, height) <= 16_384,
                  Int64(width) * Int64(height) <= 50_000_000 else {
                throw PhotoError.unsupported("현재 지원하는 최대 이미지 크기를 초과했습니다.")
            }
            let pixels = Int64(width) * Int64(height)
            let disk = try? output.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard (disk?.volumeAvailableCapacityForImportantUsage ?? Int64.max) >= max(32_000_000, pixels * 4) else {
                throw PhotoError.storage
            }
            #if !targetEnvironment(simulator)
            let memoryNeeded = max(36_000_000, pixels * 10)
            guard UInt64(os_proc_available_memory()) >= UInt64(memoryNeeded) else { throw PhotoError.storage }
            #endif
            let kinds = Self.auxiliaryKinds(of: source)
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let imageSpace = image.colorSpace,
                  let primary = CIImage(contentsOf: input) else { throw PhotoError.input }
            let deep = image.bitsPerComponent > 8
            if Self.hasColourOnlyGainMap(source) {
                throw PhotoError.unsupported("컬러 HDR 게인 맵은 그대로 보존할 수 없어 지원하지 않아요.")
            }
            if #available(iOS 18, *), image.contentHeadroom > 1, !kinds.contains("HDR") {
                throw PhotoError.unsupported("게인 맵이 없는 HDR 사진은 밝기를 보존할 수 없어 지원하지 않아요.")
            }
            if deep && outputType != .png {
                throw PhotoError.unsupported("10비트 이상 HDR 사진은 화질을 보존할 수 없어 지원하지 않아요.")
            }
            let hasAlpha = (properties[kCGImagePropertyHasAlpha as String] as? Bool) == true
            if hasAlpha && outputType == .jpeg {
                throw PhotoError.unsupported("투명도를 보존할 수 없어 지원하지 않아요.")
            }
            guard imageSpace.model == .rgb || imageSpace.model == .monochrome || imageSpace.model == .indexed,
                  let fallback = CGColorSpace(name: CGColorSpace.sRGB) else {
                throw PhotoError.unsupported("보존을 확인할 수 없는 색상 프로파일의 사진입니다.")
            }
            let colorSpace = imageSpace.model == .rgb && imageSpace.supportsOutput ? imageSpace : fallback

            func place(_ image: CIImage) -> CIImage {
                let placed = mirrorPixels ? Self.mirrored(image, orientation: orientation) : image.oriented(orientation)
                var metadata = image.properties
                metadata[kCGImagePropertyOrientation as String] = 1
                if var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                    tiff[kCGImagePropertyTIFFOrientation as String] = 1
                    metadata[kCGImagePropertyTIFFDictionary as String] = tiff
                }
                return placed.settingProperties(metadata)
            }

            var options: [CIImageRepresentationOption: Any] = [:]
            if outputType != .png {
                options[CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)] = quality
            }
            var auxiliary: [(CIImageOption, CIImageRepresentationOption, String)] = [
                (.auxiliaryHDRGainMap, .hdrGainMapImage, "HDR"),
                (.auxiliaryPortraitEffectsMatte, .portraitEffectsMatteImage, "portrait"),
                (.auxiliarySemanticSegmentationHairMatte, .semanticSegmentationHairMatteImage, "hair"),
                (.auxiliarySemanticSegmentationSkinMatte, .semanticSegmentationSkinMatteImage, "skin"),
                (.auxiliarySemanticSegmentationTeethMatte, .semanticSegmentationTeethMatteImage, "teeth"),
                (.auxiliarySemanticSegmentationGlassesMatte, .semanticSegmentationGlassesMatteImage, "glasses")
            ]
            auxiliary.append((.auxiliarySemanticSegmentationSkyMatte, .semanticSegmentationSkyMatteImage, "sky"))
            // AVDepthData rotates and mirrors the camera calibration together with the depth pixels.
            for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
                guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any] else { continue }
                let depth = try AVDepthData(fromDictionaryRepresentation: info)
                options[.avDepthData] = depth.applyingExifOrientation(
                    mirrorPixels ? Self.mirroredOrientation(orientation) : orientation)
            }
            for (read, write, kind) in auxiliary where kinds.contains(kind) {
                if let extra = CIImage(contentsOf: input, options: [read: true]) { options[write] = place(extra) }
            }

            let result = place(primary)
            do {
                switch outputType {
                case .png:
                    try context.writePNGRepresentation(of: result, to: output, format: deep ? .RGBA16 : .RGBA8,
                                                       colorSpace: colorSpace, options: options)
                case .heic:
                    try context.writeHEIFRepresentation(of: result, to: output, format: .RGBA8,
                                                        colorSpace: colorSpace, options: options)
                default:
                    try context.writeJPEGRepresentation(of: result, to: output, colorSpace: colorSpace, options: options)
                }
            } catch { throw PhotoError.output }
            guard let saved = CGImageSourceCreateWithURL(output as CFURL, nil),
                  let info = CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [String: Any],
                  info[kCGImagePropertyPixelWidth as String] as? Int == Int(result.extent.width),
                  info[kCGImagePropertyPixelHeight as String] as? Int == Int(result.extent.height),
                  (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1 else { throw PhotoError.output }
            // Never save a photo that silently lost its HDR or portrait data.
            guard Self.auxiliaryKinds(of: saved).isSuperset(of: kinds) else {
                throw PhotoError.unsupported("HDR·인물 보조 데이터를 그대로 보존할 수 없어 바꾸지 않았어요.")
            }
        }
    }
}
