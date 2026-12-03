import CoreImage
import ImageIO
import XCTest
@testable import JustShoot

final class FilmPhotoInputTests: XCTestCase {
    func testOlderPathRejectsHLGAndKeepsWideGamutSDR() throws {
        let context = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace])
        let image = CIImage(color: CIColor(red: 0.3, green: 0.6, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
        let hlg = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
        let hlgData = try context.heif10Representation(of: image, colorSpace: hlg)
        XCTAssertNil(PhotoInputDecoder.decodeSDROnly(hlgData))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let p3Data = try XCTUnwrap(context.jpegRepresentation(of: image, colorSpace: p3))
        let decoded = try XCTUnwrap(PhotoInputDecoder.decodeSDROnly(p3Data))
        let original = try XCTUnwrap(CIImage(data: p3Data))
        XCTAssertEqual(decoded.colorSpace?.name, p3.name)
        func pixel(_ input: CIImage) -> [Float] {
            var value = [Float](repeating: 0, count: 4)
            context.render(input, toBitmap: &value, rowBytes: 4 * MemoryLayout<Float>.stride,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: p3)
            return value
        }
        let actual = pixel(decoded), expected = pixel(original)
        for channel in 0..<3 {
            XCTAssertEqual(actual[channel], expected[channel], accuracy: 1.0 / 255)
        }
        XCTAssertEqual(actual[3], expected[3])
    }

    func testHDRPhotoIsToneMappedBeforeDisplayLUTSampling() async throws {
        let work = BlockingImageWork(maximumConcurrentOperations: 1, label: "com.justshoot.test-hdr-input")
        let result = await work.run { () -> Result<Void, any Error>? in
            Result {
                let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
                let pq = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
                let levels: [Float] = [0.1, 1, 4, 8]
                let values = (0..<(64 * 16)).flatMap { pixel -> [Float] in
                    let level = levels[(pixel % 64) / 16]
                    return [level, level, level, 1]
                }
                let input = CIImage(bitmapData: values.withUnsafeBufferPointer { Data(buffer: $0) },
                    bytesPerRow: 64 * 16, size: CGSize(width: 64, height: 16), format: .RGBAf, colorSpace: linear)
                let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
                let data = try context.heif10Representation(of: input, colorSpace: pq)
                let hdr = try XCTUnwrap(CIImage(data: data, options: [.toneMapHDRtoSDR: false]))
                XCTAssertNil(PhotoInputDecoder.decodeSDROnly(data), "The older path must refuse unsupported PQ rather than corrupt the source")
                guard #available(iOS 18.0, *) else {
                    XCTAssertNil(FilmImagePipeline.decodePhoto(data))
                    return
                }
                let decoded = try [XCTUnwrap(FilmImagePipeline.decodePhoto(data))]
                let displayContext = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace,
                    .cacheIntermediates: false])
                func samples(_ image: CIImage) -> [Float] {
                    var pixels = [Float](repeating: 0, count: 64 * 16 * 4)
                    displayContext.render(image, toBitmap: &pixels, rowBytes: 64 * 16,
                        bounds: CGRect(x: 0, y: 0, width: 64, height: 16), format: .RGBAf, colorSpace: linear)
                    return stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }
                }
                XCTAssertGreaterThan(samples(hdr).max() ?? 0, 2, "The fixture must actually contain HDR values")
                for sdr in decoded {
                    let mapped = samples(sdr)
                    XCTAssertLessThanOrEqual(mapped.max() ?? 0, 1.001, "A display LUT must receive SDR")
                    XCTAssertLessThan(mapped[20], mapped[36] - 0.03, "Tone mapping must retain highlight steps instead of clipping both to white")
                    XCTAssertEqual(sdr.extent, input.extent)
                }
            }
        }
        try XCTUnwrap(result).get()
    }

    func testSDRPhotoKeepsItsPixelsAndOptionalOrientation() async throws {
        let work = BlockingImageWork(maximumConcurrentOperations: 1, label: "com.justshoot.test-sdr-input")
        let result = await work.run { () -> Result<Void, any Error>? in
            Result {
                let context = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace])
                let input = CIImage(color: CIColor(red: 0.4, green: 0.3, blue: 0.2))
                    .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
                    .settingProperties([kCGImagePropertyOrientation as String: 6])
                let data = try XCTUnwrap(context.jpegRepresentation(of: input,
                    colorSpace: FilmImagePipeline.colorSpace))
                let original = try XCTUnwrap(CIImage(data: data))
                let decoded = try XCTUnwrap(FilmImagePipeline.decodePhoto(data))
                let oriented = try XCTUnwrap(FilmImagePipeline.decodePhoto(data, applyOrientation: true))
                XCTAssertEqual(decoded.extent, original.extent)
                XCTAssertEqual(oriented.extent.size, CGSize(width: 48, height: 64))
                func sample(_ image: CIImage) -> [UInt8] {
                    var value = [UInt8](repeating: 0, count: 4)
                    context.render(image, toBitmap: &value, rowBytes: 4,
                        bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
                        colorSpace: FilmImagePipeline.colorSpace)
                    return value
                }
                XCTAssertEqual(sample(decoded), sample(original), "An SDR input must not be tone mapped a second time")
                let legacy = try XCTUnwrap(PhotoInputDecoder.decodeSDROnly(data))
                let legacyOriented = try XCTUnwrap(PhotoInputDecoder.decodeSDROnly(data, applyOrientation: true))
                XCTAssertEqual(sample(legacy), sample(original))
                XCTAssertEqual(legacyOriented.extent.size, CGSize(width: 48, height: 64))
            }
        }
        try XCTUnwrap(result).get()
    }
}
