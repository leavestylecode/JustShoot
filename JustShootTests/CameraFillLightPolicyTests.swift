import XCTest
@testable import JustShoot

final class CameraFillLightPolicyTests: XCTestCase {
    func testDistanceSelectsLevelsWithinTheMeasuredRange() {
        XCTAssertEqual(CameraFillLightPolicy.level(distance: 0.257), 0.147, accuracy: 0.001)
        XCTAssertEqual(CameraFillLightPolicy.level(distance: 0.60), 0.38, accuracy: 0.001)
        XCTAssertEqual(CameraFillLightPolicy.level(distance: nil), 0.12)
        XCTAssertEqual(CameraFillLightPolicy.level(distance: .infinity), 0.12)
        XCTAssertEqual(CameraFillLightPolicy.level(distance: 1.8), 0.12)
    }

    func testMixedDepthAndSparseReturnsCannotRaiseTheLampLevel() {
        XCTAssertNil(CameraFillLightPolicy.distance(from: [0.28, 0.28, 0.28, 0.95, 0.95, 0.95], expectedCount: 6))
        XCTAssertNil(CameraFillLightPolicy.distance(from: [0.28, .nan, .infinity, 0], expectedCount: 4))
        XCTAssertNil(CameraFillLightPolicy.distance(from: [0.58, 0.6, 0.62], expectedCount: 8))
        XCTAssertEqual(CameraFillLightPolicy.distance(from: [0.58, 0.6, 0.62, .nan], expectedCount: 4), 0.6)
    }

    func testHighlightsCanOnlyReduceTheSelectedLevel() {
        XCTAssertEqual(CameraFillLightPolicy.reducedLevel(0.38, highlightFraction: 0.01), 0.38)
        XCTAssertEqual(CameraFillLightPolicy.reducedLevel(0.38, highlightFraction: 0.05), 0.247, accuracy: 0.001)
        XCTAssertEqual(CameraFillLightPolicy.reducedLevel(0.08, highlightFraction: 0.05), 0.06)
    }

    func testOnlyDirectStandardStillsWithFlashOnCanUseFillLight() {
        XCTAssertTrue(CameraFillLightPolicy.permits(flashEnabled: true, standardStill: true, deferred: false, zeroShutterLag: false))
        XCTAssertFalse(CameraFillLightPolicy.permits(flashEnabled: false, standardStill: true, deferred: false, zeroShutterLag: false))
        XCTAssertFalse(CameraFillLightPolicy.permits(flashEnabled: true, standardStill: false, deferred: false, zeroShutterLag: false))
        XCTAssertFalse(CameraFillLightPolicy.permits(flashEnabled: true, standardStill: true, deferred: true, zeroShutterLag: false))
        XCTAssertFalse(CameraFillLightPolicy.permits(flashEnabled: true, standardStill: true, deferred: false, zeroShutterLag: true))
    }
}
