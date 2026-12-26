// The couple's shared album on Supabase. Never import Photos here.
import Combine
import CryptoKit
import Foundation
import Network
import Security

// The publishable key only opens what row level security allows.
private enum Server {
    static let url = URL(string: "https://uvjgxhqxkkyxetxwoqrr.supabase.co")!
    static let key = "sb_publishable_3teWJq4qcRMBxAuMQ4Dx1w_uh78RNIK"
}

enum SharingError: LocalizedError, Equatable {
    case offline, full, locked, notMember, keychain, failed(Int)

    var errorDescription: String? {
        switch self {
        case .offline: return "서버에 연결할 수 없어요. 인터넷을 확인해 주세요. 사진은 이 기기에 안전하게 있고, 다음에 다시 올려요."
        case .full: return "무료 저장 공간이 가득 찼어요. 새 사진은 이 기기에만 남아요. 요금은 청구되지 않아요. 추억에서 사진을 빼면 다시 올릴 수 있어요."
        case .locked: return "시도가 너무 많았어요. 10분 뒤에 다시 해 주세요."
        case .notMember: return "이 기기의 커플 연결이 해제됐어요."
        case .keychain: return "연결 정보를 안전하게 저장하지 못해 진행하지 않았어요."
        case .failed(let code):
            return code >= 500 ? "공유 서버가 잠시 응답하지 않아요. 나중에 다시 해 주세요. (\(code))"
                : "공유 서버가 요청을 처리하지 못했어요. (\(code))"
        }
    }
}

// This device only: a phone restored from a backup must not take over the other one's seat by itself.
private enum Keychain {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.photoflip.princess.share", kSecAttrAccount: account]
    }

    static func read(_ account: String) -> Data? {
        var found: CFTypeRef?
        var request = query(account)
        request[kSecReturnData] = true
        return SecItemCopyMatching(request as CFDictionary, &found) == errSecSuccess ? found as? Data : nil
    }

    static func write(_ data: Data, _ account: String) throws {
        let values: [CFString: Any] = [kSecValueData: data,
                                       kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SharingError.keychain }
    }
}

private struct Session: Codable {
    var access: String
    var refresh: String
    var expires: Date
}

private struct Reply: Decodable {
    var status: String
    var id: String?
    var uploaded: Bool?
    var code: String?
}

