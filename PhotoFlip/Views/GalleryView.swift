import Photos
import SwiftUI
import UIKit

struct GalleryView: View {
    @ObservedObject var library: PhotoLibraryModel
    @AppStorage("jpegQuality") private var quality = 0.98
    @AppStorage("flipLivePhotos") private var includeLive = false
    @AppStorage("convertLosslessFormats") private var convertFormats = true
    @ScaledMetric(relativeTo: .body) private var minimumTile = 99.0
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?
    @StateObject private var memories = MemoryStore.forLaunch()
    // Only the content under the shared header changes; the app starts on the gallery.
    @State private var showingMemories = false
    // Never persisted: every launch starts in viewing mode.
    @State private var selecting = false
    @State private var viewing: ViewerStart?
    @State private var confirmingDelete = false
    @State private var deleteFailure: String?

    private struct ViewerStart: Identifiable {
        let id = UUID()
        let ids: [String]
        let index: Int
    }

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
            ZStack {
              // The gallery stays alive underneath so that its scroll position survives.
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
                        if selecting { selectionBar }
                    }
                } else {
                    accessView
                }
              }
              .opacity(showingMemories ? 0 : 1)
              .allowsHitTesting(!showingMemories)
              .accessibilityHidden(showingMemories)
              if showingMemories {
                  MemoriesView(store: memories).transition(.opacity)
              }
            }
            .animation(.easeInOut(duration: 0.2), value: showingMemories)
            .background(Princess.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { memoriesButton }
                ToolbarItem(placement: .principal) {
                    Button { showingMemories = false } label: {
                        HStack(spacing: 7) {
                            Text("🎀").accessibilityHidden(true)
                            Text("뽀또포토").font(.title3.weight(.semibold)).fontDesign(.rounded)
                        }
                        .foregroundStyle(Color.primary)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .accessibilityHint("사진 갤러리로 돌아가요")
                    .accessibilityIdentifier("home-title")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("설정", systemImage: "gearshape") { sheet = .settings }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("settings")
                }
            }
        }
        .task { memories.sharing.sync() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { memories.sharing.sync() } }
        .onChange(of: library.selectionExits) {
            // Turns still waiting keep the mode, so that reading a result never drops them.
            selecting = !library.turns.isEmpty
            library.clearSelection()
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
                    library.run(action: confirmed, ids: assets.map(\.localIdentifier), quality: quality,
                                includeLive: includeLive, includePNG: convertFormats)
                    sheet = nil
                }
            }
        }
        .fullScreenCover(item: $viewing) { start in
            PhotoViewer(library: library, ids: start.ids, index: start.index)
        }
        .alert(DeleteNotice.title(library.selected.count), isPresented: $confirmingDelete) {
            Button("삭제", role: .destructive) { deleteSelected() }
            Button("취소", role: .cancel) {}
        } message: {
            Text(DeleteNotice.message)
        }
        .alert("삭제하지 못했어요", isPresented: Binding(get: { deleteFailure != nil },
                                                  set: { if !$0 { deleteFailure = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(deleteFailure ?? "")
        }
        .sheet(isPresented: $showBatch, onDismiss: { library.report = nil }) {
            BatchView(library: library)
        }
    }

    private var memoriesButton: some View {
        Button { showingMemories = true } label: {
            HStack(spacing: 3) {
                Image(systemName: showingMemories ? "heart.fill" : "heart").accessibilityHidden(true)
                Text("추억")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(showingMemories ? Princess.onAccent : Princess.rose)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(showingMemories ? Princess.accent : Color.clear, in: Capsule())
            .fixedSize()
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityAddTraits(showingMemories ? .isSelected : [])
        .accessibilityIdentifier("memories-tab")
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
                if selecting { library.rotateSelected() } else { selecting = true }
            } label: {
                Image(systemName: "rotate.right").frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("90도 회전")
            }
            .disabled(library.working || (selecting && library.selected.isEmpty))
            Button {
                selecting.toggle()
                // Leaving the mode drops the selection, so the next time starts from nothing.
                if !selecting {
                    library.clearSelection()
                    library.clearTurns()
                }
            } label: {
                Image(systemName: selecting ? "hand.draw.fill" : "hand.draw")
                    .foregroundStyle(selecting ? Princess.onAccent : Color.secondary)
                    .frame(width: 36, height: 36)
                    .background(selecting ? Princess.accent : Color.clear, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(selecting ? "선택 모드 끄기" : "선택 모드 켜기")
            if selecting { selectionMenu }
        }
    }

    private var selectionMenu: some View {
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

    private var gallery: some View {
        VStack(spacing: 0) {
            if selecting {
                Text("옆으로 쓸기 시작하면 어느 방향으로든 이어서 선택하거나 해제해요. 위아래로 쓸면 스크롤돼요.")
                    .font(.footnote)
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(Princess.blush)
            }
            PhotoGrid(library: library, days: library.days, selected: library.selected,
                      version: library.gridVersion, minimumTile: min(minimumTile, 160), selecting: selecting,
                      turns: library.turns, show: showViewer)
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
                Button("삭제", systemImage: "trash") { confirmingDelete = true }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(library.selected.isEmpty || library.working || library.deleting)
                    .accessibilityIdentifier("delete-selected")
                Menu {
                    Button(EditAction.undoFlip.title) { review(.undoFlip) }
                    Button(EditAction.restoreOriginal.title, role: .destructive) { review(.restoreOriginal) }
                } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("되돌리기 및 원본 복원")
                }
                .disabled(library.selected.isEmpty || library.working)
            }
            if !library.turns.isEmpty {
                HStack {
                    Button("회전 취소") { library.clearTurns() }.frame(minHeight: 44)
                    Spacer()
                    Button("회전 저장 \(library.turns.count)장", systemImage: "rotate.right") { saveTurns() }
                        .buttonStyle(RoseButton())
                }
                .disabled(library.working)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { previewButton; flipButton }
                VStack(spacing: 4) { previewButton; flipButton }
            }
            .disabled(library.selected.isEmpty || library.working)
            .opacity(library.selected.isEmpty ? 0.55 : 1)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .background {
            Princess.paper.shadow(color: .black.opacity(0.07), radius: 8, y: -2)
                .ignoresSafeArea(edges: .bottom)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("selection-bar")
    }

    private func saveTurns() {
        library.run(action: .rotate, ids: Array(library.turns.keys), quality: quality,
                    includeLive: includeLive, includePNG: convertFormats)
        showBatch = library.working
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

    private func showViewer(_ id: String) {
        let ids = library.viewerIDs
        if let index = ids.firstIndex(of: id) { viewing = ViewerStart(ids: ids, index: index) }
    }

    private func deleteSelected() {
        let ids = library.selectedAssets().map(\.localIdentifier)
        Task {
            if case .failed(let reason) = await library.delete(ids) { deleteFailure = reason }
        }
    }

    private func review(_ action: EditAction?) {
        let assets = library.selectedAssets()
        if !assets.isEmpty { sheet = .review(assets, action) }
    }
}

struct PhotoTile: View {
    let asset: PHAsset
    let selected: Bool
    var turns = 0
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
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .rotationEffect(.degrees(Double(turns) * 90))
                        .clipped()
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
        .accessibilityValue([mirrored ? "좌우반전됨" : "", turns == 0 ? "" : "\(turns * 90)도 회전 미리보기"]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct TileKey: Equatable {
        let revision: Int
        let width: Int
    }
}
