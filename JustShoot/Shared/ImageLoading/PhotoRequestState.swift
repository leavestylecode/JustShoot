import Photos
import UIKit
import os

/// PhotoKit may deliver before returning its request ID, or after cancellation.
typealias PhotoImageRequestState = PhotoRequestState<UIImage>

final class PhotoRequestState<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value?, Never>?
        var requestID = PHInvalidImageRequestID
        var finished = false
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var isFinished: Bool { state.withLock { $0.finished } }

    func install(_ continuation: CheckedContinuation<Value?, Never>) -> Bool {
        let installed = state.withLock {
            guard !$0.finished else { return false }
            $0.continuation = continuation
            return true
        }
        if !installed { continuation.resume(returning: nil) }
        return installed
    }

    /// Returns true when the caller must cancel this ID immediately.
    func register(_ requestID: PHImageRequestID) -> Bool {
        state.withLock {
            guard !$0.finished else { return $0.cancelled }
            $0.requestID = requestID
            return false
        }
    }

    @discardableResult
    func finish(_ value: Value?) -> Bool {
        let result = state.withLock { state -> (Bool, CheckedContinuation<Value?, Never>?) in
            guard !state.finished else { return (false, nil) }
            state.finished = true
            let continuation = state.continuation
            state.continuation = nil
            return (true, continuation)
        }
        result.1?.resume(returning: value)
        return result.0
    }

    func cancel() -> (didFinish: Bool, requestID: PHImageRequestID) {
        let result = state.withLock { state -> (Bool, PHImageRequestID, CheckedContinuation<Value?, Never>?) in
            guard !state.finished else { return (false, PHInvalidImageRequestID, nil) }
            state.finished = true
            state.cancelled = true
            let continuation = state.continuation
            state.continuation = nil
            return (true, state.requestID, continuation)
        }
        result.2?.resume(returning: nil)
        return (result.0, result.1)
    }
}

enum PhotoKitImageRequest {
    private static let registrationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.justshoot.photo-image-requests"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    private static let fastRegistrationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.justshoot.photo-fast-grid-requests"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 8
        return queue
    }()

    static func display(primary: @escaping @Sendable () async -> UIImage?,
                        recoveryDelay: Duration = .seconds(1),
                        localStill: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return await withTaskGroup(of: UIImage?.self) { group in
            group.addTask(operation: primary)
            group.addTask {
                // Give the optimized derivative the first chance. Keep an iCloud
                // request alive while trying the current file already on this device.
                guard (try? await Task.sleep(for: recoveryDelay)) != nil, !Task.isCancelled else { return nil }
                return await localStill()
            }
            while let result = await group.next() {
                if let result, !Task.isCancelled {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    static func perform<Value: Sendable>(span: DiagnosticSpan?, timeout: TimeInterval = 12,
        acceptsDegradedResult: Bool = false,
        fastQueue: Bool = false,
        onDegraded: (@Sendable (Value) -> Void)? = nil,
        cancel: @escaping @Sendable (PHImageRequestID) -> Void,
        start: @escaping @Sendable (@escaping (Value?, [AnyHashable: Any]?) -> Void) -> PHImageRequestID) async -> Value? {
        let state = PhotoRequestState<Value>()
        let cancelRequest: @Sendable (String) -> Void = { status in
            let cancellation = state.cancel()
            if cancellation.requestID != PHInvalidImageRequestID {
                DispatchQueue.global(qos: .utility).async { cancel(cancellation.requestID) }
            }
            if cancellation.didFinish, let span {
                let fields = status == "timeout" ? "authorization=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)" : ""
                span.end(status, fields)
            }
        }
        let timeoutTask = Task(priority: .utility) {
            guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
            cancelRequest("timeout")
        }
        defer { timeoutTask.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard state.install(continuation) else { return }
                // An async PhotoKit request can still block while registering.
                // Keep registration outside the continuation so a timeout can release the waiter.
                let targetQueue = fastQueue ? fastRegistrationQueue : registrationQueue
                targetQueue.addOperation {
                    guard !state.isFinished else { return }
                    let requestID = start { value, info in
                        let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                        let error = info?[PHImageErrorKey] as? NSError
                        if !acceptsDegradedResult, !cancelled, error == nil,
                           (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                            if let value, !state.isFinished { onDegraded?(value) }
                            return
                        }
                        let result = cancelled || error != nil ? nil : value
                        guard state.finish(result) else { return }
                        span?.end(cancelled ? "cancelled" : error != nil ? "error" : value == nil ? "empty" : "ok",
                                  error.map { Diagnostics.errorFields($0) } ?? "")
                    }
                    if state.register(requestID), requestID != PHInvalidImageRequestID { cancel(requestID) }
                }
            }
        } onCancel: {
            cancelRequest("cancelled")
        }
    }
}
