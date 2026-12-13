import Foundation
import Photos
import UIKit

// PhotoKit does not need to call its completion after a request is cancelled.
final class PhotoRequest<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var cancelRequest: (() -> Void)?
    private var cancelled = false

    func run(_ start: (PhotoRequest<Value>) -> (() -> Void)) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                    return
                }
                self.continuation = continuation
                lock.unlock()

                let cancel = start(self)
                lock.lock()
                if result == nil { cancelRequest = cancel }
                let shouldCancel = cancelled
                lock.unlock()
                if shouldCancel { cancel() }
            }
        } onCancel: {
            self.complete(.failure(CancellationError()), cancelling: true)
        }
    }

    func complete(_ result: Result<Value, Error>, cancelling: Bool = false) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        cancelled = cancelling
        let continuation = self.continuation
        self.continuation = nil
        let cancel = cancelRequest
        cancelRequest = nil
        lock.unlock()
        if cancelling { cancel?() }
        continuation?.resume(with: result)
    }
}

enum PhotoError: LocalizedError {
    case unavailable, input, output, storage, changed, commit, network, interrupted, unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "사진이 없거나 편집 권한이 없습니다."
        case .input: "사진을 읽지 못했습니다. iCloud 연결과 사진 접근 권한을 확인하세요."
        case .output: "편집 이미지의 생성 또는 검증에 실패했습니다."
        case .storage: "편집에 필요한 저장 공간 또는 메모리가 부족합니다."
        case .changed: "처리 중 사진이 변경됐습니다. 새로 확인한 뒤 다시 시도하세요."
        case .commit: "사진 보관함에 저장하지 못했습니다."
        case .network: "iCloud 사진을 가져오지 못했습니다. 네트워크 연결을 확인하세요."
        case .interrupted: "사진 보관함 요청이 중단됐습니다."
        case .unsupported(let reason): reason
        }
    }
    static func fromPhotos(_ error: Error?, fallback: Self) -> Self {
        guard let error else { return fallback }
        let details = error as NSError
        guard details.domain == PHPhotosErrorDomain,
              let code = PHPhotosError.Code(rawValue: details.code) else { return fallback }
        switch code {
        case .networkAccessRequired, .networkError: return .network
        case .notEnoughSpace: return .storage
        case .accessRestricted, .accessUserDenied, .identifierNotFound: return .unavailable
        case .operationInterrupted: return .interrupted
        default: return fallback
        }
    }
}

enum PhotoRequests {
    static func input(for asset: PHAsset, network: Bool,
                      canHandle: @escaping (PHAdjustmentData) -> Bool = { _ in false },
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> PHContentEditingInput {
        try await PhotoRequest<PHContentEditingInput>().run { request in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = network
            options.canHandleAdjustmentData = canHandle
            options.progressHandler = { value, _ in progress(value) }
            let id = asset.requestContentEditingInput(with: options) { input, info in
                if let input { request.complete(.success(input)) }
                else {
                    request.complete(.failure(PhotoError.fromPhotos(info[PHContentEditingInputErrorKey] as? Error, fallback: .input)))
                }
            }
            return { asset.cancelContentEditingInputRequest(id) }
        }
    }

    static func original(for resource: PHAssetResource,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        try await PhotoRequest<Void>().run { request in
            let manager = PHAssetResourceManager.default()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            options.progressHandler = { progress($0) }
            // Drain the original resource so Photos can retrieve it if needed.
            let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { _ in }) { error in
                if let error { request.complete(.failure(PhotoError.fromPhotos(error, fallback: .input))) }
                else { request.complete(.success(())) }
            }
            return { manager.cancelDataRequest(id) }
        }
    }

    static func imageOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return options
    }

    static func image(for asset: PHAsset, manager: PHImageManager, size: CGSize,
                      contentMode: PHImageContentMode = .aspectFit) async throws -> UIImage {
        try await PhotoRequest<UIImage>().run { request in
            let id = manager.requestImage(for: asset, targetSize: size, contentMode: contentMode, options: imageOptions()) { image, info in
                if info?[PHImageCancelledKey] as? Bool == true {
                    request.complete(.failure(CancellationError()))
                } else if let error = info?[PHImageErrorKey] as? Error {
                    request.complete(.failure(PhotoError.fromPhotos(error, fallback: .input)))
                } else if info?[PHImageResultIsDegradedKey] as? Bool != true {
                    if let image { request.complete(.success(image)) }
                    else { request.complete(.failure(PhotoError.input)) }
                }
            }
            return { manager.cancelImageRequest(id) }
        }
    }
}
