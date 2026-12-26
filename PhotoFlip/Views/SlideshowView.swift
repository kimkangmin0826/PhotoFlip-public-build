import SwiftUI
import UIKit

struct SlideshowView: View {
    @ObservedObject var store: MemoryStore
    let year: Int
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state: Slideshow
    // Only the current and next photo. An empty UIImage marks a file that could not be read.
    @State private var images: [String: UIImage] = [:]
    @State private var managing = false

    @MainActor init(store: MemoryStore, year: Int) {
        self.store = store
        self.year = year
        _state = State(initialValue: Slideshow(count: store.index.year(year)?.photos.count ?? 0))
    }

    private var photos: [MemoryPhoto] { store.index.year(year)?.photos ?? [] }
    private var current: MemoryPhoto? { photos.indices.contains(state.index) ? photos[state.index] : photos.last }
    private var wanted: [MemoryPhoto] { Array(photos.dropFirst(state.index).prefix(2)) }

    var body: some View {
        VStack(spacing: 12) {
            header
            VStack(spacing: 12) {
                photo
                Text("함께라서 행복했던 순간들").font(.subheadline).fontDesign(.rounded)
                controls
            }
            .overlay { if state.isFinished { finished } }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .foregroundStyle(.white)
        .tint(.white)
        .background(Color.black.ignoresSafeArea())
        // Unlike the environment value, this also turns the status bar text light.
        .preferredColorScheme(.dark)
        .task(id: wanted.map(\.id)) { await load() }
        .task { await play() }
        .onAppear { if photos.isEmpty { dismiss() } }
        .onChange(of: photos) { old, new in rebuild(old: old, new: new) }
        .onChange(of: scenePhase) { _, phase in if phase != .active { state.pause() } }
        .onChange(of: state.isPlaying, initial: true) { _, playing in
            UIApplication.shared.isIdleTimerDisabled = playing
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(isPresented: $managing, onDismiss: { if photos.isEmpty { dismiss() } }) {
            MemoryManageView(store: store, year: year) { state.jump(to: $0) }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Color.clear.frame(width: 44, height: 44)
                Text((store.index.year(year)?.title ?? "") + " ♡")
                    .font(.headline).fontDesign(.rounded).lineLimit(1)
                    .frame(maxWidth: .infinity)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("닫기")
                .accessibilityIdentifier("slideshow-close")
            }
            HStack(spacing: 3) {
                if state.count > 30 {
                    ProgressView(value: (Double(state.index) + state.fill(state.index)) / Double(state.count))
                } else {
                    ForEach(0..<state.count, id: \.self) { ProgressView(value: state.fill($0)) }
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var photo: some View {
        ZStack {
            if let current, let image = images[current.id] {
                Group {
                    if image.size == .zero {
                        Label("사진을 열 수 없어요", systemImage: "exclamationmark.triangle")
                    } else {
                        Image(uiImage: image).resizable().scaledToFit()
                            .scaleEffect(reduceMotion ? 1 : 1 + 0.06 * state.elapsed / Slideshow.seconds)
                            .accessibilityLabel("추억 사진")
                    }
                }
                .id(current.id)
                .transition(.opacity)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(.easeInOut(duration: 0.6), value: current?.id)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 30).onEnded { drag in
            guard abs(drag.translation.width) > abs(drag.translation.height) else { return }
            if drag.translation.width < 0 { state.next() } else { state.previous() }
        })
    }

    private var controls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 36) {
                icon("이전 사진", "backward.fill", "slideshow-previous") { state.previous() }
                icon(state.isPlaying ? "일시정지" : "재생", state.isPlaying ? "pause.fill" : "play.fill",
                     "slideshow-toggle") { state.toggle() }
                icon("다음 사진", "forward.fill", "slideshow-next") { state.next() }
            }
            HStack {
                Button("처음부터") { state.restart() }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("slideshow-restart")
                Spacer()
                Text(verbatim: "\(min(state.index + 1, state.count)) / \(state.count)")
                    .monospacedDigit()
                    .accessibilityIdentifier("slideshow-position")
                Spacer()
                Button("사진 모아보기") {
                    state.pause()
                    managing = true
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("slideshow-grid")
            }
            .font(.subheadline)
        }
    }

    private func icon(_ label: String, _ symbol: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title2).frame(width: 52, height: 52)
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private var finished: some View {
        VStack(spacing: 12) {
            Button("다시 보기") { state.restart() }.buttonStyle(RoseButton())
            Button("목록으로") { dismiss() }.buttonStyle(RoseButton())
        }
        .frame(maxWidth: 260)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.7))
    }

    private func load() async {
        let next = wanted
        images = images.filter { key, _ in next.contains { $0.id == key } }
        for photo in next where images[photo.id] == nil {
            let image = await MemoryStore.image(at: store.url(for: photo), maxPixel: 2048)
            if Task.isCancelled { return }
            images[photo.id] = image ?? UIImage()
        }
    }

    private func play() async {
        var last = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(33))
            let now = ContinuousClock.now
            let passed = (now - last).components
            last = now
            // The clock waits for the photo to appear.
            if state.isPlaying, let current, images[current.id] != nil {
                state.tick(min(0.25, Double(passed.seconds) + Double(passed.attoseconds) / 1e18))
            }
        }
    }

    // Stays on the same photo when it still exists, and paused.
    private func rebuild(old: [MemoryPhoto], new: [MemoryPhoto]) {
        guard !new.isEmpty else {
            if managing { managing = false } else { dismiss() }
            return
        }
        let shown = old.indices.contains(state.index) ? old[state.index].id : nil
        state = Slideshow(count: new.count, index: new.firstIndex { $0.id == shown } ?? state.index)
        state.pause()
    }
}

