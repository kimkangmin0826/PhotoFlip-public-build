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

    // Core Image reads and rewrites the Apple gain map only; an ISO-only map is not proven to survive.
    private static func hasISOOnlyGainMap(_ source: CGImageSource) -> Bool {
        guard #available(iOS 18, *) else { return false }
        return CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) == nil
            && CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    }

    // Keeps the container of the input so that PNG stays lossless and HEIC stays HEIC.
    static func containerType(of input: URL) -> UTType? {
        let type = CGImageSourceCreateWithURL(input as CFURL, nil).flatMap(CGImageSourceGetType) as String?
        return type.flatMap { UTType($0) }
    }

    static func preferredType(of input: URL) -> UTType {
        switch containerType(of: input)?.identifier {
        case UTType.png.identifier: return .png
        case UTType.heic.identifier, UTType.heif.identifier: return .heic
        default: return .jpeg
        }
    }

    // More than 8 bits cannot be saved losslessly: Photos only takes JPEG or HEIC back from these edits.
    // An SDR PNG may still go to 10-bit HEIC with consent; everything else deeper than 8 bits is refused.
    // The message carries what was read, so a screenshot is enough to tell why a photo was refused.
    static func deepColorReason(of input: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.bitsPerComponent > 8 else { return nil }
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String)?.preferredFilenameExtension }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let depth = properties?[kCGImagePropertyDepth as String] as? Int ?? image.bitsPerComponent
        return "색 깊이가 8비트를 넘는 사진(\(type?.uppercased() ?? "알 수 없는 형식"), \(depth)비트)은 화질을 보존할 수 없어 지원하지 않아요."
    }

    // Many editors and downloads write an alpha channel that hides nothing.
    static func isOpaque(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = canvas.data else { return false }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for index in stride(from: 3, to: width * height * 4, by: 4) where bytes[index] != 255 { return false }
        return true
    }

    func render(input: URL, orientation: Int32, output: URL, quality: Double, mirrorPixels: Bool = true,
                as outputType: UTType = .jpeg) throws {
        try autoreleasepool {
            guard let orientation = CGImagePropertyOrientation(rawValue: UInt32(clamping: orientation)),
                  let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                  let type = CGImageSourceGetType(source) else { throw PhotoError.input }
            let supported = [UTType.jpeg, .heic, .heif, .png, .webP, .tiff].map(\.identifier)
            guard supported.contains(type as String),
                  CGImageSourceGetCount(source) == 1,  // spatial HEIC and animations hold more than one
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
                throw PhotoError.unsupported("JPEG, HEIC, PNG, WebP, TIFF 사진만 반전할 수 있어요. 공간 사진·애니메이션·RAW 형식은 지원하지 않아요.")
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
            // Deep colour decodes to twice the bytes per pixel.
            let perPixel: Int64 = (properties[kCGImagePropertyDepth as String] as? Int ?? 8) > 8 ? 20 : 10
            let memoryNeeded = max(36_000_000, pixels * perPixel)
            guard UInt64(os_proc_available_memory()) >= UInt64(memoryNeeded) else { throw PhotoError.storage }
            #endif
            let kinds = Self.auxiliaryKinds(of: source)
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let imageSpace = image.colorSpace,
                  let primary = CIImage(contentsOf: input) else { throw PhotoError.input }
            let deep = image.bitsPerComponent > 8
            if Self.hasISOOnlyGainMap(source) {
                throw PhotoError.unsupported("ISO 방식 HDR 게인 맵만 있는 사진은 밝기 보존을 확인할 수 없어 지원하지 않아요.")
            }
            if #available(iOS 18, *), image.contentHeadroom > 1, !kinds.contains("HDR") {
                throw PhotoError.unsupported("게인 맵이 없는 HDR 사진은 밝기를 보존할 수 없어 지원하지 않아요.")
            }
            // HEIC keeps ten bits without loss of depth; a deeper PNG or TIFF gets here only with consent.
            let depth = properties[kCGImagePropertyDepth as String] as? Int ?? image.bitsPerComponent
            let fromLossless = [UTType.png, .tiff].map(\.identifier).contains(type as String)
            let tenBit = deep && outputType == .heic && (fromLossless || (depth <= 10 && kinds.isEmpty))
            // PQ and HLG are real HDR: ten bits of HEIC are not proven to keep it.
            let transfer = imageSpace.name as String? ?? ""
            if tenBit && (transfer.contains("PQ") || transfer.contains("HLG")) {
                throw PhotoError.unsupported("HDR(PQ·HLG) 사진은 밝기 보존을 확인할 수 없어 지원하지 않아요.")
            }
            if deep && outputType != .png && !tenBit {
                throw PhotoError.unsupported(Self.deepColorReason(of: input) ?? "색 깊이가 8비트를 넘는 사진은 지원하지 않아요.")
            }
            let hasAlpha = (properties[kCGImagePropertyHasAlpha as String] as? Bool) == true
            if hasAlpha && (outputType == .jpeg || tenBit) && !Self.isOpaque(image) {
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
                case .heic where tenBit:
                    try context.writeHEIF10Representation(of: result, to: output, colorSpace: colorSpace, options: options)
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
                  (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1,
                  !tenBit || (info[kCGImagePropertyDepth as String] as? Int ?? 0) >= 10 else { throw PhotoError.output }
            // Never save a photo that silently lost its HDR or portrait data.
            guard Self.auxiliaryKinds(of: saved).isSuperset(of: kinds) else {
                throw PhotoError.unsupported("HDR·인물 보조 데이터를 그대로 보존할 수 없어 바꾸지 않았어요.")
            }
        }
    }
}
