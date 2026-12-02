import XCTest
import UIKit
@testable import JustShoot

final class CameraAdjustmentPolicyTests: XCTestCase {
    func testLUTPreparationStartsImmediatelyAfterIdle() {
        var cadence = CameraLUTPreparationCadence()
        XCTAssertEqual(cadence.delay(at: 0), 0)
        cadence.started(at: 0)
        XCTAssertEqual(cadence.delay(at: 1), 0)
    }

    func testReplacingPendingColorRequestDoesNotPostponeItsDeadline() {
        var cadence = CameraLUTPreparationCadence()
        cadence.started(at: 10)
        let deadline = 10 + CameraLUTPreparationCadence.minimumInterval
        // New slider positions arrive before the pending preparation can begin.
        for arrival in [10.005, 10.015, 10.030] {
            XCTAssertEqual(arrival + cadence.delay(at: arrival), deadline, accuracy: 0.000_001)
        }
        XCTAssertEqual(cadence.delay(at: deadline), 0, accuracy: 0.000_001)
    }

    func testFastDragCoalescesToThirtyPreparationsAndAppliesFinalPosition() {
        var cadence = CameraLUTPreparationCadence()
        var preparedPositions: [Int] = []
        // Simulate 120 Hz touch updates for one second. Only the latest position is prepared.
        for position in 0..<120 {
            let now = Double(position) / 120
            if cadence.delay(at: now) < 0.000_001 {
                cadence.started(at: now)
                preparedPositions.append(position)
            }
        }
        XCTAssertEqual(preparedPositions.count, 30)
        XCTAssertEqual(preparedPositions.last, 116)
        let endedAt = 119.0 / 120
        let finalWait = cadence.delay(at: endedAt)
        XCTAssertLessThanOrEqual(finalWait, CameraLUTPreparationCadence.minimumInterval)
        XCTAssertEqual(cadence.delay(at: endedAt + finalWait), 0, accuracy: 0.000_001)
    }

    func testVerticalDragAdjustsExposureAndLocksItsAxis() {
        var routing = PreviewGestureRouting()
        XCTAssertEqual(routing.update(horizontal: 3, vertical: 30), .exposure)
        XCTAssertEqual(routing.update(horizontal: 100, vertical: 40), .exposure)
    }

    func testHorizontalDragAdjustsTemperatureImmediatelyAndLocksItsAxis() {
        for horizontal in [-15.0, 15.0] as [CGFloat] {
            var routing = PreviewGestureRouting()
            XCTAssertEqual(routing.update(horizontal: horizontal, vertical: 3), .temperature)
            XCTAssertEqual(routing.update(horizontal: horizontal, vertical: 100), .temperature)
        }
    }

    func testTapJitterAndAmbiguousDiagonalDoNotSelectAnAdjustment() {
        var routing = PreviewGestureRouting()
        XCTAssertEqual(routing.update(horizontal: 4, vertical: 5), .undecided)
        XCTAssertEqual(routing.update(horizontal: 20, vertical: 20), .undecided)
        XCTAssertEqual(routing.update(horizontal: 20, vertical: 40), .exposure)
    }

    func testLandscapeAxesKeepTemperatureAndExposureOrthogonal() {
        for (orientation, sign) in [(UIDeviceOrientation.landscapeLeft, CGFloat(1)), (.landscapeRight, -1)] {
            let up = PreviewGestureRouting.axes(for: CGSize(width: 30 * sign, height: 0), orientation: orientation)
            let right = PreviewGestureRouting.axes(for: CGSize(width: 0, height: 30 * sign), orientation: orientation)
            var exposure = PreviewGestureRouting()
            var temperature = PreviewGestureRouting()
            XCTAssertEqual(up.vertical, 30)
            XCTAssertEqual(right.horizontal, 30)
            XCTAssertEqual(exposure.update(horizontal: up.horizontal, vertical: up.vertical), .exposure)
            XCTAssertEqual(temperature.update(horizontal: right.horizontal, vertical: right.vertical), .temperature)
        }
    }

