import Photos
import SwiftUI
import UIKit

struct GalleryView: View {
    @ObservedObject var library: PhotoLibraryModel
    @AppStorage("jpegQuality") private var quality = 0.98
    @ScaledMetric(relativeTo: .body) private var minimumTile = 99.0
    @Environment(\.openURL) private var openURL
    @State private var sheet: Sheet?
    @State private var dragMode = false
    @State private var frames: [String: CGRect] = [:]
    @State private var lastDragID: String?
    @State private var dragValue = true

    private enum Sheet: Identifiable {
        case settings, review([PHAsset], EditAction?)
        var id: Int {
            switch self {
            case .settings: 0
            case .review: 1
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.hasAccess {
                    VStack(spacing: 0) {
                        controls
                        if library.access == .limited {
                            Button("접근할 사진 추가", systemImage: "plus.circle") { library.manageLimitedAccess() }
                                .font(.subheadline)
                                .frame(minHeight: 44)
                                .frame(maxWidth: .infinity)
                                .background(Princess.blush)
                        }
                        if library.days.isEmpty {
                            ContentUnavailableView("표시할 사진이 없어요", systemImage: "photo.on.rectangle")
                        } else {
                            gallery
                        }
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) { selectionBar }
                } else {
                    accessView
                }
            }
            .background(Princess.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        Text("🎀").accessibilityHidden(true)
                        Text("PhotoFlip").font(.title3.weight(.semibold)).fontDesign(.rounded)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("설정", systemImage: "gearshape") { sheet = .settings }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("settings")
                }
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-test-no-permission") { return }
            #endif
            await library.authorize()
        }
        .sheet(item: $sheet, onDismiss: showBatchWhenReady) { item in
            switch item {
            case .settings: SettingsView(library: library)
            case .review(let assets, let action):
                ReviewView(assets: assets, action: action, library: library) { confirmed in
                    library.run(action: confirmed, ids: assets.map(\.localIdentifier), quality: quality)
                    sheet = nil
                }
            }
        }
        .sheet(isPresented: $showBatch, onDismiss: { library.report = nil }) {
            BatchView(library: library)
        }
    }

    @State private var showBatch = false

    private func showBatchWhenReady() {
        if sheet == nil && (library.working || library.report != nil) { showBatch = true }
    }

