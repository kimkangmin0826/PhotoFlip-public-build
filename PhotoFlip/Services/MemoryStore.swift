// Never import Photos or PhotosUI here: removing a memory must not be able to touch the photo library.
import Combine
import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum MemoryError: LocalizedError {
    case unreadableIndex, notAnImage, diskFull, failed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableIndex: return "추억 목록을 읽을 수 없어 변경하지 않았습니다. 앱을 다시 실행해 주세요."
        case .notAnImage: return "사진으로 열 수 없는 파일이 있어 가져오지 않았습니다."
        case .diskFull: return "기기 저장 공간이 부족해요."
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
    // Fires after a change the person made, not after one that came from the shared album.
    let changed = PassthroughSubject<Void, Never>()
    private(set) lazy var sharing = SharingModel(store: self)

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
        try update {
            removed = $0.remove(photoID: photoID, year: year)
            if removed != nil { $0.record(.delete, year: year, photoID: photoID) }
        }
        // The file goes only after the index without it is on disk.
        if let removed { try? FileManager.default.removeItem(at: url(for: removed)) }
        changed.send()
    }

    func move(year: Int, from offsets: IndexSet, to destination: Int) throws {
        try update {
            $0.move(year: year, from: offsets, to: destination)
            $0.record(.order, year: year)
        }
        changed.send()
    }

    func setCover(photoID: String, year: Int) throws {
        try update {
            $0.setCover(photoID: photoID, year: year)
            $0.record(.cover, year: year)
        }
        changed.send()
    }

    func setTitle(_ title: String, year: Int) throws {
        try update {
            $0.setTitle(title, year: year)
            $0.record(.title, year: year)
        }
        changed.send()
    }

    // MARK: Sharing

    // Keeps one copy of the list as it was before it was first shared.
    func link() throws {
        guard index.sharing == nil else { return }
        let file = Self.indexURL(directory)
        let backup = directory.appending(path: "index.before-sharing.json")
        if FileManager.default.fileExists(atPath: file.path), !FileManager.default.fileExists(atPath: backup.path) {
            do { try FileManager.default.copyItem(at: file, to: backup) } catch { throw MemoryError.failed(error.localizedDescription) }
        }
        try update { $0.link() }
    }

    func apply(_ change: (inout MemoryIndex) -> Void) throws { try update(change) }

    // Writes a photo from the shared album. It shows up once a merge adds it to the index.
    func save(download data: Data, id: String, added: Double) throws -> MemoryPhoto {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              Self.thumbnail(source, maxPixel: 16) != nil else { throw MemoryError.notAnImage }
        let file = "\(id).jpg"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(path: file), options: .atomic)
        } catch CocoaError.fileWriteOutOfSpace {
            throw MemoryError.diskFull
        } catch {
            throw MemoryError.failed(error.localizedDescription)
        }
        return MemoryPhoto(id: id, file: file, added: added)
    }

    func merge(_ remote: RemoteState, fetched: [(year: Int, photo: MemoryPhoto)]) throws {
        var preview = index
        try discard(preview.merge(remote, fetched: [])) { _ = $0.merge(remote, fetched: fetched) }
    }

    func adopt(_ old: String, as new: String, year: Int) throws {
        var preview = index
        try discard(preview.adopt(old, as: new, year: year)) { _ = $0.adopt(old, as: new, year: year) }
    }

    // What leaves the list without this person asking stays on this device for 30 days, in case it was a mistake.
    // The copy is made first and the original erased last, so that stopping anywhere loses nothing.
    func discard(_ photos: [MemoryPhoto], _ change: (inout MemoryIndex) -> Void) throws {
        let trash = directory.appending(path: "Removed", directoryHint: .isDirectory)
        let files = FileManager.default
        do {
            for photo in photos {
                let source = url(for: photo)
                guard files.fileExists(atPath: source.path) else { continue }
                try files.createDirectory(at: trash, withIntermediateDirectories: true)
                let target = trash.appending(path: photo.file)
                if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
                try files.copyItem(at: source, to: target)
                // A copy keeps the old date, which would make it look 30 days old.
                try files.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            }
        } catch {
            throw MemoryError.failed(error.localizedDescription)
        }
        try update(change)
        let listed = Set(index.years.flatMap(\.photos).map(\.file))
        for photo in photos where !listed.contains(photo.file) { try? files.removeItem(at: url(for: photo)) }
        for old in (try? files.contentsOfDirectory(at: trash, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date < Date().addingTimeInterval(-30 * 86_400) { try? files.removeItem(at: old) }
        }
    }

    // The upload copy: longest side 2048, and the hash of the untouched original for duplicate checks.
    nonisolated func upload(for photo: MemoryPhoto) async -> (jpeg: Data, sha: String, added: Double)? {
        let file = url(for: photo)
        return await Task.detached(priority: .utility) {
            guard let original = try? Data(contentsOf: file),
                  let source = CGImageSourceCreateWithData(original as CFData, nil),
                  let image = Self.thumbnail(source, maxPixel: 2048),
                  let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) else { return nil }
            let sha = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return (jpeg, sha, photo.added ?? (created ?? Date()).timeIntervalSince1970)
        }.value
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
            try update {
                let isNew = $0.year(year) == nil
                $0.append(photos, year: year, title: title)
                // Keeps the chosen title until the album has this year.
                if isNew { $0.record(.seed, year: year) }
            }
            changed.send()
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
                    photos.append(MemoryPhoto(id: id, file: file, added: Date().timeIntervalSince1970))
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