    func testTemperatureIsFiniteBoundedAndQuantized() {
        XCTAssertNil(CameraWhiteBalancePolicy.temperature(.nan))
        XCTAssertNil(CameraWhiteBalancePolicy.temperature(.infinity))
        XCTAssertEqual(CameraWhiteBalancePolicy.temperature(1_000), 2_000)
        XCTAssertEqual(CameraWhiteBalancePolicy.temperature(2_000), 2_000)
        XCTAssertEqual(CameraWhiteBalancePolicy.temperature(10_000), 10_000)
        XCTAssertEqual(CameraWhiteBalancePolicy.temperature(20_000), 10_000)
        XCTAssertEqual(CameraWhiteBalancePolicy.temperature(5_249), 5_200)
    }

    func testOnlyATapRefocusesAndResetsCompensation() {
        var tap = PreviewGestureRouting()
        _ = tap.update(horizontal: 2, vertical: 5)
        XCTAssertTrue(tap.shouldFocus)

        var shortSwipe = PreviewGestureRouting()
        _ = shortSwipe.update(horizontal: 11, vertical: 0)
        XCTAssertFalse(shortSwipe.shouldFocus)

        var diagonal = PreviewGestureRouting()
        _ = diagonal.update(horizontal: 8, vertical: 8)
        _ = diagonal.update(horizontal: 0, vertical: 0)
        XCTAssertFalse(diagonal.shouldFocus, "Returning to the starting point is still a drag")

        var temperature = PreviewGestureRouting()
        _ = temperature.update(horizontal: 26, vertical: 0)
        _ = temperature.update(horizontal: 0, vertical: 0)
        XCTAssertFalse(temperature.shouldFocus, "A temperature drag cannot reset compensation on release")
    }

    @MainActor func testTemperatureDragUsesInitialTravelAndReversesImmediatelyAtBothLimits() {
        for sign in [1.0, -1.0] as [CGFloat] {
            var compensation = CameraWhiteBalanceCompensation()
            compensation.setTemperature(Float(sign))
            let drag = TemperatureCompensationDrag(bias: compensation.temperature)
            compensation.setTemperature(drag.update(horizontal: 15 * sign))
            XCTAssertEqual(compensation.temperature, 1.4 * Float(sign), accuracy: 0.001)
            compensation.setTemperature(drag.update(horizontal: 200 * sign))
            XCTAssertEqual(compensation.temperature, 3 * Float(sign))
            compensation.setTemperature(drag.update(horizontal: 192 * sign))
            XCTAssertEqual(compensation.temperature, 2.8 * Float(sign), accuracy: 0.001)
        }
    }

    func testWhiteBalanceBiasIsFiniteBoundedAndQuantized() {
        var compensation = CameraWhiteBalanceCompensation()
        compensation.setTemperature(1.24)
        compensation.setTint(-1.36)
        XCTAssertEqual(compensation.temperature, 1.2)
        XCTAssertEqual(compensation.tint, -1.4)
        compensation.setTemperature(.nan)
        compensation.setTint(.infinity)
        XCTAssertEqual(compensation.temperature, 1.2)
        XCTAssertEqual(compensation.tint, -1.4)
        compensation.setTemperature(.greatestFiniteMagnitude)
        compensation.setTint(-10)
        XCTAssertEqual(compensation.temperature, 3)
        XCTAssertEqual(compensation.tint, -3)
    }

    func testResettingEachBiasRestoresItsAutomaticAxis() throws {
        var compensation = CameraWhiteBalanceCompensation()
        compensation.setTemperature(2)
        compensation.setTint(1)
        compensation.setTemperature(0)
        let tintOnly = try XCTUnwrap(compensation.adjustment)
        XCTAssertEqual(tintOnly.temperature, tintOnly.reference.temperature)
        XCTAssertEqual(tintOnly.tint, 5)
        compensation.setTemperature(2)
        compensation.setTint(0)
        let warmOnly = try XCTUnwrap(compensation.adjustment)
        XCTAssertGreaterThan(warmOnly.temperature, warmOnly.reference.temperature)
        XCTAssertEqual(warmOnly.tint, warmOnly.reference.tint)
        compensation.setTemperature(-0.01)
        XCTAssertTrue(compensation.isNeutral)
        XCTAssertNil(compensation.adjustment)
    }

