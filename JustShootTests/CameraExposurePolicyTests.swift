import XCTest
@testable import JustShoot

final class CameraExposurePolicyTests: XCTestCase {
    func testDraggingCoalescesWritesUntilTheNextPreviewFrame() throws {
        var state = CameraExposureApplication()
        XCTAssertTrue(state.request(0.1))
        _ = try XCTUnwrap(state.takePending(at: 10))
        XCTAssertTrue(state.request(0.2))
        XCTAssertGreaterThan(state.cadence.delay(at: 10.01), 0)
        XCTAssertFalse(state.request(0.3))
        XCTAssertEqual(state.cadence.delay(at: 10.04), 0)
        XCTAssertEqual(try XCTUnwrap(state.takePending(at: 10.04)).bias, 0.3)
    }

    func testUnconfirmedExposureCannotReleaseShutterOrInvalidateANewerWrite() throws {
        var state = CameraExposureApplication()
        _ = state.request(-0.5)
        let first = try XCTUnwrap(state.takePending())
        _ = state.request(-0.7)
        let latest = try XCTUnwrap(state.takePending())
        state.acknowledge(first, bufferTime: .invalid)
        XCTAssertFalse(state.hasFailed)
        state.acknowledge(latest, bufferTime: .indefinite)
        XCTAssertTrue(state.hasFailed)
        XCTAssertFalse(state.isReady)
        XCTAssertTrue(state.retryFailed(latest.bias))
        state.acknowledge(try XCTUnwrap(state.takePending()), bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }

    func testResumeReschedulesQueuedExposureAndRejectsEarlierCallbacks() throws {
        var state = CameraExposureApplication()
        _ = state.request(0.3)
        let old = try XCTUnwrap(state.takePending())
        _ = state.request(0.8)
        XCTAssertTrue(state.reapplyAfterResume(0.8))
        let resumed = try XCTUnwrap(state.takePending())
        XCTAssertEqual(resumed.bias, 0.8)
        state.acknowledge(old, bufferTime: .zero)
        XCTAssertFalse(state.isReady)
        state.acknowledge(resumed, bufferTime: .zero)
        XCTAssertFalse(state.reapplyAfterResume(0.8))
    }

    func testNextShutterRetriesFailedEVAndStillRequiresItsAcknowledgement() throws {
        var state = CameraExposureApplication()
        _ = state.request(0.7)
        let failed = try XCTUnwrap(state.takePending())
        state.fail(failed)
        XCTAssertTrue(state.retryFailed(0.7))
        let retry = try XCTUnwrap(state.takePending())
        XCTAssertEqual(retry.bias, 0.7)
        XCTAssertFalse(state.retryFailed(0.7), "Only one recovery request is scheduled per failed application")
        state.acknowledge(failed, bufferTime: .zero)
        XCTAssertFalse(state.isReady, "An old acknowledgement must not release the retry")
        state.fail(failed)
        XCTAssertFalse(state.hasFailed)
        state.acknowledge(retry, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }

    func testTimedOutEVCanRetryEvenWhenTheOldRequestNeverCompletes() throws {
        var state = CameraExposureApplication()
        _ = state.request(-1)
        let old = try XCTUnwrap(state.takePending())
        state.markTimedOut()
        state.acknowledge(old, bufferTime: .zero)
        XCTAssertFalse(state.isReady)
        XCTAssertTrue(state.retryFailed(-1))
        let retry = try XCTUnwrap(state.takePending())
        state.acknowledge(retry, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
        state.markTimedOut()
        XCTAssertTrue(state.isReady, "An already applied EV is not invalidated by a different preparation timeout")
    }

    func testRetryCoalescesIntoAQueuedExposureWrite() throws {
        var state = CameraExposureApplication()
        _ = state.request(0.5)
        state.markTimedOut()
        XCTAssertFalse(state.retryFailed(0.5), "The existing hardware block must consume the latest retry")
        let latest = try XCTUnwrap(state.takePending())
        XCTAssertEqual(latest.bias, 0.5)
        XCTAssertFalse(state.isReady)
        state.acknowledge(latest, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }

    @MainActor
    func testContinuousMeteringAndAdjustmentEndPreserveUserEV() {
        let manager = CameraManager()
        manager.exposureBias = 0.8
        manager.beginFocusAdjustment()
        manager.restoreContinuousFocus()
        XCTAssertEqual(manager.exposureBias, 0.8)
        manager.endFocusAdjustment()
        manager.restoreContinuousFocus()
        XCTAssertEqual(manager.exposureBias, 0.8)
    }

    func testRecommendedRangeIsSharedAndBoundedByHardware() {
        let range = CameraExposureRange(minimum: -3, maximum: 2, recommended: -2...3)
        XCTAssertEqual(range.bounds, -2...2)
        XCTAssertEqual(range.clamp(3), 2)
        XCTAssertNil(range.clamp(.nan))
    }

    func testAsymmetricRangeKeepsZeroCenteredAndEndpointsVisible() {
        let range = CameraExposureRange(minimum: -2, maximum: 1)
        XCTAssertEqual(range.fraction(-2), -1)
        XCTAssertEqual(range.fraction(1), 1)
        XCTAssertEqual(range.fraction(0), 0)
        XCTAssertEqual(range.fraction(-1), -0.5)
    }

    func testCoalescingKeepsLatestValueAndStaleCompletionDoesNotReleaseCapture() throws {
        var state = CameraExposureApplication()
        XCTAssertTrue(state.request(0.3))
        let first = try XCTUnwrap(state.takePending())
        XCTAssertTrue(state.request(0.5))
        XCTAssertFalse(state.request(0.8))
        let latest = try XCTUnwrap(state.takePending())
        XCTAssertEqual(latest.bias, 0.8)
        state.acknowledge(first, bufferTime: .zero)
        XCTAssertFalse(state.isReady)
        state.acknowledge(latest, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
        state.acknowledge(first, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }

    func testSessionResetRejectsLateAcknowledgementsAndQueuedValues() throws {
        var state = CameraExposureApplication()
        _ = state.request(1)
        let old = try XCTUnwrap(state.takePending())
        state.reset()
        _ = state.request(-1)
        let current = try XCTUnwrap(state.takePending())
        state.acknowledge(old, bufferTime: .zero)
        XCTAssertFalse(state.isReady)
        XCTAssertFalse(state.permits(old))
        state.acknowledge(current, bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }

    func testFailureDoesNotSilentlyAllowOldExposureAndNewRequestCanRecover() throws {
        var state = CameraExposureApplication()
        _ = state.request(1)
        state.fail(try XCTUnwrap(state.takePending()))
        XCTAssertTrue(state.hasFailed)
        XCTAssertFalse(state.isReady)
        _ = state.request(0)
        state.acknowledge(try XCTUnwrap(state.takePending()), bufferTime: .zero)
        XCTAssertTrue(state.isReady)
    }
}
