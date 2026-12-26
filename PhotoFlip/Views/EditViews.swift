import Photos
import SwiftUI
import UIKit

struct ReviewView: View {
    let assets: [PHAsset]
    let action: EditAction?
    @ObservedObject var library: PhotoLibraryModel
    let confirm: (EditAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var after = false
    @State private var image: UIImage?
    @State private var failed = false
    @State private var restoreAlert = false
    @State private var submitted = false
    @AppStorage("flipLivePhotos") private var includeLive = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Text("선택한 사진 \(assets.count)장")
                        .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    if action != .restoreOriginal {
                        preview
                        HStack {
                            Button("이전 사진", systemImage: "chevron.left") { index -= 1 }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                                .disabled(index == 0)
                            Spacer()
                            Text("\(index + 1) / \(assets.count)").monospacedDigit()
                            Spacer()
                            Button("다음 사진", systemImage: "chevron.right") { index += 1 }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                                .disabled(index == assets.count - 1)
                        }
                        Picker("반전 비교", selection: $after) {
                            Text("반전 전").tag(false)
                            Text("반전 후").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    Text(message)
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Princess.blush, in: RoundedRectangle(cornerRadius: 14))
                    if action != .restoreOriginal && assets.contains(where: { $0.mediaSubtypes.contains(.photoLive) }) {
                        LiveToggle(isOn: $includeLive)
                    }
                    if let action {
                        Button(action.title) {
                            if action == .restoreOriginal { restoreAlert = true }
                            else { submit(action) }
                        }
                        .buttonStyle(RoseButton())
                        .disabled(submitted || library.working)
                    }
                }
                .padding(16)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Princess.paper.ignoresSafeArea())
            .navigationTitle(action?.title ?? "미리보기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action == nil ? "닫기" : "취소") { dismiss() }
                }
            }
            .alert("최초 원본으로 복원할까요?", isPresented: $restoreAlert) {
                Button("취소", role: .cancel) {}
                Button("원본으로 복원", role: .destructive) { submit(.restoreOriginal) }
            } message: {
                Text("선택한 사진 \(assets.count)장의 좌우반전, 필터, 자르기, 회전 등 모든 편집이 제거될 수 있습니다.")
            }
        }
    }

    private var message: String {
        switch action {
        case .flip: "선택한 기존 사진에 반전을 적용해요. 뽀또포토로 이미 반전한 사진은 건너뜁니다."
        case .undoFlip: "뽀또포토의 최근 좌우반전을 해제하고, 적용 전 사진 방향으로 되돌려요."
        case .restoreOriginal: "최초 원본으로 복원하면 다른 앱과 사진 앱에서 적용한 편집도 제거될 수 있어요."
        case .rotate: ""  // saved from the gallery, never reviewed here
        case nil: "미리보기에서는 사진 보관함이 변경되지 않아요."
        }
    }

    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(Princess.blush)
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .scaleEffect(x: after ? -1 : 1, y: 1)
                    .accessibilityLabel(after ? "반전 후 사진" : "반전 전 사진")
            } else if failed {
                Text("미리보기를 불러오지 못했습니다.").foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
            } else {
                ProgressView("사진을 준비하고 있어요")
            }
        }
        .frame(height: 340)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .task(id: index) {
            let requested = index
            image = nil
            failed = false
            let loaded = try? await PhotoRequests.image(
                for: assets[requested], manager: PHImageManager.default(), size: CGSize(width: 1500, height: 1500)
            )
            guard !Task.isCancelled, index == requested else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    private func submit(_ action: EditAction) {
        guard !submitted, !library.working else { return }
        submitted = true
        confirm(action)
    }
}

private enum ConvertToggle {
    static let title = "PNG·WebP·TIFF 자동 변환 (화질이 조금 줄 수 있어요)"
}