    func testTintIsFiniteBoundedAndQuantized() {
        XCTAssertNil(CameraWhiteBalancePolicy.tint(.nan))
        XCTAssertNil(CameraWhiteBalancePolicy.tint(.infinity))
        XCTAssertEqual(CameraWhiteBalancePolicy.tint(-200), -30)
        XCTAssertEqual(CameraWhiteBalancePolicy.tint(200), 30)
        XCTAssertEqual(CameraWhiteBalancePolicy.tint(12.4), 12)
        XCTAssertEqual(CameraWhiteBalancePolicy.tint(-12.4), -12)
    }

    func testEachAutomaticAxisKeepsTheOtherManualValue() throws {
        let reading = try XCTUnwrap(CameraWhiteBalanceReading(temperature: 4_800, tint: 12))
        let autoTemperature = try XCTUnwrap(ResolvedCameraColorAdjustment.resolve(
            temperature: .automatic, tint: .value(-10), reading: reading))
        XCTAssertEqual(autoTemperature.temperature, 4_800)
        XCTAssertEqual(autoTemperature.tint, -10)
        let autoTint = try XCTUnwrap(ResolvedCameraColorAdjustment.resolve(
            temperature: .temperature(5_600), tint: .automatic, reading: reading))
        XCTAssertEqual(autoTint.temperature, 5_600)
        XCTAssertEqual(autoTint.tint, 12)
    }

    func testUnavailableReadingDoesNotInventManualReference() {
        XCTAssertNil(ResolvedCameraColorAdjustment.resolve(temperature: .temperature(5_100), tint: .automatic, reading: nil))
        XCTAssertNil(ResolvedCameraColorAdjustment.resolve(temperature: .automatic, tint: .value(10), reading: nil))
        XCTAssertTrue(ResolvedCameraColorAdjustment.resolve(temperature: .automatic, tint: .automatic, reading: nil)?.isNeutral == true)
    }

    func testAutomaticReadingsAreNotClampedToManualControlLimits() throws {
        let reading = try XCTUnwrap(CameraWhiteBalanceReading(temperature: 12_210, tint: 42.4))
        XCTAssertEqual(reading.temperature, 12_200)
        XCTAssertEqual(reading.tint, 42)
        XCTAssertTrue(ResolvedCameraColorAdjustment.resolve(temperature: .automatic, tint: .automatic, reading: reading)?.isNeutral == true)
    }

    func testInvalidStartupGainsAndReadingsAreRejected() {
        XCTAssertFalse(CameraWhiteBalancePolicy.canReadGains(red: 0, green: 0, blue: 0, maximum: 8))
        XCTAssertFalse(CameraWhiteBalancePolicy.canReadGains(red: .nan, green: 1, blue: 1, maximum: 8))
        XCTAssertFalse(CameraWhiteBalancePolicy.canReadGains(red: 9, green: 1, blue: 1, maximum: 8))
        XCTAssertFalse(CameraWhiteBalancePolicy.canReadGains(red: 1, green: 1, blue: 1, maximum: .infinity))
        XCTAssertTrue(CameraWhiteBalancePolicy.canReadGains(red: 2.5, green: 1, blue: 1.5, maximum: 8))
        XCTAssertNil(CameraWhiteBalanceReading(temperature: .nan, tint: 0))
        XCTAssertNil(CameraWhiteBalanceReading(temperature: 0, tint: 0))
        XCTAssertNil(CameraWhiteBalanceReading(temperature: 5_000, tint: .infinity))
    }

    func testReadingGateBoundsOutstandingWorkAndUpdateFrequency() {
        var gate = WhiteBalanceReadingGate()
        XCTAssertTrue(gate.begin(at: 0))
        XCTAssertFalse(gate.begin(at: 1))
        gate.finish()
        XCTAssertFalse(gate.begin(at: 0.2))
        XCTAssertTrue(gate.begin(at: 0.5))
        gate.finish()
        XCTAssertFalse(gate.begin(at: 0.6))
        XCTAssertTrue(gate.begin(at: 1))
    }

}
