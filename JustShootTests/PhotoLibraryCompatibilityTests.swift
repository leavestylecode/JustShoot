import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import JustShoot

final class PhotoLibraryCompatibilityTests: XCTestCase {
    func testCameraNumberWidensWithoutReusingEarlierNames() {
        XCTAssertEqual(CaptureFilename.stem(number: 1), "OOO_0001")
        XCTAssertEqual(CaptureFilename.stem(number: 9999), "OOO_9999")
        XCTAssertEqual(CaptureFilename.stem(number: 10000), "OOO_10000")
        XCTAssertNil(PhotoLibrary.captureIdentifier(in: ["OOO_0001.HEIC"]))
    }

    func testSharingPreservesTheOriginalStemAndDisambiguatesDuplicateNames() throws {
        let dir = try ShareExportDirectory.application.create()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID(), date = Date()
        let stem = PhotoShareExporter.shareStem(filename: "OOO_0042.HEIC", captureDate: date, photoID: id)
        func publish(_ data: Data) throws -> URL {
            let file = dir.appendingPathComponent(UUID().uuidString)
            try data.write(to: file)
            return try PhotoShareExporter.moveJPEG(file, stem: stem, into: dir)
        }
        let first = try publish(Data([1]))
        let second = try publish(Data([2]))
        XCTAssertEqual(first.lastPathComponent, "OOO_0042.JPG")
        XCTAssertEqual(second.lastPathComponent, "OOO_0042 (2).JPG")
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
        XCTAssertEqual(try Data(contentsOf: second), Data([2]))
        let fallback = PhotoShareExporter.shareStem(filename: nil, captureDate: date, photoID: id)
        XCTAssertEqual(PhotoShareExporter.shareStem(filename: "../escape.heic", captureDate: date, photoID: id), fallback)
    }

    func testJPEGShareKeepsBytesOrLosslesslyUpdatesDisplayOrientation() throws {
        let dir = try ShareExportDirectory.application.create()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bounds = CGRect(x: 0, y: 0, width: 128, height: 96)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try XCTUnwrap(CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 3])?.outputImage)
            .cropped(to: bounds).settingProperties([
                kCGImagePropertyOrientation as String: 6,
                kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifISOSpeedRatings: [125]],
                kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude: 31.2, kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 121.5, kCGImagePropertyGPSLongitudeRef: "E"]
            ])
        let context = CIContext()
        let jpeg = try XCTUnwrap(context.jpegRepresentation(of: image, colorSpace: space))
        func pixels(_ data: Data) throws -> [UInt8] {
            let decoded = try XCTUnwrap(CIImage(data: data, options: [.applyOrientationProperty: false]))
            XCTAssertEqual(decoded.extent, bounds)
            var pixels = [UInt8](repeating: 0, count: 128 * 96 * 4)
            context.render(decoded, toBitmap: &pixels, rowBytes: 128 * 4, bounds: bounds, format: .RGBA8, colorSpace: space)
            return pixels
        }
        let expected = try pixels(jpeg)
        let url = dir.appendingPathComponent("share.jpg")
        for orientation: Int32 in [0, 6, 2, 8, 1] {
            XCTAssertTrue(PhotoShareExporter.writeJPEG(from: jpeg, orientation: orientation, to: url))
            let bytes = try Data(contentsOf: url)
            if orientation == 0 || orientation == 6 {
                XCTAssertEqual(bytes, jpeg)
            } else {
                XCTAssertTrue(try pixels(bytes) == expected)
            }
            let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
            XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int32, orientation == 0 ? 6 : orientation)
            XCTAssertEqual(ParsedExifInfo.parse(from: file).iso, "ISO 125")
            XCTAssertEqual(ParsedExifInfo.parse(from: file).location?.latitude, 31.2)
            XCTAssertEqual(CGImageSourceCreateImageAtIndex(file, 0, nil)?.colorSpace?.name, space.name)
        }

        let heic = try XCTUnwrap(context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space))
        XCTAssertTrue(PhotoShareExporter.writeJPEG(from: heic, orientation: 8, to: url))
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(file), UTType.jpeg.identifier as CFString)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int, 8)
        let info = ParsedExifInfo.parse(from: file)
        XCTAssertEqual(info.pixelWidth, 128)
        XCTAssertEqual(info.iso, "ISO 125")
        XCTAssertEqual(info.location?.latitude, 31.2)
    }

    func testCaptureRecoveryRecognizesBothFilenamePrefixes() {
        let id = UUID()

        XCTAssertEqual(PhotoLibrary.captureIdentifier(in: ["JustShoot_\(id.uuidString).jpg"]), id)
        XCTAssertEqual(PhotoLibrary.captureIdentifier(in: ["OOO_\(id.uuidString).heic"]), id)
    }

    func testCaptureRecoveryContinuesAfterMalformedResourceName() {
        let id = UUID()
        let filenames = ["OOO_incomplete.heic", "IMG_0001.jpg", "JustShoot_\(id.uuidString).heic"]

        XCTAssertEqual(PhotoLibrary.captureIdentifier(in: filenames), id)
    }

    func testCaptureRecoveryRejectsUnrecognizedOrInvalidResourceNames() {
        let filenames = ["IMG_\(UUID().uuidString).jpg", "JustShoot_invalid.heic", "OOO_.jpg"]

        XCTAssertNil(PhotoLibrary.captureIdentifier(in: filenames))
    }
}
