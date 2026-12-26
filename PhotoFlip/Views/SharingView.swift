import SwiftUI
import UIKit

// The entry on the memories screen, with whatever the last sync had to say.
struct SharingRow: View {
    @ObservedObject var model: SharingModel
    @State private var open = false

    var body: some View {
        VStack(spacing: 4) {
            Button { open = true } label: {
                Label(model.syncing ? "동기화 중…" : model.connected ? "커플 공유" : "커플 연결하기",
                      systemImage: "heart.circle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("sharing-open")
            if let message = model.message {
                Text(message).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .sheet(isPresented: $open) { SharingView(model: model, store: model.store) }
    }
}

private struct SharingView: View {
    @ObservedObject var model: SharingModel
    @ObservedObject var store: MemoryStore
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State private var recovery = ""
    @State private var owner = ""
    @State private var replacing = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                if let message = model.message {
                    Section { Text(message).foregroundStyle(Princess.rose) }
                }
                if let code = model.code {
                    Section {
                        Text(code).font(.largeTitle.monospaced().weight(.bold))
                            .frame(maxWidth: .infinity)
                            .textSelection(.enabled)
                    } header: {
                        Text("상대 기기에 입력할 코드")
                    } footer: {
                        Text("10분 동안 한 번만 쓸 수 있어요. 상대 말고는 알려 주지 마세요.")
                    }
                }
                if model.connected { connectedSections } else { pairingSections }
            }
            .disabled(model.busy)
            .navigationTitle("커플 공유")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } } }
            .onAppear { model.sync() }
            .alert("상대 기기를 새로 연결할까요?", isPresented: $replacing) {
                Button("코드 만들기") { model.createCode() }
                Button("취소", role: .cancel) {}
            } message: {
                Text("새 기기에 코드를 입력하면 지금 연결된 상대 기기는 연결이 해제돼요. 상대가 앱을 지웠거나 기기를 바꿨을 때만 사용하세요.")
            }
        }
    }

    @ViewBuilder private var connectedSections: some View {
        ForEach(store.index.titleConflicts) { conflict in
            if let local = store.index.year(conflict.year), let shared = conflict.sharedTitle {
                Section("\(conflict.year)년 추억 제목 선택") {
                    Text("이 기기 · \(local.title)")
                    Text("공유 앨범 · \(shared)")
                    if local.title.unicodeScalars.count <= 200 {
                        Button("이 기기 제목을 두 사람에게 적용") { resolveTitle(conflict.year, keepLocal: true) }
                    } else {
                        Text("이 기기 제목을 공유하려면 추억에서 200자 이하로 줄여 주세요.")
                    }
                    Button("공유 앨범 제목 사용") { resolveTitle(conflict.year, keepLocal: false) }
                }
            }
        }
        Section {
            Label(model.partner ? "두 사람이 연결됐어요" : "상대를 기다리고 있어요",
                  systemImage: model.partner ? "heart.fill" : "hourglass")
            Button(model.syncing ? "동기화 중…" : "지금 동기화") { model.sync() }
                .disabled(model.syncing)
            Button(model.partner ? "상대 기기 새로 연결" : "연결 코드 만들기") {
                if model.partner { replacing = true } else { model.createCode() }
            }
        } footer: {
            Text("추억에 담은 사진은 두 사람에게 함께 보이고, 한쪽에서 빼면 양쪽에서 빠져요. 상대에게는 긴 변 2048픽셀로 줄인 사진이 전달돼요.")
        }
        if let key = model.recoveryKey {
            Section {
                Button(copied ? "복사했어요" : "내 복구 코드 복사") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": key]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                    copied = true
                }
            } footer: {
                Text("기기를 바꾸거나 연결이 끊기면 필요해요. 새 기기에서 쓰면 코드가 바뀌니 다시 저장하세요. 메모 앱처럼 안전한 곳에 붙여 넣어 두고 다른 사람에게 보여 주지 마세요.")
            }
        }
    }

    private func resolveTitle(_ year: Int, keepLocal: Bool) {
        do {
            try store.apply { $0.resolveTitle(year: year, keepLocal: keepLocal) }
            model.sync()
        } catch {
            model.message = error.localizedDescription
        }
    }

    @ViewBuilder private var pairingSections: some View {
        Section("상대가 보여 주는 코드 입력") {
            TextField("8자리 코드", text: $typed)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("연결하기") { model.enter(code: typed) }.disabled(typed.isEmpty)
        }
        Section {
            SecureField("소유자 코드", text: $owner)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("커플 처음 만들기") { model.createCouple(ownerCode: owner) }.disabled(owner.isEmpty)
        } header: {
            Text("처음 설정 (한 번만)")
        } footer: {
            Text("서버를 만든 사람이 받은 소유자 코드가 필요해요. 상대는 위에 8자리 코드만 입력하면 돼요.")
        }
        Section("복구 코드로 다시 연결") {
            TextField("복구 코드", text: $recovery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("다시 연결") { model.recover(key: recovery) }.disabled(recovery.isEmpty)
            if let key = model.recoveryKey {
                Button("이 기기에 저장된 코드로 다시 연결") { model.recover(key: key) }
            }
        }
    }
}
