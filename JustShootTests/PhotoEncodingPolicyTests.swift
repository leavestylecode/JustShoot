import XCTest
@testable import JustShoot

final class PhotoEncodingPolicyTests: XCTestCase {
    func testPlannedCapturesAndAutomaticEditsUseTheSameHEIFQuality() {
        for codec in [PhotoEncodingPolicy.Codec.heif10, .heif8] {
            let current = PhotoEncodingPolicy.decision(for: codec, mode: .quality)
            XCTAssertEqual(current.mode, .quality)
            XCTAssertEqual(current.quality, 0.85)
            XCTAssertEqual(PhotoEncodingPolicy.decision(for: codec).quality, current.quality)
        }
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .jpeg, mode: .quality).quality, 0.97)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .jpeg).quality, 0.9)
    }

    func testAutomaticDefaultsAvoidTheLosslessEndpointForEveryFallbackCodec() {
        for codec in PhotoEncodingPolicy.Codec.allCases {
            let decision = PhotoEncodingPolicy.decision(for: codec)
            XCTAssertEqual(decision.mode, .automatic)
            XCTAssertGreaterThan(decision.quality, 0.5)
            XCTAssertLessThan(decision.quality, 1)
        }
    }

    func testFineGrainGetsOneExtraHEIFQualityStepOnlyWhenApplied() {
        let fine = FilmSource.preset(.fujiRawASTIA).captureRenderProfile.grain
        let mode = PhotoEncodingPolicy.Mode.capture(grain: fine, intensity: 0.88)
        XCTAssertEqual(mode, .fineGrain)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .heif10, mode: mode).quality, 0.86)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .heif8, mode: mode).quality, 0.86)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .jpeg, mode: mode).quality, 0.97)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .heif10, legacyQuality: 0.95, mode: mode).quality, 0.95)
        XCTAssertEqual(PhotoEncodingPolicy.Mode.capture(grain: fine, intensity: 0), .quality)
        XCTAssertEqual(PhotoEncodingPolicy.Mode.capture(grain: .disabled, intensity: 1), .quality)
        let hp5 = FilmSource.preset(.ilfordHP5Plus400).captureRenderProfile.grain
        XCTAssertEqual(PhotoEncodingPolicy.Mode.capture(grain: hp5, intensity: 0.88), .quality)
    }

    func testExistingJournalsKeepTheirFrozenQualityAcrossCodecFallbacks() {
        for quality: CGFloat in [0.6, 0.8, 0.95, 1] {
            for codec in PhotoEncodingPolicy.Codec.allCases {
                let decision = PhotoEncodingPolicy.decision(for: codec, legacyQuality: quality)
                XCTAssertEqual(decision.mode, .legacy)
                XCTAssertEqual(decision.quality, quality)
                XCTAssertEqual(PhotoEncodingPolicy.decision(for: codec, legacyQuality: quality, mode: .quality), decision)
            }
        }
    }

    func testInvalidLegacyValuesCannotReachTheEncoderAsNonFiniteOptions() {
        let decision = PhotoEncodingPolicy.decision(for: .heif10, legacyQuality: .nan)
        XCTAssertEqual(decision.mode, .automatic)
        XCTAssertTrue(decision.quality.isFinite)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .jpeg, legacyQuality: 2).quality, 1)
        XCTAssertEqual(PhotoEncodingPolicy.decision(for: .jpeg, legacyQuality: -1).quality, 0)
    }
}