private struct MemoryManageView: View {
    @ObservedObject var store: MemoryStore
    let year: Int
    let jump: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var title = ""
    @State private var removing: MemoryPhoto?
    @State private var failure: String?
    @State private var busy = false

    private var memory: MemoryYear? { store.index.year(year) }
    private var photos: [MemoryPhoto] { memory?.photos ?? [] }

    var body: some View {
        NavigationStack {
            Group {
                if editing { list } else { grid }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("memory-grid")
            .background(Princess.paper.ignoresSafeArea())
            .navigationTitle("사진 모아보기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing ? "완료" : "편집") {
                        title = memory?.title ?? ""
                        editing.toggle()
                    }
                    .disabled(busy)
                }
            }
        }
        .alert("추억에서 뺄까요?", isPresented: Binding(get: { removing != nil },
                                                set: { if !$0 { removing = nil } }),
               presenting: removing) { photo in
            Button("추억에서 빼기", role: .destructive) { attempt { try store.remove(photoID: photo.id, year: year) } }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text(store.index.sharing == nil
                 ? "추억에서만 빠져요. 사진 보관함의 사진은 삭제하거나 바꾸지 않아요."
                 : "커플 공유 중이면 상대의 추억에서도 함께 빠져요. 사진 보관함의 사진은 삭제하거나 바꾸지 않아요.")
        }
        .alert("저장하지 못했어요", isPresented: Binding(get: { failure != nil },
                                                  set: { if !$0 { failure = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 3)], spacing: 3) {
                ForEach(Array(photos.enumerated()), id: \.element.id) { position, photo in
                    Button {
                        jump(position)
                        dismiss()
                    } label: {
                        MemoryThumb(url: store.url(for: photo), maxPixel: 400)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(position + 1)번째 사진")
                }
            }
            .padding(3)
        }
    }

    private var list: some View {
        List {
            Section("제목") {
                HStack {
                    TextField("제목", text: $title)
                    Button("저장") { attempt { try store.setTitle(title, year: year) } }
                        .buttonStyle(.borderless)
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title == memory?.title)
                }
            }
            Section("사진 순서") {
                ForEach(photos) { photo in
                    let cover = photo.id == memory?.cover?.id
                    HStack(spacing: 12) {
                        MemoryThumb(url: store.url(for: photo), maxPixel: 200)
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Button(cover ? "대표 사진" : "대표 사진으로", systemImage: cover ? "star.fill" : "star") {
                            attempt { try store.setCover(photoID: photo.id, year: year) }
                        }
                        .font(.subheadline)
                        .disabled(cover)
                        Spacer(minLength: 0)
                        Button("추억에서 빼기", systemImage: "minus.circle", role: .destructive) { removing = photo }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                }
                .onMove { from, to in attempt { try store.move(year: year, from: from, to: to) } }
            }
        }
        .environment(\.editMode, .constant(.active))
        .disabled(busy)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Text("사진 추가").font(.headline).padding(.top, 8)
                MemoryImportSources(store: store, year: year, title: nil, busy: $busy) {}
            }
            .background(Princess.blush)
        }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { failure = error.localizedDescription }
    }
}