struct BatchView: View {
    @ObservedObject var library: PhotoLibraryModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("flipLivePhotos") private var includeLive = false
    @AppStorage("convertLosslessFormats") private var convertFormats = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: library.working ? "heart.circle" : "heart.circle.fill")
                        .font(.system(size: 48)).foregroundStyle(Princess.rose).accessibilityHidden(true)
                    if library.working {
                        Text(library.cancelling ? "취소를 마무리하고 있어요" : "사진을 편집하고 있어요 ✨")
                            .font(.title3.weight(.semibold))
                        ProgressView(value: Double(library.processed), total: Double(max(1, library.total)))
                        Text("\(library.processed) / \(library.total)장 결과 확정")
                            .monospacedDigit()
                        if let download = library.download {
                            ProgressView(value: download) {
                                Text("iCloud 다운로드 \(download.formatted(.percent.precision(.fractionLength(0))))")
                            }
                        }
                        if library.cancelling {
                            Text("이미 제출한 변경의 결과를 기다리는 중입니다.").font(.footnote)
                        }
                        Button("작업 취소", role: .cancel) { library.cancel() }
                            .frame(minHeight: 44).disabled(library.cancelling)
                    } else if let result = library.report {
                        Text(result.count(.success) == result.entries.count ? "짜잔! 사진 편집이 완료됐어요 💕" : "편집 작업이 끝났어요")
                            .font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        VStack(alignment: .leading, spacing: 10) {
                            row("전체 대상", result.entries.count)
                            row("성공", result.count(.success))
                            row("실패", result.failures)
                            row("건너뜀", result.skipped)
                            row("취소", result.count(.cancelled))
                        }
                        .padding(16)
                        .background(Princess.blush, in: RoundedRectangle(cornerRadius: 16))
                        LazyVStack(spacing: 10) {
                            ForEach(result.entries, id: \.id) { entry in
                                switch entry.outcome {
                                case .failed(let reason): IssueRow(id: entry.id, kind: "실패", reason: reason, library: library)
                                case .skipped(let reason): IssueRow(id: entry.id, kind: "건너뜀", reason: reason, library: library)
                                case .success, .cancelled: EmptyView()
                                }
                            }
                        }
                        if result.entries.contains(where: { $0.outcome == .skipped(PhotoEditingService.pngConsentReason)
                            || $0.outcome == .skipped(PhotoRotationService.pngConsentReason) }) {
                            Toggle(ConvertToggle.title, isOn: $convertFormats)
                        }
                        if result.entries.contains(where: { $0.outcome == .skipped(PhotoEditingService.liveConsentReason)
                            || $0.outcome == .skipped(PhotoRotationService.liveConsentReason) }) {
                            LiveToggle(isOn: $includeLive)
                        }
                        if !library.retryableIDs.isEmpty {
                            Button("실패·건너뜀 \(library.retryableIDs.count)장 다시 시도") {
                                library.retry(includeLive: includeLive, includePNG: convertFormats)
                            }
                            .frame(minHeight: 44)
                        }
                        Button("확인") {
                            library.endSelectionMode()
                            dismiss()
                        }
                        .buttonStyle(RoseButton())
                    }
                }
                .padding(22)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(Princess.paper.ignoresSafeArea())
            .navigationTitle(library.working ? "작업 진행" : "작업 결과")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled(library.working)
    }

    private func row(_ label: String, _ count: Int) -> some View {
        LabeledContent(label, value: "\(count)장").monospacedDigit()
    }
}

private struct LiveToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading) {
                Text("Live Photo 포함")
                Text("움직임은 유지되지만 편집본의 HDR 밝기와 인물 사진의 심도 정보는 사라지거나 줄 수 있어요. 원본 복원은 가능해요.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

private struct IssueRow: View {
    let id: String
    let kind: String
    let reason: String
    let library: PhotoLibraryModel
    @State private var image: UIImage?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Princess.blush
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "photo").foregroundStyle(Princess.rose) }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind).font(.subheadline.weight(.semibold))
                Text(reason).font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .task {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
            image = try? await PhotoRequests.image(for: asset, manager: library.images,
                                                   size: CGSize(width: 168, height: 168), contentMode: .aspectFill)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var library: PhotoLibraryModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("jpegQuality") private var quality = 0.98
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("convertLosslessFormats") private var convertFormats = true

    var body: some View {
        NavigationStack {
            Form {
                Section("사진 접근 권한") {
                    LabeledContent("현재 접근", value: accessLabel)
                    if library.access == .limited {
                        Button("접근할 사진 추가") { library.manageLimitedAccess() }
                    }
                    Button("iOS 설정에서 관리") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Section {
                    Picker("JPEG 화질", selection: $quality) {
                        Text("최고 화질").tag(0.98)
                        Text("높은 화질").tag(0.94)
                    }
                    Picker("화면 모드", selection: $appearance) {
                        Text("시스템 설정").tag("system")
                        Text("라이트").tag("light")
                        Text("다크").tag("dark")
                    }
                } header: {
                    Text("앱 설정")
                } footer: {
                    Text("반전 결과는 픽셀 크기를 유지하고 가능하면 원래 형식(JPEG·HEIC)으로 저장돼요. 화질 설정은 JPEG·HEIC에 적용돼요.")
                }
                Section {
                    Toggle("PNG·WebP·TIFF 자동 변환", isOn: $convertFormats)
                        .accessibilityIdentifier("auto-convert")
                } footer: {
                    Text("이 형식은 그대로 저장할 수 없어요. 켜 두면 8비트는 JPEG, 더 깊은 색은 10비트 HEIC로 바꿔 반전하거나 회전해요. 색 깊이와 화질이 조금 줄 수 있고, 최초 원본 복원은 가능해요.")
                }
                Section("개인정보 및 복원") {
                    Text("이미지는 기기에서 처리해요. iCloud에 있는 사진은 Apple 사진 보관함에서 기기로 내려받을 수 있어요.")
                    Text("커플 공유를 연결하면 추억에 담은 사진의 사본이 서버에 업로드되어 상대 기기와 동기화돼요.")
                        .accessibilityIdentifier("sharing-upload-notice")
                    Text("최초 원본으로 복원하면 자르기, 필터, 회전 등 모든 사진 편집이 제거될 수 있어요.")
                }
                Section("뽀또포토") {
                    LabeledContent("버전", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
                        .accessibilityIdentifier("app-version")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Princess.paper.ignoresSafeArea())
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
    }

    private var accessLabel: String {
        switch library.access {
        case .authorized: "전체 접근"
        case .limited: "제한된 접근"
        case .denied: "접근 거부"
        case .restricted: "시스템에서 제한"
        case .notDetermined: "미설정"
        @unknown default: "확인 필요"
        }
    }
}
