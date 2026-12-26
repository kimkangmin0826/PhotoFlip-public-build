import UIKit
import XCTest
@testable import PhotoFlip

@MainActor
final class MemoryStoreTests: XCTestCase {
    // setUp overrides are nonisolated, so the folder is made here and not there.
    private lazy var root: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }()
    private var directory: URL { root.appending(path: "Memories", directoryHint: .isDirectory) }
    private var indexFile: URL { directory.appending(path: "index.json") }

    private func png(_ color: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
    }

    private func stored() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    func testImportedPhotosSurviveReload() async throws {
        let later = root.appending(path: "추억_10.png")
        let earlier = root.appending(path: "추억_2.png")
        try png(.red).write(to: later)
        try png(.blue).write(to: earlier)
        let store = MemoryStore(directory: directory)
        try await store.add(files: [later, earlier], year: 2026, title: "여름")
        try await store.add(data: [png(.green)], year: 2026, title: nil)

        let reloaded = MemoryStore(directory: directory)
        XCTAssertFalse(reloaded.loadFailed)
        XCTAssertFalse(store.importing)
        XCTAssertEqual(reloaded.index, store.index)
        let photos = try XCTUnwrap(reloaded.index.year(2026)).photos
        XCTAssertEqual(try photos.map { try Data(contentsOf: reloaded.url(for: $0)) },
                       [png(.blue), png(.red), png(.green)])
        XCTAssertTrue(photos.allSatisfy { $0.file.hasSuffix(".png") })
        let image = await MemoryStore.image(at: reloaded.url(for: photos[0]), maxPixel: 10)
        XCTAssertEqual(image?.cgImage?.width, 10)

        try reloaded.remove(photoID: photos[0].id, year: 2026)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reloaded.url(for: photos[0]).path))
        XCTAssertEqual(MemoryStore(directory: directory).index, reloaded.index)
    }

    func testAPhotoThatCannotBeKeptStaysInTheList() async throws {
        let store = MemoryStore(directory: directory)
        try await store.add(data: [png(.red)], year: 2026, title: nil)
        let photo = try XCTUnwrap(store.index.year(2026)?.photos.first)
        try store.link()
        // A file where the folder for removed photos belongs.
        try Data().write(to: directory.appending(path: "Removed"))
        let gone = RemoteState(status: "ok", photos: [RemotePhoto(id: photo.id, year: 2026, position: 1, registered: 0,
                                                                  uploaded: true, deleted: true, stored: false)])
        XCTAssertThrowsError(try store.merge(gone, fetched: []))
        XCTAssertEqual(store.index.year(2026)?.photos, [photo])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: photo).path))
    }

    func testLeftoverCopiesAreRemovedOnlyWithAReadableIndex() async throws {
        let store = MemoryStore(directory: directory)
        do {
            try await store.add(data: [Data("not an image".utf8)], year: 2026, title: nil)
            XCTFail("add must throw")
        } catch {}
        XCTAssertEqual(try stored(), ["index.json"], "the index exists before the first copy")
        try await store.add(data: [png(.red)], year: 2026, title: nil)
        let kept = try stored()
        let leftover = directory.appending(path: "\(UUID().uuidString).png")
        let foreign = directory.appending(path: "notes.txt")
        try png(.blue).write(to: leftover)
        try Data("x".utf8).write(to: foreign)

        XCTAssertEqual(MemoryStore(directory: directory).index, store.index)
        XCTAssertEqual(try stored(), kept.union(["notes.txt"]))

        try png(.blue).write(to: leftover)
        try Data("{broken".utf8).write(to: indexFile)
        XCTAssertTrue(MemoryStore(directory: directory).loadFailed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))
        try FileManager.default.removeItem(at: indexFile)
        _ = MemoryStore(directory: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))
    }

    func testDamagedIndexIsNeverOverwritten() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let damaged = Data("{broken".utf8)
        try damaged.write(to: indexFile)
        let store = MemoryStore(directory: directory)
        XCTAssertTrue(store.loadFailed)
        do {
            try await store.add(data: [png(.red)], year: 2026, title: nil)
            XCTFail("add must throw")
        } catch {
            guard case MemoryError.unreadableIndex = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try store.remove(photoID: "a", year: 2026))
        XCTAssertThrowsError(try store.move(year: 2026, from: IndexSet(integer: 0), to: 0))
        XCTAssertThrowsError(try store.setCover(photoID: "a", year: 2026))
        XCTAssertThrowsError(try store.setTitle("제목", year: 2026))
        XCTAssertEqual(try Data(contentsOf: indexFile), damaged)
        XCTAssertEqual(try stored(), ["index.json"])
    }

    func testFailedImportLeavesNothingBehind() async throws {
        let store = MemoryStore(directory: directory)
        try await store.add(data: [png(.red)], year: 2026, title: nil)
        let index = store.index
        let files = try stored()
        do {
            try await store.add(data: [png(.blue), Data("not an image".utf8)], year: 2026, title: nil)
            XCTFail("add must throw")
        } catch {
            guard case MemoryError.notAnImage = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(store.index, index)
        XCTAssertEqual(try stored(), files)
        XCTAssertFalse(store.importing)
    }
}
