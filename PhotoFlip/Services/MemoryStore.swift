// Never import Photos or PhotosUI here: removing a memory must not be able to touch the photo library.
import Combine
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum MemoryError: LocalizedError {
    case unreadableIndex, notAnImage, failed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableIndex: return "추억 목록을 읽을 수 없어 변경하지 않았습니다. 앱을 다시 실행해 주세요."
        case .notAnImage: return "사진으로 열 수 없는 파일이 있어 가져오지 않았습니다."
        case .failed(let reason): return "추억을 저장하지 못했습니다. \(reason)"
        }
    }
}

@MainActor
final class MemoryStore: ObservableObject {
    @Published private(set) var index = MemoryIndex()
    @Published private(set) var loadFailed = false
    @Published private(set) var importing = false
    private nonisolated let directory: URL
    private var running = 0

    init(directory: URL = MemoryStore.defaultDirectory) {
        self.directory = directory
        let file = Self.indexURL(directory)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let saved = try JSONDecoder().decode(MemoryIndex.self, from: Data(contentsOf: file))
            // An index from a newer app must not be rewritten by this one.
            guard saved.version == MemoryIndex().version else { throw MemoryError.unreadableIndex }
            index = saved
            Self.removeOrphans(in: directory, keeping: saved)
        } catch {
            loadFailed = true
        }
    }

    nonisolated static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Memories", directoryHint: .isDirectory)
    }

    static func forLaunch() -> MemoryStore {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-test-memories") { return seeded() }
        #endif
        return MemoryStore()
    }

    nonisolated func url(for photo: MemoryPhoto) -> URL { directory.appending(path: photo.file) }

    func add(files: [URL], year: Int, title: String?) async throws {
        let ordered = MemoryOrder.byName(files) { $0.lastPathComponent }
        try await add(count: ordered.count, year: year, title: title) { position in
            let file = ordered[position]
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            return (try Self.coordinatedRead(file), file.pathExtension)
        }
    }

    func add(data: [Data], year: Int, title: String?) async throws {
        try await add(count: data.count, year: year, title: title) { (data[$0], "") }
    }

    func remove(photoID: String, year: Int) throws {
        var removed: MemoryPhoto?
        try update { removed = $0.remove(photoID: photoID, year: year) }
        // The file goes only after the index without it is on disk.
        if let removed { try? FileManager.default.removeItem(at: url(for: removed)) }
    }

    func move(year: Int, from offsets: IndexSet, to destination: Int) throws {
        try update { $0.move(year: year, from: offsets, to: destination) }
    }

    func setCover(photoID: String, year: Int) throws {
        try update { $0.setCover(photoID: photoID, year: year) }
    }

    func setTitle(_ title: String, year: Int) throws {
        try update { $0.setTitle(title, year: year) }
    }

    nonisolated static func image(at url: URL, maxPixel: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            CGImageSourceCreateWithURL(url as CFURL, nil)
                .flatMap { thumbnail($0, maxPixel: maxPixel) }
                .map { UIImage(cgImage: $0) }
        }.value
    }

    private nonisolated static func thumbnail(_ source: CGImageSource, maxPixel: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary)
    }

    private nonisolated static func indexURL(_ directory: URL) -> URL { directory.appending(path: "index.json") }

    private nonisolated static func save(_ index: MemoryIndex, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: indexURL(directory), options: .atomic)
    }

    // The published index changes only after it has been written.
    private func update(_ change: (inout MemoryIndex) -> Void) throws {
        guard !loadFailed else { throw MemoryError.unreadableIndex }
        var next = index
        change(&next)
        guard next != index else { return }
        do { try Self.save(next, in: directory) } catch { throw MemoryError.failed(error.localizedDescription) }
        index = next
    }

    private func add(count: Int, year: Int, title: String?,
                     load: @escaping @Sendable (Int) throws -> (Data, String)) async throws {
        guard !loadFailed else { throw MemoryError.unreadableIndex }
        running += 1
        importing = true
        defer {
            running -= 1
            importing = running > 0
        }
        let directory = directory
        // With an index on disk from the start, a kill during the first import can be cleaned up too.
        if !FileManager.default.fileExists(atPath: Self.indexURL(directory).path) {
            do { try Self.save(index, in: directory) } catch { throw MemoryError.failed(error.localizedDescription) }
        }
        let photos = try await Task.detached(priority: .userInitiated) {
            try Self.copy(count: count, into: directory, load: load)
        }.value
        do {
            try update { $0.append(photos, year: year, title: title) }
        } catch {
            Self.delete(photos, in: directory)
            throw error
        }
    }

    // Files providers such as iCloud Drive must be read through coordination, which also downloads the file.
    private nonisolated static func coordinatedRead(_ file: URL) throws -> Data {
        var refused: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &refused) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let refused { throw refused }
        return try result.get()
    }

    // A kill between copying and saving the index leaves copies nothing points to. Called only after the
    // index was read, and only for files this store names (a UUID).
    private nonisolated static func removeOrphans(in directory: URL, keeping index: MemoryIndex) {
        let known = Set(index.years.flatMap(\.photos).map(\.file))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where !known.contains(name) && UUID(uuidString: (name as NSString).deletingPathExtension) != nil {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    // All or nothing: a failure removes every file this call wrote.
    private nonisolated static func copy(count: Int, into directory: URL,
                                         load: (Int) throws -> (Data, String)) throws -> [MemoryPhoto] {
        var photos: [MemoryPhoto] = []
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for position in 0..<count {
                try autoreleasepool {
                    let (data, named) = try load(position)
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          thumbnail(source, maxPixel: 16) != nil else { throw MemoryError.notAnImage }
                    let detected = CGImageSourceGetType(source).flatMap { UTType($0 as String)?.preferredFilenameExtension }
                    let id = UUID().uuidString
                    let file = "\(id).\(named.isEmpty ? detected ?? "jpg" : named)"
                    try data.write(to: directory.appending(path: file))
                    photos.append(MemoryPhoto(id: id, file: file))
                }
            }
            return photos
        } catch {
            delete(photos, in: directory)
            throw error as? MemoryError ?? MemoryError.failed(error.localizedDescription)
        }
    }

    private nonisolated static func delete(_ photos: [MemoryPhoto], in directory: URL) {
        for photo in photos { try? FileManager.default.removeItem(at: directory.appending(path: photo.file)) }
    }

    #if DEBUG
    private static func seeded() -> MemoryStore {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let size = CGSize(width: 600, height: 800)
            let photos = try [UIColor.systemPink, .systemTeal, .systemIndigo].map { color in
                let id = UUID().uuidString
                let data = UIGraphicsImageRenderer(size: size).pngData { context in
                    color.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                }
                try data.write(to: directory.appending(path: "\(id).png"))
                return MemoryPhoto(id: id, file: "\(id).png")
            }
            var index = MemoryIndex()
            index.append(photos, year: 2026, title: nil)
            try save(index, in: directory)
        } catch {
            assertionFailure("UI test seed failed: \(error)")
        }
        return MemoryStore(directory: directory)
    }
    #endif
}
