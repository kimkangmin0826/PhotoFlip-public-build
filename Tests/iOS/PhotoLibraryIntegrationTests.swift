import AVFoundation
import CoreImage
import ImageIO
import Photos
import UniformTypeIdentifiers
import XCTest
@testable import PhotoFlip

final class PhotoLibraryIntegrationTests: XCTestCase {
    // Enable only on a disposable simulator. This inserts one synthetic fixture.
    func testExistingAssetCountIdentityPropertiesAndRestore() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PHOTOFLIP_LIBRARY_TEST"] == "1" else {
            throw XCTSkip("별도 테스트 시뮬레이터에서 PHOTOFLIP_LIBRARY_TEST=1을 설정하세요.")
        }
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized else {
            XCTFail("테스트 시뮬레이터에서 전체 사진 접근을 허용해야 합니다 (status: \(authorization.rawValue)).")
            return
        }
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        let data = try fixtureJPEG()
        let created: (Bool, String?) = await withCheckedContinuation { continuation in
            var identifier: String?
            PHPhotoLibrary.shared().performChanges {
                let fixture = PHAssetCreationRequest.forAsset()
                fixture.addResource(with: .photo, data: data, options: nil)
                fixture.creationDate = date
                fixture.isFavorite = true
                if let placeholder = fixture.placeholderForCreatedAsset {
                    identifier = placeholder.localIdentifier
                    let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "PhotoFlip Fixture")
                    album.addAssets([placeholder] as NSArray)
                }
            } completionHandler: { success, _ in
                continuation.resume(returning: (success, identifier))
            }
        }
        XCTAssertTrue(created.0)
        let id = try XCTUnwrap(created.1)
        let before = try asset(id)
        let beforeCount = PHAsset.fetchAssets(with: nil).count
        let width = before.pixelWidth
        let height = before.pixelHeight
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(before, with: .album, options: nil)
        XCTAssertGreaterThan(albums.count, 0)
        let albumIDs = ids(albums)

        try await applyForeignCrop(to: before)
        let cropped = try await PhotoRequests.input(for: asset(id), network: false)
        try assertDimensions(cropped, width: 72, height: 48)
        let croppedData = try await adjustmentData(id)
        XCTAssertEqual(croppedData?.formatIdentifier, "com.photoflip.tests.crop")

        let flip = try await edit(id, action: .flip)
        XCTAssertEqual(flip, .success)
        let updated = try asset(id)
        XCTAssertEqual(updated.localIdentifier, id)
        XCTAssertEqual(PHAsset.fetchAssets(with: nil).count, beforeCount)
        XCTAssertEqual(updated.creationDate, date)
        XCTAssertTrue(updated.isFavorite)
        XCTAssertEqual(ids(PHAssetCollection.fetchAssetCollectionsContaining(updated, with: .album, options: nil)), albumIDs)
        let input = try await PhotoRequests.input(for: updated, network: false)
        let flippedData = try await adjustmentData(id)
        XCTAssertEqual(PhotoEditingService.adjustment(flippedData)?.mirrored, true)
        XCTAssertEqual(input.fullSizeImageOrientation, 1)
        try assertDimensions(input, width: 72, height: 48)
        try assertLeftSideIsRed(input, red: false)
        let resumableBase = try await PhotoRequests.input(for: updated, network: false, canHandle: {
            PhotoEditingService.canResume($0, action: .undoFlip)
        })
        try assertDimensions(resumableBase, width: 72, height: 48)
        try assertLeftSideIsRed(resumableBase, red: true)

        let duplicate = try await edit(id, action: .flip)
        if case .skipped = duplicate {} else { XCTFail("중복 반전이 건너뛰어지지 않았습니다.") }
        let undo = try await edit(id, action: .undoFlip)
        XCTAssertEqual(undo, .success)
        let undone = try await PhotoRequests.input(for: asset(id), network: false)
        let undoneData = try await adjustmentData(id)
        XCTAssertEqual(PhotoEditingService.adjustment(undoneData)?.mirrored, false)
        try assertDimensions(undone, width: 72, height: 48)
        try assertLeftSideIsRed(undone, red: true)
        let redo = try await edit(id, action: .flip)
        XCTAssertEqual(redo, .success)
        let redone = try await PhotoRequests.input(for: asset(id), network: false)
        try assertDimensions(redone, width: 72, height: 48)
        try assertLeftSideIsRed(redone, red: false)

        let restore = try await edit(id, action: .restoreOriginal)
        XCTAssertEqual(restore, .success)
        let restoredAsset = try asset(id)
        let restored = try await PhotoRequests.input(for: restoredAsset, network: false)
        XCTAssertNil(restored.adjustmentData)
        XCTAssertEqual(restoredAsset.localIdentifier, id)
        XCTAssertEqual(PHAsset.fetchAssets(with: nil).count, beforeCount)
        try assertDimensions(restored, width: width, height: height)
        try assertLeftSideIsRed(restored, red: true)
        #else
        throw XCTSkip("이 테스트는 격리된 시뮬레이터에서만 실행합니다.")
        #endif
    }

    // A target Photos cannot delete must stop the whole request before any system prompt.
    @MainActor
    func testDeleteRefusesWhenAnyTargetCannotBeDeleted() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PHOTOFLIP_LIBRARY_TEST"] == "1" else {
            throw XCTSkip("별도 테스트 시뮬레이터에서 PHOTOFLIP_LIBRARY_TEST=1을 설정하세요.")
        }
        let data = try fixtureJPEG()
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
            identifier = request.placeholderForCreatedAsset?.localIdentifier
        }
        let id = try XCTUnwrap(identifier)
        let count = PHAsset.fetchAssets(with: nil).count
        let model = PhotoLibraryModel()
        model.setSelected([id], to: true)

        let result = await model.delete([id, "missing-asset"])
        guard case .failed = result else { return XCTFail("a partly impossible delete must fail") }
        XCTAssertEqual(PHAsset.fetchAssets(with: nil).count, count)
        XCTAssertEqual(model.selected, [id])
        #else
        throw XCTSkip("이 테스트는 격리된 시뮬레이터에서만 실행합니다.")
        #endif
    }

    func testSavedQuarterAndHalfTurnPixels() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PHOTOFLIP_LIBRARY_TEST"] == "1" else {
            throw XCTSkip("별도 테스트 시뮬레이터에서 PHOTOFLIP_LIBRARY_TEST=1을 설정하세요.")
        }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Quartz draws from the bottom left. The saved fixture reads RGBY from the top left.
        let colors: [String: [UInt8]] = ["R": [255, 0, 0], "G": [0, 255, 0], "B": [0, 0, 255], "Y": [255, 255, 0]]
        for (index, key) in ["B", "Y", "R", "G"].enumerated() {
            let rgb = try XCTUnwrap(colors[key]).map { CGFloat($0) / 255 }
            canvas.setFillColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            canvas.fill(CGRect(x: index % 2 * 48, y: index / 2 * 32, width: 48, height: 32))
        }
        let png = try encoded(try XCTUnwrap(canvas.makeImage()), .png)

        func check(_ input: PHContentEditingInput, width: Int, height: Int, order: [String]) throws {
            try assertDimensions(input, width: width, height: height)
            let url = try XCTUnwrap(input.fullSizeImageURL)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            for (index, key) in order.enumerated() {
                let x = image.width * (index % 2 * 2 + 1) / 4
                let y = image.height * (index / 2 * 2 + 1) / 4
                let actual = try color(of: image, x: x, y: y)
                let expected = try XCTUnwrap(colors[key])
                for channel in expected.indices {
                    XCTAssertEqual(Double(actual[channel]), Double(expected[channel]), accuracy: 30,
                                   "quadrant \(index), channel \(channel), expected \(key)")
                }
            }
        }

        for turns in [1, 2] {
            let id = try await create { $0.addResource(with: .photo, data: png, options: nil) }
            let before = try await PhotoRequests.input(for: asset(id), network: false)
            try check(before, width: 96, height: 64, order: ["R", "G", "B", "Y"])
            let result = try await edit(id, action: .rotate, includePNG: true, turns: turns)
            XCTAssertEqual(result, .success)
            let saved = try await PhotoRequests.input(for: asset(id), network: false)
            if turns == 1 {
                try check(saved, width: 64, height: 96, order: ["B", "R", "Y", "G"])
            } else {
                try check(saved, width: 96, height: 64, order: ["Y", "B", "G", "R"])
            }
        }
        #endif
    }

    func testPNGScreenshotAndLivePhotoFlipInPlace() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PHOTOFLIP_LIBRARY_TEST"] == "1" else {
            throw XCTSkip("별도 테스트 시뮬레이터에서 PHOTOFLIP_LIBRARY_TEST=1을 설정하세요.")
        }
        let jpeg = try XCTUnwrap(CGImageSourceCreateWithData(try fixtureJPEG() as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png as CFMutableData, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let screenshot = try await create { $0.addResource(with: .photo, data: png as Data, options: nil) }
        let count = PHAsset.fetchAssets(with: nil).count

        // Evidence for what PhotoKit lets a PNG edit be saved as.
        let probed = try await PhotoRequests.input(for: asset(screenshot), network: false)
        let probe = PHContentEditingOutput(contentEditingInput: probed)
        print("PNG_OUTPUT_TYPES", probe.supportedRenderedContentTypes.map(\.identifier),
              "png URL:", (try? probe.renderedContentURL(for: .png)) != nil)

        let unasked = try await edit(screenshot, action: .flip)
        XCTAssertEqual(unasked, .skipped(PhotoEditingService.pngConsentReason))
        let flipped = try await edit(screenshot, action: .flip, includePNG: true)
        XCTAssertEqual(flipped, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(screenshot), network: false), red: false)
        let undone = try await edit(screenshot, action: .undoFlip, includePNG: true)
        XCTAssertEqual(undone, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(screenshot), network: false), red: true)
        let reverted = try await edit(screenshot, action: .restoreOriginal)
        XCTAssertEqual(reverted, .success)
        let original = try await PhotoRequests.input(for: asset(screenshot), network: false)
        XCTAssertEqual(ImageTransformService.preferredType(of: try XCTUnwrap(original.fullSizeImageURL)), .png)
        XCTAssertEqual(PHAsset.fetchAssets(with: nil).count, count)

        // A 16-bit SDR PNG needs consent, becomes a 10-bit HEIC, and the original PNG comes back byte for byte.
        let deepData = try deepPNG()
        let deep = try await create { $0.addResource(with: .photo, data: deepData, options: nil) }
        let deepUnasked = try await edit(deep, action: .flip)
        XCTAssertEqual(deepUnasked, .skipped(PhotoEditingService.pngConsentReason))
        for action in [EditAction.flip, .undoFlip, .flip] {
            let outcome = try await edit(deep, action: action, includePNG: true)
            XCTAssertEqual(outcome, .success)
            let current = try await PhotoRequests.input(for: asset(deep), network: false)
            try assertLeftSideIsRed(current, red: action == .undoFlip)
            let url = try XCTUnwrap(current.fullSizeImageURL)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.heic.identifier)
            XCTAssertGreaterThanOrEqual(info[kCGImagePropertyDepth as String] as? Int ?? 0, 10)
            try assertDimensions(current, width: 96, height: 64)
        }
        let deepRestored = try await edit(deep, action: .restoreOriginal)
        XCTAssertEqual(deepRestored, .success)
        let back = try await PhotoRequests.input(for: asset(deep), network: false)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(back.fullSizeImageURL)), deepData)

        let heicBytes = NSMutableData()
        let heicDestination = try XCTUnwrap(CGImageDestinationCreateWithData(heicBytes as CFMutableData, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(heicDestination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(heicDestination))
        let heic = try await create { $0.addResource(with: .photo, data: heicBytes as Data, options: nil) }
        let heicFlipped = try await edit(heic, action: .flip)
        XCTAssertEqual(heicFlipped, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(heic), network: false), red: false)
        // A turn keeps the mirror, and the mirror's undo still works on the turned picture.
        let width = try asset(heic).pixelWidth, height = try asset(heic).pixelHeight
        let quarter = try await edit(heic, action: .rotate, turns: 1)
        XCTAssertEqual(quarter, .success)
        let quarterInput = try await PhotoRequests.input(for: asset(heic), network: false)
        try assertDimensions(quarterInput, width: height, height: width)
        try assertLeftSideIsRed(quarterInput, red: false)  // red was on the right: clockwise takes it to the bottom
        let half = try await edit(heic, action: .rotate, turns: 1)
        XCTAssertEqual(half, .success)
        let halfInput = try await PhotoRequests.input(for: asset(heic), network: false)
        try assertDimensions(halfInput, width: width, height: height)
        try assertLeftSideIsRed(halfInput, red: true)
        let again = try await edit(heic, action: .flip)
        if case .skipped = again {} else { XCTFail("회전한 반전 사진을 다시 반전했습니다.") }
        let unmirrored = try await edit(heic, action: .undoFlip)
        XCTAssertEqual(unmirrored, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(heic), network: false), red: false)
        let heicRestored = try await edit(heic, action: .restoreOriginal)
        XCTAssertEqual(heicRestored, .success)
        // A single quarter turn puts the original mirror on the vertical axis.
        let mirroredForQuarter = try await edit(heic, action: .flip)
        XCTAssertEqual(mirroredForQuarter, .success)
        let singleTurn = try await edit(heic, action: .rotate, turns: 1)
        XCTAssertEqual(singleTurn, .success)
        let undoAfterQuarter = try await edit(heic, action: .undoFlip)
        XCTAssertEqual(undoAfterQuarter, .success)
        let stillTurned = try await PhotoRequests.input(for: asset(heic), network: false)
        try assertDimensions(stillTurned, width: height, height: width)
        try assertLeftSideIsRed(stillTurned, red: true)
        let restoredAfterQuarter = try await edit(heic, action: .restoreOriginal)
        XCTAssertEqual(restoredAfterQuarter, .success)
        let turnedFirst = try await edit(heic, action: .rotate, turns: 2)
        XCTAssertEqual(turnedFirst, .success)
        let thenMirrored = try await edit(heic, action: .flip)
        XCTAssertEqual(thenMirrored, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(heic), network: false), red: true)
        let cleared = try await edit(heic, action: .restoreOriginal)
        XCTAssertEqual(cleared, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(heic), network: false), red: true)

        let pair = try await livePhotoFiles(image)
        let live = try await create {
            $0.addResource(with: .photo, fileURL: pair.photo, options: nil)
            $0.addResource(with: .pairedVideo, fileURL: pair.video, options: nil)
        }
        XCTAssertTrue(try asset(live).mediaSubtypes.contains(.photoLive), "fixture is not a Live Photo")
        let refused = try await edit(live, action: .flip)
        XCTAssertEqual(refused, .skipped(PhotoEditingService.liveConsentReason))
        let consented = try await edit(live, action: .flip, includeLive: true)
        XCTAssertEqual(consented, .success)
        let edited = try asset(live)
        XCTAssertEqual(edited.localIdentifier, live)
        XCTAssertTrue(edited.mediaSubtypes.contains(.photoLive))
        try assertLeftSideIsRed(try await PhotoRequests.input(for: edited, network: false), red: false)
        let restored = try await edit(live, action: .restoreOriginal)
        XCTAssertEqual(restored, .success)

        // A turned Live Photo stays a Live Photo, and its still and its movie turn the same way.
        let turnRefused = try await edit(live, action: .rotate, turns: 1)
        XCTAssertEqual(turnRefused, .skipped(PhotoRotationService.liveConsentReason))
        let liveWidth = try asset(live).pixelWidth, liveHeight = try asset(live).pixelHeight
        let turnedLive = try await edit(live, action: .rotate, includeLive: true, turns: 1)
        XCTAssertEqual(turnedLive, .success)
        XCTAssertTrue(try asset(live).mediaSubtypes.contains(.photoLive))
        // The shown size: the still may carry its turn as an orientation tag.
        XCTAssertEqual(try asset(live).pixelWidth, liveHeight)
        XCTAssertEqual(try asset(live).pixelHeight, liveWidth)
        try await assertLiveRed(live, at: CGPoint(x: 0.5, y: 0.25))  // left side went to the top
        let turnedAgain = try await edit(live, action: .rotate, includeLive: true, turns: 1)
        XCTAssertEqual(turnedAgain, .success)
        try await assertLiveRed(live, at: CGPoint(x: 0.75, y: 0.5))  // and on to the right
        let liveBack = try await edit(live, action: .restoreOriginal)
        XCTAssertEqual(liveBack, .success)
        try assertLeftSideIsRed(try await PhotoRequests.input(for: asset(live), network: false), red: true)
        #else
        throw XCTSkip("이 테스트는 격리된 시뮬레이터에서만 실행합니다.")
        #endif
    }

    // 16-bit Display P3, left half red and right half blue, like the screenshots that were refused.
    private func deepPNG() throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        var pixels: [UInt8] = []
        for _ in 0..<64 {
            for x in 0..<96 { pixels += x < 48 ? [0xff, 0xff, 0, 0, 0, 0] : [0, 0, 0, 0, 0xff, 0xff] }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: 96, height: 64, bitsPerComponent: 16, bitsPerPixel: 48,
            bytesPerRow: 576, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    // Synthetic stand-ins for what cameras, messengers and downloads put in the library. Each is flipped,
    // checked left against right, and restored: the served photo and the stored original must be exactly what they
    // were before the edit. On import PhotoKit keeps the bytes, except that it adds metadata to a JPEG, whose
    // compressed image data must still be byte for byte the imported one.
    func testCommonPhotoTypesFlipAndRestore() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PHOTOFLIP_LIBRARY_TEST"] == "1" else {
            throw XCTSkip("별도 테스트 시뮬레이터에서 PHOTOFLIP_LIBRARY_TEST=1을 설정하세요.")
        }
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let colour = try halves(srgb, CGImageAlphaInfo.noneSkipLast)
        let opaqueAlpha = try halves(srgb, CGImageAlphaInfo.premultipliedLast)
        let grey = try halves(CGColorSpaceCreateDeviceGray(), CGImageAlphaInfo.none)
        let webP = try XCTUnwrap(Data(base64Encoded: "UklGRiwAAABXRUJQVlA4TB8AAAAvX8APAA8Q+z9N8x8V1LRtwJQ/6Y2gV0T/JwCT8/MAAA=="))
        let palette = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAGAAAABAAQMAAADf+uBNAAAABlBMVEX/AAAAAE1Jzi8uAAAAH0lEQVR42u3HoQEAAAgDIPT/n7XafGA0ChjQjiRJviwJQwF/iJDOoAAAAABJRU5ErkJggg=="))
        let tenBit = try CIContext().heif10Representation(
            of: CIImage(cgImage: colour), colorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)), options: [:])
        // What a recent iPhone takes: Display P3 HEIC with an HDR gain map.
        let gain = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 32))
        let gainMapped = try XCTUnwrap(CIContext().heifRepresentation(
            of: CIImage(cgImage: colour), format: .RGBA8,
            colorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)), options: [.hdrGainMapImage: gain]))
        let progressive: [CFString: Any] = [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]]
        let oldPhone: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 6",
                                             kCGImagePropertyTIFFOrientation: 6]
        ]
        let fixtures: [(name: String, data: Data, needsConsent: Bool, rotated: Bool)] = [
            ("old iPhone JPEG with EXIF rotation", try encoded(colour, .jpeg, oldPhone), false, true),
            ("progressive JPEG without metadata", try encoded(colour, .jpeg, progressive), false, false),
            ("greyscale JPEG", try encoded(grey, .jpeg), false, false),
            ("10-bit SDR HEIC", tenBit, false, false),
            ("recent iPhone HEIC with gain map", gainMapped, false, false),
            ("PNG with an opaque alpha channel", try encoded(opaqueAlpha, .png), true, false),
            ("palette PNG", palette, true, false),
            ("WebP", webP, true, false),
            ("TIFF", try encoded(colour, .tiff), true, false)
        ]
        // One failing type must not hide the others.
        for fixture in fixtures {
            do {
                let id = try await create { $0.addResource(with: .photo, data: fixture.data, options: nil) }
                let before = try await served(id)
                if before != fixture.data { print("\(fixture.name): served \(before.count) bytes, imported \(fixture.data.count)") }
                let importedOriginal = try await originalResource(id)
                for stored in [before, importedOriginal] {
                    if fixture.name.contains("JPEG") {
                        XCTAssertEqual(try compressedImage(stored), try compressedImage(fixture.data), fixture.name)
                    } else {
                        XCTAssertEqual(stored, fixture.data, fixture.name)
                    }
                }
                if fixture.needsConsent {
                    let unasked = try await edit(id, action: .flip)
                    XCTAssertEqual(unasked, .skipped(PhotoEditingService.pngConsentReason), fixture.name)
                }
                let flipped = try await edit(id, action: .flip, includePNG: fixture.needsConsent)
                XCTAssertEqual(flipped, .success, fixture.name)
                guard flipped == .success else { continue }
                let current = try await PhotoRequests.input(for: asset(id), network: false)
                if fixture.rotated {
                    try assertDimensions(current, width: 64, height: 96)
                } else {
                    let sides = try brightness(try XCTUnwrap(current.fullSizeImageURL))
                    let source = try brightness(fixture.data)
                    XCTAssertEqual(sides.left, source.right, accuracy: 40, fixture.name)
                    XCTAssertEqual(sides.right, source.left, accuracy: 40, fixture.name)
                }
                let original = try XCTUnwrap(CGImageSourceCreateWithData(fixture.data as CFData, nil))
                if ImageTransformService.auxiliaryKinds(of: original).contains("HDR") {
                    let saved = try XCTUnwrap(CGImageSourceCreateWithURL(try XCTUnwrap(current.fullSizeImageURL) as CFURL, nil))
                    XCTAssertTrue(ImageTransformService.auxiliaryKinds(of: saved).contains("HDR"), fixture.name)
                }
                let restored = try await edit(id, action: .restoreOriginal)
                XCTAssertEqual(restored, .success, fixture.name)
                let restoredBytes = try await served(id)
                XCTAssertEqual(restoredBytes, before, fixture.name)
                let keptOriginal = try await originalResource(id)
                XCTAssertEqual(keptOriginal, importedOriginal, fixture.name)
            } catch {
                XCTFail("\(fixture.name): \(error)")
            }
        }
        #else
        throw XCTSkip("이 테스트는 격리된 시뮬레이터에서만 실행합니다.")
        #endif
    }

    // Left half bright red, right half dark blue, so the sides differ in colour and in grey.
    private func halves(_ space: CGColorSpace, _ alpha: CGImageAlphaInfo) throws -> CGImage {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: alpha.rawValue))
        for (x, red, blue) in [(0, CGFloat(1), CGFloat(0)), (48, CGFloat(0), CGFloat(0.3))] {
            canvas.setFillColor(CGColor(srgbRed: red, green: 0, blue: blue, alpha: 1))
            canvas.fill(CGRect(x: x, y: 0, width: 48, height: 64))
        }
        return try XCTUnwrap(canvas.makeImage())
    }

    private func encoded(_ image: CGImage, _ type: UTType, _ properties: [CFString: Any] = [:]) throws -> Data {
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func brightness(_ url: URL) throws -> (left: Double, right: Double) {
        try brightness(try Data(contentsOf: url))
    }

    // Sum of the three channels near the middle of each half.
    private func brightness(_ data: Data) throws -> (left: Double, right: Double) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func sum(_ x: Int) throws -> Double {
            let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: image.height / 2, width: 1, height: 1)))
            var pixel = [UInt8](repeating: 0, count: 4)
            try pixel.withUnsafeMutableBytes { buffer in
                let canvas = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                canvas.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])
        }
        return (try sum(image.width / 4), try sum(image.width * 3 / 4))
    }

    // Everything from the first scan on, skipping the header segments where metadata lives.
    private func compressedImage(_ jpeg: Data) throws -> Data {
        let bytes = [UInt8](jpeg)
        var index = 2
        while index + 3 < bytes.count, bytes[index] == 0xFF {
            if bytes[index + 1] == 0xDA { return Data(bytes[index...]) }
            index += 2 + (Int(bytes[index + 2]) << 8) + Int(bytes[index + 3])
        }
        throw PhotoError.input
    }

    private func served(_ id: String) async throws -> Data {
        let input = try await PhotoRequests.input(for: asset(id), network: false)
        return try Data(contentsOf: try XCTUnwrap(input.fullSizeImageURL))
    }

    private func originalResource(_ id: String) async throws -> Data {
        let resource = try XCTUnwrap(PHAssetResource.assetResources(for: try asset(id)).first { $0.type == .photo })
        return try await withCheckedThrowingContinuation { continuation in
            var data = Data()
            PHAssetResourceManager.default().requestData(for: resource, options: nil,
                                                         dataReceivedHandler: { data.append($0) }) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
            }
        }
    }

    // Checks the shown still and the shown movie: red at the given relative point, blue opposite it.
    private func assertLiveRed(_ id: String, at point: CGPoint) async throws {
        let resources = PHAssetResource.assetResources(for: try asset(id))
        for type in [PHAssetResourceType.fullSizePhoto, .fullSizePairedVideo] {
            let resource = try XCTUnwrap(resources.first { $0.type == type })
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(type == .fullSizePhoto ? "jpg" : "mov")
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
            let shown: CGImage
            if type == .fullSizePhoto {
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                shown = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ] as CFDictionary))
            } else {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                shown = try await generator.image(at: .zero).image
            }
            for (sample, red) in [(point, true), (CGPoint(x: 1 - point.x, y: 1 - point.y), false)] {
                let pixel = try color(of: shown, x: Int(sample.x * CGFloat(shown.width)), y: Int(sample.y * CGFloat(shown.height)))
                XCTAssertGreaterThan(Int(pixel[red ? 0 : 2]) - Int(pixel[red ? 2 : 0]), 120, "\(type.rawValue) \(sample)")
            }
        }
    }

    private func color(of image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let canvas = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel
    }

    private func create(_ add: @escaping (PHAssetCreationRequest) -> Void) async throws -> String {
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            add(request)
            identifier = request.placeholderForCreatedAsset?.localIdentifier
        }
        return try XCTUnwrap(identifier)
    }

    // A still and a movie that share one content identifier form a Live Photo.
    private func livePhotoFiles(_ image: CGImage) async throws -> (photo: URL, video: URL) {
        let identifier = UUID().uuidString
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(identifier)
        let photo = base.appendingPathExtension("jpg")
        let video = base.appendingPathExtension("mov")
        let still = try XCTUnwrap(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(still, image, [kCGImagePropertyMakerAppleDictionary as String: ["17": identifier]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(still))

        let writer = try AVAssetWriter(outputURL: video, fileType: .mov)
        let content = AVMutableMetadataItem()
        content.keySpace = .quickTimeMetadata
        content.key = "com.apple.quicktime.content.identifier" as NSString
        content.value = identifier as NSString
        content.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [content]

        let track = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: image.width, AVVideoHeightKey: image.height
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: image.width, kCVPixelBufferHeightKey as String: image.height
        ])
        let timeKey = "com.apple.quicktime.still-image-time"
        var description: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [[
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/" + timeKey,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: "com.apple.metadata.datatype.int8"
            ]] as CFArray, formatDescriptionOut: &description)
        let timed = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        let marker = AVAssetWriterInputMetadataAdaptor(assetWriterInput: timed)
        writer.add(track)
        writer.add(timed)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = timeKey as NSString
        item.value = 0 as NSNumber
        item.dataType = "com.apple.metadata.datatype.int8"
        XCTAssertTrue(marker.append(AVTimedMetadataGroup(
            items: [item], timeRange: CMTimeRange(start: CMTime(value: 15, timescale: 30), duration: CMTime(value: 1, timescale: 30)))))

        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(pixels.pixelBufferPool), &buffer)
        let frame = try XCTUnwrap(buffer)
        CIContext().render(CIImage(cgImage: image), to: frame)
        for number in 0..<30 {
            while !track.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(pixels.append(frame, withPresentationTime: CMTime(value: CMTimeValue(number), timescale: 30)))
        }
        track.markAsFinished()
        timed.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return (photo, video)
    }

    // Photos only reports adjustment data when canHandleAdjustmentData accepts it.
    private func adjustmentData(_ id: String) async throws -> PHAdjustmentData? {
        try await PhotoRequests.input(for: asset(id), network: false, canHandle: { _ in true }).adjustmentData
    }

    private func asset(_ id: String) throws -> PHAsset {
        try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
    }

    private func ids(_ albums: PHFetchResult<PHAssetCollection>) -> Set<String> {
        var result = Set<String>()
        albums.enumerateObjects { album, _, _ in result.insert(album.localIdentifier) }
        return result
    }

    private func edit(_ id: String, action: EditAction, includeLive: Bool = false,
                      includePNG: Bool = false, turns: Int = 0) async throws -> BatchOutcome {
        let preparation = action == .rotate
            ? try await PhotoRotationService.prepare(id: id, turns: turns, quality: 0.98, renderer: ImageTransformService(),
                                                     includeLive: includeLive, includePNG: includePNG, progress: { _ in })
            : try await PhotoEditingService.prepare(id: id, action: action, quality: 0.98,
                                                    renderer: ImageTransformService(), includeLive: includeLive, includePNG: includePNG,
                                                    progress: { _ in })
        switch preparation {
        case .ready(let staged):
            let outcomes = await PhotoEditingService.commit([(id, staged)])
            return try XCTUnwrap(outcomes[id])
        case .skip(let reason): return .skipped(reason)
        }
    }

    private func applyForeignCrop(to asset: PHAsset) async throws {
        let input = try await PhotoRequests.input(for: asset, network: false)
        let url = try XCTUnwrap(input.fullSizeImageURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let full = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let crop = try XCTUnwrap(full.cropping(to: CGRect(x: 12, y: 8, width: 72, height: 48)))
        let output = PHContentEditingOutput(contentEditingInput: input)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            output.renderedContentURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, crop, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: "com.photoflip.tests.crop", formatVersion: "1", data: Data([1])
        )
        let results = await PhotoEditingService.commit([(asset.localIdentifier, PendingEdit(asset: asset, output: output))])
        XCTAssertEqual(results[asset.localIdentifier], .success)
    }

    private func assertDimensions(_ input: PHContentEditingInput, width: Int, height: Int) throws {
        let url = try XCTUnwrap(input.fullSizeImageURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth as String] as? Int, width)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight as String] as? Int, height)
    }

    private func fixtureJPEG() throws -> Data {
        let bytes = NSMutableData()
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func assertLeftSideIsRed(_ input: PHContentEditingInput, red: Bool) throws {
        let url = try XCTUnwrap(input.fullSizeImageURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let full = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let sample = try XCTUnwrap(full.cropping(to: CGRect(x: 15, y: 15, width: 1, height: 1)))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let canvas = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertGreaterThan(pixel[red ? 0 : 2], 200)
        XCTAssertLessThan(pixel[red ? 2 : 0], 40)
    }
}
