import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhotoFlip

final class ImageTransformTests: XCTestCase {
    func testAllEXIFOrientationsMirrorInDisplaySpace() throws {
        // Six distinct red intensities, ordered left-to-right and top-to-bottom.
        let pixels = Data([40, 80, 120, 160, 200, 240].flatMap { [UInt8($0), 0, 0, 255] })
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let source = try XCTUnwrap(CGImage(width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 12, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let expected: [[UInt8]] = [
            [120, 80, 40, 240, 200, 160], [40, 80, 120, 160, 200, 240],
            [160, 200, 240, 40, 80, 120], [240, 200, 160, 120, 80, 40],
            [160, 40, 200, 80, 240, 120], [40, 160, 80, 200, 120, 240],
            [120, 240, 80, 200, 40, 160], [240, 120, 200, 80, 160, 40]
        ]
        let context = CIContext(options: [.useSoftwareRenderer: true])
        for number in 1...8 {
            let orientation = try XCTUnwrap(CGImagePropertyOrientation(rawValue: UInt32(number)))
            let image = ImageTransformService.mirrored(CIImage(cgImage: source), orientation: orientation)
            let rendered = try XCTUnwrap(context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space))
            XCTAssertEqual(rendered.width, number < 5 ? 3 : 2)
            XCTAssertEqual(rendered.height, number < 5 ? 2 : 3)
            var output = [UInt8](repeating: 0, count: 24)
            try output.withUnsafeMutableBytes { buffer in
                let bitmap = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: rendered.width,
                    height: rendered.height, bitsPerComponent: 8, bytesPerRow: 4 * rendered.width,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                bitmap.draw(rendered, in: CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height))
            }
            let red = stride(from: 0, to: 24, by: 4).map { output[$0] }
            XCTAssertEqual(red, expected[number - 1], "EXIF \(number)")
        }
    }

    func testJPEGIsUprightAndKeepsDisplayedDimensions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("fixture.jpg")
        let output = directory.appendingPathComponent("result.jpg")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 90, height: 60, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.makeImage()), [kCGImagePropertyOrientation as String: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try ImageTransformService().render(input: source, orientation: 6, output: output, quality: 0.98)
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [String: Any])
        XCTAssertEqual(info[kCGImagePropertyPixelWidth as String] as? Int, 60)
        XCTAssertEqual(info[kCGImagePropertyPixelHeight as String] as? Int, 90)
        XCTAssertEqual(info[kCGImagePropertyOrientation as String] as? Int ?? 1, 1)
    }
    func testPNGIsRejectedWithoutWritingOutput() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("transparent.png")
        let output = directory.appendingPathComponent("result.jpg")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertThrowsError(try ImageTransformService().render(input: source, orientation: 1, output: output, quality: 0.98)) { error in
            guard let photoError = error as? PhotoError, case .unsupported = photoError else {
                XCTFail("지원하지 않는 유형 오류가 필요합니다.")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

}
