import Foundation

struct MemoryPhoto: Codable, Equatable, Identifiable {
    // Changes only when the shared album already holds the same picture under another id.
    var id: String
    // File name inside the memories folder, never an absolute path: the app container moves on updates.
    let file: String
    // When the photo was added, in seconds since 1970. Missing in indexes from 1.2.
    var added: Double? = nil
}

struct MemoryYear: Codable, Equatable, Identifiable {
    let year: Int
    var title: String
    var coverID: String?
    var photos: [MemoryPhoto]

    var id: Int { year }
    var cover: MemoryPhoto? { photos.first { $0.id == coverID } ?? photos.first }
    static func defaultTitle(_ year: Int) -> String { "우리의 \(year)년" }
}

struct MemoryIndex: Codable, Equatable {
    var version = 1
    var years: [MemoryYear] = []
    // Present once this device has tried to share; missing means the memories stay on the device.
    var sharing: Sharing? = nil

    var visibleYears: [MemoryYear] {
        years.filter { !$0.photos.isEmpty }.sorted { $0.year > $1.year }
    }

    func year(_ year: Int) -> MemoryYear? { years.first { $0.year == year } }

    mutating func append(_ photos: [MemoryPhoto], year: Int, title: String?, fromAlbum: Bool = false) {
        guard !photos.isEmpty else { return }
        if let at = years.firstIndex(where: { $0.year == year }) {
            years[at].photos += photos
        } else {
            years.append(MemoryYear(year: year, title: cleaned(title) ?? MemoryYear.defaultTitle(year),
                                    coverID: nil, photos: photos))
        }
        if !fromAlbum { recordImport(photos, year: year) }
    }

    // Returns the removed photo. A year without photos is dropped.
    @discardableResult
    mutating func remove(photoID: String, year: Int) -> MemoryPhoto? {
        guard let at = years.firstIndex(where: { $0.year == year }),
              let position = years[at].photos.firstIndex(where: { $0.id == photoID }) else { return nil }
        let photo = years[at].photos.remove(at: position)
        if years[at].coverID == photoID { years[at].coverID = nil }
        if years[at].photos.isEmpty { years.remove(at: at) }
        return photo
    }

    // Same meaning as SwiftUI's onMove: the destination counts positions before anything is taken out.
    mutating func move(year: Int, from offsets: IndexSet, to destination: Int) {
        guard let at = years.firstIndex(where: { $0.year == year }) else { return }
        let photos = years[at].photos
        guard offsets.allSatisfy(photos.indices.contains), (0...photos.count).contains(destination) else { return }
        var rest = photos.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        rest.insert(contentsOf: offsets.map { photos[$0] },
                    at: destination - offsets.filter { $0 < destination }.count)
        guard rest != photos else { return }
        years[at].photos = rest
        recordMove(year: year, previous: photos)
    }

    mutating func setCover(photoID: String, year: Int) {
        guard let at = years.firstIndex(where: { $0.year == year }),
              years[at].photos.contains(where: { $0.id == photoID }) else { return }
        years[at].coverID = photoID
    }

    mutating func setTitle(_ title: String, year: Int) {
        guard let at = years.firstIndex(where: { $0.year == year }), let title = cleaned(title) else { return }
        years[at].title = title
    }

    private func cleaned(_ title: String?) -> String? {
        let text = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}

enum MemoryOrder {
    // "추억_2" comes before "추억_10".
    static func byName<Item>(_ items: [Item], name: (Item) -> String) -> [Item] {
        items.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }
}

struct Slideshow: Equatable {
    static let seconds = 4.0

    private(set) var count: Int
    private(set) var index: Int
    private(set) var elapsed = 0.0
    private(set) var isPlaying = true
    private(set) var isFinished = false

    init(count: Int, index: Int = 0) {
        self.count = max(0, count)
        self.index = min(max(0, index), max(0, count - 1))
    }

    mutating func tick(_ delta: Double) {
        guard isPlaying, !isFinished, count > 0 else { return }
        elapsed += delta
        guard elapsed >= Self.seconds else { return }
        if index + 1 < count {
            index += 1
            elapsed = 0
        } else {
            elapsed = Self.seconds
            isFinished = true
            isPlaying = false
        }
    }

    // Moving by hand keeps playing or paused as it was.
    mutating func next() { show(index + 1) }
    mutating func previous() { show(index - 1) }

    mutating func jump(to position: Int) {
        show(position)
        isPlaying = false
    }

    mutating func toggle() {
        if isFinished { restart() } else { isPlaying.toggle() }
    }

    mutating func pause() { isPlaying = false }

    mutating func restart() {
        index = 0
        elapsed = 0
        isFinished = false
        isPlaying = true
    }

    // Filled share of one progress segment.
    func fill(_ segment: Int) -> Double {
        segment < index ? 1 : segment > index ? 0 : min(1, elapsed / Self.seconds)
    }

    private mutating func show(_ position: Int) {
        guard (0..<count).contains(position) else { return }
        if isFinished { isPlaying = true }
        isFinished = false
        index = position
        elapsed = 0
    }
}
