import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MemoriesView: View {
    @ObservedObject var store: MemoryStore
    @ScaledMetric(relativeTo: .headline) private var cardHeight = 240.0
    @State private var opened: Opened?
    @State private var adding = false

    private struct Opened: Identifiable {
        let id: Int
    }

    init(store: MemoryStore) {
        self.store = store
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("우리의 추억").font(.title2.weight(.bold)).fontDesign(.rounded)
                        .accessibilityAddTraits(.isHeader)
                    Text("해마다 모아 둔 사진을 다시 만나요")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if store.loadFailed {
                    Text("저장해 둔 추억을 읽지 못했어요. 사진을 덮어쓰지 않도록 새 추억 추가를 막았어요. 앱을 다시 열어 주세요.")
                        .font(.subheadline)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Princess.blush, in: RoundedRectangle(cornerRadius: 16))
                } else if store.index.visibleYears.isEmpty {
                    Text("아직 담긴 추억이 없어요.\n첫 번째 추억을 추가해 보세요 ♡")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                }
                ForEach(store.index.visibleYears) { card($0) }
                Button("+ 새로운 추억 추가") { adding = true }
                    .buttonStyle(RoseButton())
                    .disabled(store.loadFailed || store.importing)
                    .opacity(store.loadFailed || store.importing ? 0.55 : 1)
                    .accessibilityIdentifier("memory-add")
                SharingRow(model: store.sharing)
            }
            .padding(16)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .background(Princess.paper.ignoresSafeArea())
        .sheet(isPresented: $adding) { MemoryAddView(store: store) }
        .fullScreenCover(item: $opened) { SlideshowView(store: store, year: $0.id) }
        .onAppear { store.sharing.sync() }
    }

    private func card(_ memory: MemoryYear) -> some View {
        let year = String(memory.year)
        return Button { opened = Opened(id: memory.year) } label: {
            ZStack {
                if let cover = memory.cover {
                    MemoryThumb(url: store.url(for: cover), maxPixel: 1200)
                }
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                Image(systemName: "play.fill")
                    .font(.title2)
                    .frame(width: 52, height: 52)
                    .background(.black.opacity(0.45), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(year).font(.caption.weight(.bold))
                    Text(memory.title).font(.headline).lineLimit(1)
                    Text("\(memory.photos.count)장").font(.caption)
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            .foregroundStyle(.white)
            .frame(height: cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(year)년, \(memory.title), 사진 \(memory.photos.count)장, 재생")
        .accessibilityIdentifier("memory-year-\(year)")
    }
}

// Fills whatever size it is given.
struct MemoryThumb: View {
    let url: URL
    let maxPixel: Int
    @State private var image: UIImage?

    var body: some View {
        Princess.blush
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(Princess.rose)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: url) {
                let loaded = await MemoryStore.image(at: url, maxPixel: maxPixel)
                if !Task.isCancelled { image = loaded }
            }
    }
}

// The two ways to add photos. `busy` belongs to the caller so it can block closing meanwhile.
struct MemoryImportSources: View {
    @ObservedObject var store: MemoryStore
    let year: Int
    let title: String?
    @Binding var busy: Bool
    let done: () -> Void
    @State private var importingFiles = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 4) {
            if busy {
                ProgressView("사진을 가져오는 중…").frame(maxWidth: .infinity, minHeight: 92)
            } else {
                Button { importingFiles = true } label: {
                    Label("파일에서 가져오기", systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                PhotosPicker(selection: $picked, selectionBehavior: .ordered, matching: .images) {
                    Label("사진에서 고르기", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
        .buttonStyle(.borderless)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                // The store opens the security scope itself.
                run { try await store.add(files: urls, year: year, title: title) }
            case .failure(let error):
                failure = error.localizedDescription
            }
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            run {
                // One original in memory at a time. The numbered names keep the picked order.
                let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                var files: [URL] = []
                for (position, item) in items.enumerated() {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    let file = folder.appending(path: String(position))
                    try data.write(to: file)
                    files.append(file)
                }
                try await store.add(files: files, year: year, title: title)
            }
        }
        .alert("사진을 가져오지 못했어요", isPresented: Binding(get: { failure != nil },
                                                      set: { if !$0 { failure = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            do {
                try await work()
                busy = false
                done()
            } catch {
                busy = false
                failure = error.localizedDescription
            }
        }
    }
}

private struct MemoryAddView: View {
    @ObservedObject var store: MemoryStore
    @Environment(\.dismiss) private var dismiss
    @State private var year = Calendar(identifier: .gregorian).component(.year, from: Date())
    @State private var title = ""
    @State private var busy = false

    private var years: [Int] {
        let now = Calendar(identifier: .gregorian).component(.year, from: Date())
        return (1970...max(1970, now)).reversed()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("연도", selection: $year) {
                        ForEach(years, id: \.self) { Text(String($0) + "년").tag($0) }
                    }
                    if store.index.year(year) == nil {
                        TextField("제목 (선택)", text: $title)
                    }
                } footer: {
                    if store.index.year(year) != nil { Text("이미 있는 연도라서 그 추억에 사진이 더해져요.") }
                }
                .disabled(busy)
                Section("사진 가져오기") {
                    MemoryImportSources(store: store, year: year, title: title, busy: $busy) { dismiss() }
                }
            }
            .navigationTitle("새로운 추억")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }.disabled(busy)
                }
            }
        }
    }
}
