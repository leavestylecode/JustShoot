import XCTest
import Photos
import UIKit
@testable import JustShoot

final class PhotoImageRequestStateTests: XCTestCase {
    func testFastThumbnailCanFinishWithPhotoKitsOnlyImage() async {
        let image = UIImage()
        let result = await PhotoKitImageRequest.perform(span: nil, acceptsDegradedResult: true, cancel: { _ in }) {
            handler in
            handler(image, [PHImageResultIsDegradedKey: true])
            return 42
        }
        XCTAssertTrue(result === image)
    }

    func testStalledDerivativeRecoversFromCurrentFileAndCancelsPhotoKit() async {
        let started = expectation(description: "Derivative request registered")
        let cancelled = expectation(description: "Stalled request cancelled")
        let localImage = UIImage()
        let result = await PhotoKitImageRequest.display(primary: {
            await PhotoKitImageRequest.perform(span: nil, cancel: { id in
                XCTAssertEqual(id, 42)
                cancelled.fulfill()
            }) { handler in
                started.fulfill()
                handler(UIImage(), [PHImageResultIsDegradedKey: true])
                return 42
            }
        }, recoveryDelay: .zero, localStill: {
            let registration = await XCTWaiter.fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(registration, .completed)
            return localImage
        })
        XCTAssertTrue(result === localImage)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testAvailableDerivativeSkipsTheFileFallback() async {
        let derivative = UIImage()
        let result = await PhotoKitImageRequest.display(primary: { derivative }, recoveryDelay: .seconds(60), localStill: {
            XCTFail("A ready derivative should cancel file recovery")
            return nil
        })
        XCTAssertTrue(result === derivative)
    }

    func testUnavailableFileDoesNotCancelTheDerivative() async {
        let state = PhotoImageRequestState()
        let derivative = UIImage()
        let ready = expectation(description: "Derivative request started")
        let needsDownload = expectation(description: "Current file is not local")
        let load = Task {
            await PhotoKitImageRequest.display(primary: {
                await withCheckedContinuation { continuation in
                    if state.install(continuation) { ready.fulfill() }
                }
            }, recoveryDelay: .zero, localStill: {
                needsDownload.fulfill()
                return nil
            })
        }
        await fulfillment(of: [ready, needsDownload], timeout: 2)
        XCTAssertTrue(state.finish(derivative))
        let result = await load.value
        XCTAssertTrue(result === derivative)
    }

    func testTimeoutReleasesWaiterBeforePhotoKitReturnsItsRequestID() async {
        let releaseRegistration = DispatchSemaphore(value: 0)
        let started = expectation(description: "PhotoKit entered registration")
        let cancelled = expectation(description: "Late request ID cancelled")
        let request = Task {
            await PhotoKitImageRequest.perform(span: nil, timeout: 0.5, cancel: { id in
                XCTAssertEqual(id, 42)
                cancelled.fulfill()
            }) { (_: @escaping (UIImage?, [AnyHashable: Any]?) -> Void) in
                started.fulfill()
                _ = releaseRegistration.wait(timeout: .now() + 5)
                return 42
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let returnedBeforeRegistration = expectation(description: "Timeout returns without waiting for registration")
        let waiter = Task {
            let result = await request.value
            XCTAssertNil(result)
            returnedBeforeRegistration.fulfill()
        }
        await fulfillment(of: [returnedBeforeRegistration], timeout: 2)
        releaseRegistration.signal()
        await waiter.value
        await fulfillment(of: [cancelled], timeout: 2)
    }

    @MainActor
    func testSuccessfulImageIsDeliveredAndLateCancellationCannotReplaceIt() async {
        let state = PhotoImageRequestState()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let result = await withCheckedContinuation { continuation in
            XCTAssertTrue(state.install(continuation))
            XCTAssertFalse(state.register(42))
            XCTAssertTrue(state.finish(image))
            XCTAssertFalse(state.cancel().didFinish)
            XCTAssertFalse(state.finish(nil))
        }
        XCTAssertTrue(result === image)
    }

    func testCancellationBeforeContinuationInstallationDoesNotHang() async {
        let state = PhotoImageRequestState()
        XCTAssertTrue(state.cancel().didFinish)
        let result = await withCheckedContinuation { continuation in
            XCTAssertFalse(state.install(continuation))
        }
        XCTAssertNil(result)
        XCTAssertTrue(state.register(42))
    }

    func testCancellationBeforeRequestIDCancelsTheLateIDAndIgnoresCallback() async {
        let state = PhotoImageRequestState()
        let result = await withCheckedContinuation { continuation in
            XCTAssertTrue(state.install(continuation))
            let cancellation = state.cancel()
            XCTAssertTrue(cancellation.didFinish)
            XCTAssertEqual(cancellation.requestID, PHInvalidImageRequestID)
            XCTAssertTrue(state.register(42))
            XCTAssertFalse(state.finish(nil))
        }
        XCTAssertNil(result)
    }

    func testSynchronousCompletionBeforeRequestIDOnlyResumesOnce() async {
        let state = PhotoImageRequestState()
        let result = await withCheckedContinuation { continuation in
            XCTAssertTrue(state.install(continuation))
            XCTAssertTrue(state.finish(nil))
            XCTAssertFalse(state.register(42))
            XCTAssertFalse(state.finish(nil))
            XCTAssertFalse(state.cancel().didFinish)
        }
        XCTAssertNil(result)
    }

    func testCancellationOfRegisteredRequestReturnsItsIDExactlyOnce() async {
        let state = PhotoImageRequestState()
        let result = await withCheckedContinuation { continuation in
            XCTAssertTrue(state.install(continuation))
            XCTAssertFalse(state.register(42))
            XCTAssertEqual(state.cancel().requestID, 42)
            XCTAssertFalse(state.cancel().didFinish)
            XCTAssertFalse(state.finish(nil))
        }
        XCTAssertNil(result)
    }
}
