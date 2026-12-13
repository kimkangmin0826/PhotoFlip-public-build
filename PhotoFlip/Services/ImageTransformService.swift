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

    func render(input: URL, orientation: Int32, output: URL, quality: Double, mirrorPixels: Bool = true) throws {
        try autoreleasepool {
            guard let orientation = CGImagePropertyOrientation(rawValue: UInt32(clamping: orientation)),
                  let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                  let type = CGImageSourceGetType(source) else { throw PhotoError.input }
            guard [UTType.jpeg.identifier, UTType.heic.identifier].contains(type as String),
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
                throw PhotoError.unsupported("단일 JPEG 또는 HEIC 사진만 반전할 수 있습니다.")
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
            var auxiliaryTypes = [
                kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeDepth,
                kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypePortraitEffectsMatte,
                kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
                kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
                kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
                kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
                kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte
            ]
            if #available(iOS 18, *) { auxiliaryTypes.append(kCGImageAuxiliaryDataTypeISOGainMap) }
            guard (properties[kCGImagePropertyHasAlpha as String] as? Bool) != true,
                  (properties[kCGImagePropertyDepth as String] as? Int ?? 0) == 8,
                  !auxiliaryTypes.contains(where: { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }) else {
                throw PhotoError.unsupported("투명도, HDR, 깊이 또는 보조 이미지가 있는 사진은 제외했습니다.")
            }
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let colorSpace = image.colorSpace else { throw PhotoError.input }
            if #available(iOS 18, *), image.contentHeadroom > 1 {
                throw PhotoError.unsupported("HDR 사진은 반전 대상에서 제외합니다.")
            }
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: break
            default: throw PhotoError.unsupported("투명 이미지 형식은 제외했습니다.")
            }
            guard let colorName = colorSpace.name,
                  [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998,
                   CGColorSpace.genericRGBLinear].contains(where: { CFEqual($0, colorName) }) else {
                throw PhotoError.unsupported("보존을 확인할 수 없는 색상 프로파일의 사진입니다.")
            }
            let sourceImage = CIImage(cgImage: image)
            let result = mirrorPixels ? Self.mirrored(sourceImage, orientation: orientation) : sourceImage.oriented(orientation)
            guard let rendered = context.createCGImage(result, from: result.extent, format: .RGBA8, colorSpace: colorSpace),
                  let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw PhotoError.output
            }
            let settings = [
                kCGImageDestinationLossyCompressionQuality as String: quality,
                kCGImagePropertyOrientation as String: 1
            ] as [String: Any]
            CGImageDestinationAddImage(destination, rendered, settings as CFDictionary)
            guard CGImageDestinationFinalize(destination),
                  let saved = CGImageSourceCreateWithURL(output as CFURL, nil),
                  let info = CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [String: Any],
                  info[kCGImagePropertyPixelWidth as String] as? Int == Int(result.extent.width),
                  info[kCGImagePropertyPixelHeight as String] as? Int == Int(result.extent.height),
                  (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1 else { throw PhotoError.output }
        }
    }
}