@MainActor
final class SharingModel: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var partner = false
    @Published private(set) var syncing = false
    @Published private(set) var busy = false
    @Published private(set) var code: String?
    @Published var message: String?

    let store: MemoryStore
    private var again = false
    private var refreshing: Task<Session, Error>?
    private var cancel: AnyCancellable?
    private let network = NWPathMonitor()

    init(store: MemoryStore) {
        self.store = store
        cancel = store.changed.sink { [weak self] in self?.sync() }
        // Sends what waited as soon as the connection is back.
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.sync() }
        }
        network.start(queue: .global(qos: .utility))
    }

    // UI tests must never reach the server.
    private var disabled: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-ui-test") }
        #else
        return false
        #endif
    }

    // Shown so that it can be kept somewhere safe for a new phone.
    var recoveryKey: String? { Keychain.read("recovery").map { String(decoding: $0, as: UTF8.self) } }

    // MARK: Pairing

    // The first seat needs a code that only the owner of the server can make.
    func createCouple(ownerCode: String) {
        pair {
            let key = try self.ownKey()
            switch try await self.rpc("create_couple", ["p_hash": Self.hash(key), "p_code": ownerCode]).status {
            case "ok": try await self.invite()
            case "exists": self.message = "이미 연결된 커플이 있어요. 상대가 보여 주는 코드를 입력해 주세요."
            case "not_owner": self.message = "소유자 코드가 맞지 않거나 시간이 지났어요."
            case let other: throw Self.error(other)
            }
        }
    }

    func createCode() { pair { try await self.invite() } }

    private func invite() async throws {
        let reply = try await rpc("create_invite", [:])
        guard reply.status == "ok" else { throw Self.error(reply.status) }
        code = reply.code
    }

    func enter(code: String) {
        pair {
            let key = try self.ownKey()
            switch try await self.rpc("redeem", ["p_code": code, "p_hash": Self.hash(key)]).status {
            case "ok": break
            case "invalid": self.message = "코드가 맞지 않거나 시간이 지났어요. 새 코드를 받아 주세요."
            case "own_code": self.message = "이 기기에서 만든 코드예요. 상대 기기에 입력해 주세요."
            case let other: throw Self.error(other)
            }
        }
    }

    // Takes back this person's seat with the saved recovery key.
    func recover(key typed: String) {
        pair {
            let key = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // This device's own key is saved first and becomes the seat's key.
            let own = try self.ownKey()
            switch try await self.rpc("recover", ["p_key": key, "p_hash": Self.hash(own)]).status {
            case "ok": break
            case "invalid": self.message = "복구 코드가 맞지 않아요."
            case let other: throw Self.error(other)
            }
        }
    }

    private func pair(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy, !disabled else { return }
        busy = true
        message = nil
        Task {
            do {
                try store.link()
                try await work()
            } catch {
                message = error.localizedDescription
            }
            busy = false
            sync()
        }
    }

    private func ownKey() throws -> String {
        if let key = recoveryKey { return key }
        let key = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        // Saved before the server learns its hash, so a lost answer cannot lose it.
        try Keychain.write(Data(key.utf8), "recovery")
        return key
    }

    // MARK: Sync

    // One run at a time; a call during a run asks for one more.
    func sync() {
        guard !disabled, !store.loadFailed else { return }
        // A reinstall lost the list but kept the keychain.
        if store.index.sharing == nil {
            guard recoveryKey != nil, (try? store.link()) != nil else { return }
        }
        guard !syncing else { again = true; return }
        syncing = true
        Task {
            repeat {
                again = false
                do {
                    try await run()
                } catch {
                    message = error.localizedDescription
                }
            } while again
            syncing = false
        }
    }

    private func run() async throws {
        var remote = try await pull()
        guard remote.status == "ok" else {
            connected = false
            code = nil
            return
        }
        connected = true
        // Deletions first, so that adding the same picture again is not swallowed by the old row.
        try await send([.delete])

        var full = false
        var skipped = 0
        for item in store.index.uploads(remote) {
            guard store.index.photoKeys.contains(MemoryIndex.key(item.photo.id)) else { continue }
            // One unreadable or refused photo must not hold back the others.
            guard let file = await store.upload(for: item.photo), file.jpeg.count <= 5_000_000 else {
                skipped += 1
                continue
            }
            let title = store.index.year(item.year)?.title ?? ""
            do {
            let reply = try await rpc("claim_photo", [
                "p_id": item.photo.id, "p_year": item.year, "p_title": title,
                "p_sha": file.sha, "p_size": file.jpeg.count, "p_registered": file.added
            ])
            switch reply.status {
            case "ok":
                guard let id = reply.id, let couple = remote.couple else { throw SharingError.failed(0) }
                try store.adopt(item.photo.id, as: id, year: item.year)
                if reply.uploaded != true { try await put(file.jpeg, id: id, couple: couple) }
            case "deleted":
                try store.discard([item.photo]) { $0.remove(photoID: item.photo.id, year: item.year) }
            case "full":
                full = true
            case let other:
                throw Self.error(other)
            }
            } catch SharingError.failed {
                skipped += 1
            }
            if full { break }
        }

        // Confirm the IDs after claiming, before publishing an order that includes them.
        if store.index.sharing?.outbox.contains(where: { $0.kind == .order }) == true {
            remote = try await pull()
            guard remote.status == "ok" else { connected = false; return }
        }
        // Including a deletion the dedupe step just recorded.
        try await send([.delete, .title, .cover, .order, .seed], registeredIn: remote)

        remote = try await pull()
        guard remote.status == "ok", let couple = remote.couple else { connected = false; return }
        partner = remote.partner == true
        if partner { code = nil }

        // A failure here is retried by whichever device syncs next.
        let dead = (remote.photos ?? []).filter { $0.deleted && $0.stored }.map { "\(couple)/\($0.id).jpg" }
        if !dead.isEmpty {
            _ = try await request("storage/v1/object/memories", method: "DELETE",
                                  body: try JSONSerialization.data(withJSONObject: ["prefixes": dead]))
        }

        var fetched: [(year: Int, photo: MemoryPhoto)] = []
        var failure: Error?
        var missed = 0
        for row in store.index.downloads(remote) {
            do {
                let data = try await request("storage/v1/object/authenticated/memories/\(couple)/\(row.id).jpg", method: "GET")
                fetched.append((row.year, try store.save(download: data, id: row.id, added: row.registered)))
            } catch SharingError.offline {
                failure = SharingError.offline
                break
            } catch SharingError.full {
                failure = SharingError.full
                break
            } catch {
                missed += 1
            }
        }
        // What did arrive is kept.
        try store.merge(remote, fetched: fetched)
        if let failure { throw failure }
        if full { throw SharingError.full }
        message = skipped > 0 ? "사진 \(skipped)장은 올리지 못했어요. 이 기기에는 그대로 있고 다음에 다시 시도해요."
            : missed > 0 ? "사진 \(missed)장은 받지 못했어요. 다음에 다시 시도해요." : nil
    }

    private func send(_ kinds: [SyncOp.Kind], registeredIn remote: RemoteState? = nil) async throws {
        for op in (store.index.sharing?.outbox ?? []).filter({ kinds.contains($0.kind) }) {
            let memory = store.index.year(op.year)
            let cover: Any = memory?.coverID.map { $0 as Any } ?? NSNull()
            var call: (String, [String: Any])?
            switch op.kind {
            case .delete: if let id = op.photoID { call = ("delete_photo", ["p_id": id, "p_year": op.year]) }
            case .title:
                if let memory {
                    guard memory.title.unicodeScalars.count <= 200 else { continue }
                    call = ("set_title", ["p_year": op.year, "p_title": memory.title])
                }
            case .cover: if let id = memory?.coverID { call = ("set_cover", ["p_year": op.year, "p_id": id]) }
            case .order:
                if let memory {
                    guard let remote, !store.index.unregisteredYears(remote).contains(op.year) else { continue }
                    call = ("set_order", ["p_year": op.year, "p_ids": memory.photos.map(\.id)])
                }
            case .seed: if let memory { call = ("seed_year", ["p_year": op.year, "p_title": memory.title, "p_cover": cover]) }
            }
            if let (name, values) = call {
                let reply = try await rpc(name, values)
                // Kept until the photos it refers to are in the album.
                if reply.status == "pending" { continue }
                guard reply.status == "ok" else { throw Self.error(reply.status) }
                // A successful seed may have kept someone else's title. Check it in merge.
                if op.kind == .seed { continue }
            }
            try store.apply { $0.finish(op.id) }
        }
    }

    private func put(_ jpeg: Data, id: String, couple: String) async throws {
        let id = MemoryIndex.key(id)
        var failure: Error?
        do {
            _ = try await request("storage/v1/object/memories/\(couple)/\(id).jpg", method: "POST",
                                  body: jpeg, type: "image/jpeg")
        } catch {
            // "Already there" is also an error; the server is asked what it really has.
            failure = error
        }
        let reply = try await rpc("mark_uploaded", ["p_id": id])
        if reply.status == "missing" { throw failure ?? SharingError.failed(0) }
    }

    private static func error(_ status: String) -> SharingError {
        status == "locked" ? .locked : status == "not_member" ? .notMember : status == "full" ? .full : .failed(0)
    }

    private static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Network

    private func pull() async throws -> RemoteState {
        let data = try await request("rest/v1/rpc/pull", method: "POST", body: Data("{}".utf8))
        let state = try JSONDecoder().decode(RemoteState.self, from: data)
        if state.status == "ok" { connected = true; partner = state.partner == true }
        return state
    }

    private func rpc(_ name: String, _ values: [String: Any]) async throws -> Reply {
        let body = try JSONSerialization.data(withJSONObject: values)
        return try JSONDecoder().decode(Reply.self, from: await request("rest/v1/rpc/\(name)", method: "POST", body: body))
    }

    private func request(_ path: String, method: String, body: Data? = nil,
                         type: String = "application/json") async throws -> Data {
        try await send(path, method: method, body: body, type: type, token: try await session().access)
    }

    private func send(_ path: String, method: String, body: Data?, type: String, token: String?) async throws -> Data {
        var request = URLRequest(url: URL(string: path, relativeTo: Server.url)!)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        request.setValue(Server.key, forHTTPHeaderField: "apikey")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let answer: (Data, URLResponse)
        do { answer = try await URLSession.shared.data(for: request) } catch { throw SharingError.offline }
        let status = (answer.1 as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: return answer.0
        case 402: throw SharingError.full
        case 429: throw SharingError.locked
        // An answer, unlike a lost connection: one refused photo must not stop the others.
        default: throw SharingError.failed(status)
        }
    }

    private func session() async throws -> Session {
        if let refreshing { return try await refreshing.value }
        let task = Task { try await renew() }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func renew() async throws -> Session {
        let saved = Keychain.read("session").flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        if let saved {
            if saved.expires > Date().addingTimeInterval(60) { return saved }
            do {
                return try await token("auth/v1/token?grant_type=refresh_token", ["refresh_token": saved.refresh])
            } catch SharingError.failed(let status) where [400, 401, 403].contains(status) {
                // Only a refused token ends a session; an unreachable or paused server does not.
            }
        }
        let fresh = try await token("auth/v1/signup", [:], keep: false)
        // A dead or lost session: take this device's seat back with its own key.
        if let key = recoveryKey {
            let body = try JSONSerialization.data(withJSONObject: ["p_key": key, "p_hash": Self.hash(key)])
            let data = try await send("rest/v1/rpc/recover", method: "POST", body: body,
                                      type: "application/json", token: fresh.access)
            if try JSONDecoder().decode(Reply.self, from: data).status == "locked" { throw SharingError.locked }
        }
        // Kept only after the seat was asked for, so a lost request is tried again.
        try Keychain.write(try JSONEncoder().encode(fresh), "session")
        return fresh
    }

    private func token(_ path: String, _ values: [String: String], keep: Bool = true) async throws -> Session {
        struct Answer: Decodable { let access_token: String; let refresh_token: String; let expires_in: Double }
        let data = try await send(path, method: "POST", body: try JSONSerialization.data(withJSONObject: values),
                                  type: "application/json", token: nil)
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        let session = Session(access: answer.access_token, refresh: answer.refresh_token,
                              expires: Date().addingTimeInterval(answer.expires_in))
        if keep { try Keychain.write(try JSONEncoder().encode(session), "session") }
        return session
    }
}
