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

    private func edit(_ id: String, action: EditAction) async throws -> BatchOutcome {
        switch try await PhotoEditingService.prepare(id: id, action: action, quality: 0.98,
                                                    renderer: ImageTransformService(), progress: { _ in }) {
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