    private var accessView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle).foregroundStyle(Princess.rose).accessibilityHidden(true)
            Text("사진 접근 권한이 필요해요").font(.headline)
            Text("선택한 사진을 사진 보관함에서 편집하려면 읽기 및 쓰기 접근을 허용해 주세요.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(library.access == .notDetermined ? "사진 접근 허용" : "설정 열기") {
                if library.access == .notDetermined { Task { await library.authorize() } }
                else if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(RoseButton())
        }
        .padding(24)
        .frame(maxWidth: 460, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { albumMenu; Spacer(minLength: 8); tools }
            VStack(alignment: .leading, spacing: 0) { albumMenu; tools }
        }
        .padding(.horizontal, 14)
        .background(Princess.paper)
    }

    private var albumMenu: some View {
        Menu {
            Button("모든 사진") { library.setAlbum(nil) }
            ForEach(library.albums, id: \.localIdentifier) { album in
                Button(album.localizedTitle ?? "이름 없는 앨범") { library.setAlbum(album.localIdentifier) }
            }
        } label: {
            Label(library.albumTitle, systemImage: "photo.on.rectangle")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(minHeight: 44)
        }
    }

    private var tools: some View {
        HStack(spacing: 0) {
            Menu {
                Button { library.setSort(newest: true) } label: {
                    if library.newestFirst { Label("최신 촬영순", systemImage: "checkmark") }
                    else { Text("최신 촬영순") }
                }
                Button { library.setSort(newest: false) } label: {
                    if !library.newestFirst { Label("오래된 촬영순", systemImage: "checkmark") }
                    else { Text("오래된 촬영순") }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down").frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("정렬")
            }
            Button {
                dragMode.toggle()
                lastDragID = nil
                if !dragMode { frames = [:] }
            } label: {
                Image(systemName: dragMode ? "hand.draw.fill" : "hand.draw")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(dragMode ? "연속 선택 끄기" : "연속 선택 켜기")
            Menu {
                Button("이 앨범 전체 선택") { library.selectAll() }
                    .disabled(library.allVisibleSelected)
                Button("전체 선택 해제") { library.clearSelection() }
                    .disabled(library.selected.isEmpty)
            } label: {
                Image(systemName: "checklist").frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("전체 선택 관리")
            }
        }
    }

    private var gallery: some View {
        VStack(spacing: 0) {
            if dragMode {
                Text("사진 위를 쓸어 선택하거나 해제하세요. 이동하려면 연속 선택을 꺼 주세요.")
                    .font(.footnote)
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(Princess.blush)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(library.days) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Group {
                                if let date = group.day { Text(date, format: .dateTime.year().month().day()) }
                                else { Text("촬영일 없음") }
                            }
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: min(minimumTile, 160)), spacing: 4)], spacing: 4) {
                                ForEach(group.assets, id: \.localIdentifier) { asset in
                                    let id = asset.localIdentifier
                                    Button { library.toggle(id) } label: {
                                        PhotoTile(asset: asset, selected: library.selected.contains(id), library: library)
                                    }
                                    .buttonStyle(.plain)
                                    .background {
                                        if dragMode {
                                            GeometryReader { proxy in
                                                Color.clear.preference(key: TileFrames.self,
                                                                       value: [id: proxy.frame(in: .named("gallery"))])
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }
            .coordinateSpace(name: "gallery")
            .scrollDisabled(dragMode)
            .onPreferenceChange(TileFrames.self) { frames = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named("gallery"))
                .onChanged { event in
                    guard dragMode else { return }
                    if lastDragID == nil,
                       let first = frames.first(where: { $0.value.contains(event.startLocation) })?.key {
                        dragValue = !library.selected.contains(first)
                        lastDragID = first
                        library.setSelected([first], to: dragValue)
                    }
                    guard let old = lastDragID,
                          let id = frames.first(where: { $0.value.contains(event.location) })?.key,
                          id != old else { return }
                    library.selectRange(from: old, to: id, value: dragValue)
                    lastDragID = id
                }
                .onEnded { _ in lastDragID = nil }, including: dragMode ? .all : .none)
        }
    }

    private var selectionBar: some View {
        VStack(spacing: 7) {
            HStack {
                Label("선택 \(library.selected.count)장", systemImage: "heart.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Princess.rose)
                Spacer()
                if !library.selected.isEmpty {
                    Button("해제") { library.clearSelection() }.frame(minHeight: 44)
                }
                Menu {
                    Button(EditAction.undoFlip.title) { review(.undoFlip) }
                    Button(EditAction.restoreOriginal.title, role: .destructive) { review(.restoreOriginal) }
                } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("되돌리기 및 원본 복원")
                }
                .disabled(library.selected.isEmpty || library.working)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { previewButton; flipButton }
                VStack(spacing: 4) { previewButton; flipButton }
            }
            .disabled(library.selected.isEmpty || library.working)
            .opacity(library.selected.isEmpty ? 0.55 : 1)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .background(Princess.paper.shadow(color: .black.opacity(0.07), radius: 8, y: -2))
    }

    private var previewButton: some View {
        Button("미리보기") { review(nil) }
            .frame(minHeight: 44)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var flipButton: some View {
        Button(EditAction.flip.title, systemImage: "arrow.left.and.right") { review(.flip) }
            .buttonStyle(RoseButton())
    }

    private func review(_ action: EditAction?) {
        let assets = library.selectedAssets()
        if !assets.isEmpty { sheet = .review(assets, action) }
    }
}

private struct TileFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct PhotoTile: View {
    let asset: PHAsset
    let selected: Bool
    @ObservedObject var library: PhotoLibraryModel
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var mirrored = false

    var body: some View {
        GeometryReader { proxy in
            let side = proxy.size.width * displayScale
            let size = CGSize(width: side, height: side)
            ZStack {
                Princess.blush
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                } else {
                    Image(systemName: "photo").foregroundStyle(Princess.rose)
                }
            }
            .task(id: TileKey(revision: library.revision, width: Int(side))) {
                image = nil
                guard side > 0 else { return }
                let loaded = try? await PhotoRequests.image(for: asset, manager: library.images, size: size, contentMode: .aspectFill)
                if !Task.isCancelled { image = loaded }
            }
            .onAppear {
                guard side > 0 else { return }
                library.images.startCachingImages(for: [asset], targetSize: size, contentMode: .aspectFill, options: PhotoRequests.imageOptions())
            }
            .onDisappear {
                guard side > 0 else { return }
                library.images.stopCachingImages(for: [asset], targetSize: size, contentMode: .aspectFill, options: PhotoRequests.imageOptions())
            }
            .task(id: library.revision) {
                mirrored = false
                let value = await library.badge(for: asset)
                if !Task.isCancelled { mirrored = value }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .bottomTrailing) {
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3.weight(.bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Princess.onAccent, Princess.accent)
                    .padding(5)
            }
        }
        .overlay(alignment: .topLeading) {
            if mirrored {
                Image(systemName: "arrow.left.and.right")
                    .font(.caption2.weight(.bold))
                    .padding(5)
                    .background(.regularMaterial, in: Capsule())
                    .padding(4)
            }
        }
        .accessibilityLabel(asset.creationDate.map { "사진, \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "사진")
        .accessibilityValue(mirrored ? "좌우반전됨" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct TileKey: Equatable {
        let revision: Int
        let width: Int
    }
}
