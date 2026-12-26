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

    func testDeepColourIsReportedWithFormatAndBitDepth() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(repeating: 0x7f, count: 8 * 8 * 6) as CFData))
        let deep = try XCTUnwrap(CGImage(width: 8, height: 8, bitsPerComponent: 16, bitsPerPixel: 48,
            bytesPerRow: 48, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        for (name, image) in [("deep.png", deep), ("plain.png", try halves())] {
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
                directory.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let reason = try XCTUnwrap(ImageTransformService.deepColorReason(of: directory.appendingPathComponent("deep.png")))
        XCTAssertTrue(reason.contains("PNG") && reason.contains("16비트"), reason)
        XCTAssertNil(ImageTransformService.deepColorReason(of: directory.appendingPathComponent("plain.png")))
    }

    func testDeepP3PNGBecomesTenBitHEICAndIsMirrored() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        var pixels: [UInt8] = []
        for _ in 0..<64 {
            for x in 0..<96 { pixels += x < 48 ? [0xff, 0xff, 0, 0, 0, 0] : [0, 0, 0, 0, 0xff, 0xff] }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let deep = try XCTUnwrap(CGImage(width: 96, height: 64, bitsPerComponent: 16, bitsPerPixel: 48,
            bytesPerRow: 576, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let source = directory.appendingPathComponent("deep.png")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, deep, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let output = directory.appendingPathComponent("out.heic")
        try ImageTransformService().render(input: source, orientation: 1, output: output, quality: 0.98, as: .heic)
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [String: Any])
        XCTAssertGreaterThanOrEqual(info[kCGImagePropertyDepth as String] as? Int ?? 0, 10)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(saved, 0, nil))
        XCTAssertEqual(image.width, 96)
        XCTAssertEqual(image.height, 64)
        let name = image.colorSpace?.name as String? ?? ""
        XCTAssertTrue(name.contains("P3"), name)
        XCTAssertLessThan(try red(image, x: 10), 60)
        XCTAssertGreaterThan(try red(image, x: 80), 200)

        let jpeg = directory.appendingPathComponent("out.jpg")
        XCTAssertThrowsError(try ImageTransformService().render(input: source, orientation: 1, output: jpeg, quality: 0.98))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jpeg.path))
    }

    func testOnlyRealTransparencyCounts() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        XCTAssertTrue(ImageTransformService.isOpaque(try XCTUnwrap(canvas.makeImage())))
        canvas.clear(CGRect(x: 3, y: 3, width: 1, height: 1))
        XCTAssertFalse(ImageTransformService.isOpaque(try XCTUnwrap(canvas.makeImage())))
    }

    func testPNGAndHEICKeepTheirFormatAndAreMirrored() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (type, name) in [(UTType.png, "png"), (UTType.heic, "heic")] {
            let source = directory.appendingPathComponent("in.\(name)")
            let output = directory.appendingPathComponent("out.\(name)")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try halves(), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertEqual(ImageTransformService.preferredType(of: source), type)
            try ImageTransformService().render(input: source, orientation: 1, output: output, quality: 0.98, as: type)
            XCTAssertEqual(ImageTransformService.preferredType(of: output), type)
            let saved = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(saved, 0, nil))
            XCTAssertLessThan(try red(image, x: 10), 60, name)
            XCTAssertGreaterThan(try red(image, x: 80), 200, name)
        }
    }

    func testHDRGainMapSurvivesAndIsMirrored() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("hdr.heic")
        let output = directory.appendingPathComponent("out.heic")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let base = CIImage(cgImage: try halves())
        let gain = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 32))
            .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 32)))
        try CIContext().writeHEIFRepresentation(of: base, to: source, format: .RGBA8, colorSpace: space,
                                                options: [.hdrGainMapImage: gain])
        let original = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        XCTAssertTrue(ImageTransformService.auxiliaryKinds(of: original).contains("HDR"), "fixture has no gain map")
        try ImageTransformService().render(input: source, orientation: 1, output: output, quality: 0.98, as: .heic)
        let saved = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertTrue(ImageTransformService.auxiliaryKinds(of: saved).contains("HDR"))
        let map = try XCTUnwrap(CIImage(contentsOf: output, options: [.auxiliaryHDRGainMap: true]))
        let rendered = try XCTUnwrap(CIContext().createCGImage(map, from: map.extent))
        XCTAssertGreaterThan(try red(rendered, x: rendered.width - 4), try red(rendered, x: 4))
    }

    func testMirroredOrientationMatchesMirroringThePixels() throws {
        let base = CIImage(cgImage: try halves())
        for number in 1...8 {
            let orientation = try XCTUnwrap(CGImagePropertyOrientation(rawValue: UInt32(number)))
            let direct = ImageTransformService.mirrored(base, orientation: orientation)
            let tagged = base.oriented(ImageTransformService.mirroredOrientation(orientation))
            XCTAssertEqual(direct.extent.size, tagged.extent.size)
            let context = CIContext()
            for point in [CGPoint(x: 4, y: 4), CGPoint(x: direct.extent.width - 4, y: direct.extent.height - 4)] {
                var first = [UInt8](repeating: 0, count: 4)
                var second = first
                context.render(direct, toBitmap: &first, rowBytes: 4, bounds: CGRect(origin: CGPoint(x: direct.extent.minX + point.x, y: direct.extent.minY + point.y), size: CGSize(width: 1, height: 1)), format: .RGBA8, colorSpace: nil)
                context.render(tagged, toBitmap: &second, rowBytes: 4, bounds: CGRect(origin: CGPoint(x: tagged.extent.minX + point.x, y: tagged.extent.minY + point.y), size: CGSize(width: 1, height: 1)), format: .RGBA8, colorSpace: nil)
                XCTAssertEqual(first, second, "EXIF \(number)")
            }
        }
    }

    func testLiveFrameMirrorsStoredRotatedFramesInDisplaySpace() throws {
        func color(_ red: CGFloat, _ blue: CGFloat, _ rect: CGRect) -> CIImage {
            CIImage(color: CIColor(red: red, green: 0, blue: blue)).cropped(to: rect)
        }
        func redAt(_ image: CIImage, x: Int, y: Int) throws -> UInt8 {
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return pixel[0]
        }
        let leftRed = color(1, 0, CGRect(x: 0, y: 0, width: 20, height: 30))
            .composited(over: color(0, 1, CGRect(x: 0, y: 0, width: 40, height: 30)))
        let upright = PhotoEditingService.liveFrame(leftRed, displayIsPortrait: false, orientation: .up)
        XCTAssertLessThan(try redAt(upright, x: 5, y: 15), 60)
        XCTAssertGreaterThan(try redAt(upright, x: 35, y: 15), 200)
        // A landscape frame of a portrait photo is stored rotated: the display mirror is a vertical flip.
        let bottomRed = color(1, 0, CGRect(x: 0, y: 0, width: 40, height: 15))
            .composited(over: color(0, 1, CGRect(x: 0, y: 0, width: 40, height: 30)))
        let rotated = PhotoEditingService.liveFrame(bottomRed, displayIsPortrait: true, orientation: .right)
        XCTAssertLessThan(try redAt(rotated, x: 20, y: 5), 60)
        XCTAssertGreaterThan(try redAt(rotated, x: 20, y: 25), 200)
        let undone = PhotoEditingService.liveFrame(rotated, displayIsPortrait: false, orientation: .up, vertical: true)
        XCTAssertGreaterThan(try redAt(undone, x: 20, y: 5), 200)
        XCTAssertLessThan(try redAt(undone, x: 20, y: 25), 60)
        // A 40×30 frame displayed upright with a quarter turn is portrait. Undoing a vertical
        // display mirror therefore reflects the stored pixels horizontally.
        let stored = PhotoEditingService.liveFrame(upright, displayIsPortrait: true, orientation: .right, vertical: true)
        XCTAssertGreaterThan(try redAt(stored, x: 5, y: 15), 200)
        XCTAssertLessThan(try redAt(stored, x: 35, y: 15), 60)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // Left half red, right half blue.
    private func halves() throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        return try XCTUnwrap(canvas.makeImage())
    }

    private func red(_ image: CGImage, x: Int) throws -> UInt8 {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: image.height / 2, width: 1, height: 1)))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let canvas = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel[0]
    }

    func testTurnedOrientationMatchesTurningThePixels() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let base = CIImage(cgImage: try XCTUnwrap(canvas.makeImage()))
        let context = CIContext()
        func bytes(_ image: CIImage) -> Data? {
            context.createCGImage(image, from: image.extent)?.dataProvider?.data as Data?
        }
        for raw in UInt32(1)...8 {
            let orientation = try XCTUnwrap(CGImagePropertyOrientation(rawValue: raw))
            for turns in 0...3 {
                let turn: CGImagePropertyOrientation = [.up, .right, .down, .left][turns]
                let turned = base.oriented(orientation).oriented(turn)
                let tagged = base.oriented(PhotoRotationService.rotatedOrientation(orientation, turns: turns))
                XCTAssertEqual(turned.extent.size, tagged.extent.size, "\(raw) \(turns)")
                XCTAssertEqual(bytes(turned), bytes(tagged), "\(raw) \(turns)")
            }
        }
    }
}
