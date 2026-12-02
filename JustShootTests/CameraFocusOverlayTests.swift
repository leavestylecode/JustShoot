import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class CameraFocusOverlayTests: XCTestCase {
    func testRailsFollowTheViewersRightAndDownDirections() throws {
        let viewport = CGSize(width: 320, height: 450)
        let focus = CGPoint(x: 160, y: 225)
        for orientation in [UIDeviceOrientation.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight] {
            let layout = CameraFocusOverlayLayout(point: focus, viewport: viewport,
                orientation: orientation, showsTemperature: true)
            let temperature = try XCTUnwrap(layout.temperature)
            let exposureOffset = CGSize(width: layout.exposure.center.x - focus.x, height: layout.exposure.center.y - focus.y)
            let temperatureOffset = CGSize(width: temperature.center.x - focus.x, height: temperature.center.y - focus.y)
            let exposure = PreviewGestureRouting.axes(for: exposureOffset, orientation: orientation)
            let warmth = PreviewGestureRouting.axes(for: temperatureOffset, orientation: orientation)
            XCTAssertGreaterThan(exposure.horizontal, 0)
            XCTAssertEqual(exposure.vertical, 0)
            XCTAssertLessThan(warmth.vertical, 0)
            XCTAssertEqual(warmth.horizontal, 0)
            XCTAssertFalse(layout.exposure.frame.intersects(temperature.frame))
        }
    }

    func testRailsFlipAtEdgesAndStayClearOfThePickerAndEachOther() throws {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 450)
        let picker = CGRect(x: 30, y: 350, width: 260, height: 100)
        for orientation in [UIDeviceOrientation.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight] {
            for focus in [CGPoint(x: 6, y: 6), CGPoint(x: 310, y: 6), CGPoint(x: 6, y: 444),
                          CGPoint(x: 310, y: 444), CGPoint(x: 160, y: 337)] {
                let layout = CameraFocusOverlayLayout(point: focus, viewport: bounds.size,
                    orientation: orientation, picker: picker, showsTemperature: true)
                let temperature = try XCTUnwrap(layout.temperature)
                for rail in [layout.exposure, temperature] {
                    XCTAssertTrue(bounds.contains(rail.frame), "\(orientation), \(focus)")
                    XCTAssertFalse(picker.intersects(rail.frame), "\(orientation), \(focus)")
                }
                XCTAssertFalse(layout.exposure.frame.intersects(temperature.frame), "\(orientation), \(focus)")
            }
        }
        let abovePicker = CameraFocusOverlayLayout(point: CGPoint(x: 160, y: 337), viewport: bounds.size,
            orientation: .portrait, picker: picker, showsTemperature: true)
        XCTAssertTrue(try XCTUnwrap(abovePicker.temperature).flipped)
        let leftOfFocus = CameraFocusOverlayLayout(point: CGPoint(x: 298, y: 225), viewport: bounds.size,
            orientation: .portrait, showsTemperature: false)
        XCTAssertTrue(leftOfFocus.exposure.flipped)
        XCTAssertNil(leftOfFocus.temperature)
    }

    func testBothRailsUseTheSameSignedReadout() {
        XCTAssertEqual(CameraFocusOverlay.reading(0), 0.0.formatted(.number.precision(.fractionLength(1))))
        XCTAssertTrue(CameraFocusOverlay.reading(1.2).hasPrefix("+"))
        XCTAssertNotEqual(CameraFocusOverlay.reading(-1.2), CameraFocusOverlay.reading(1.2))
    }

    func testFocusOverlayVisualPreviewOnBundledPhoto() async throws {
        let scene = try await TestWindowScene.foreground()
        let window = UIWindow(windowScene: scene)
        let canvas = CGSize(width: 390, height: 292)
        window.frame = CGRect(origin: .zero, size: canvas)
        let sample = await FilmCardImageCache.shared.loadImage(imageName: FilmSampleScene.fuji.filename, maxPixel: 1300)
        let photo = try XCTUnwrap(sample)
        let focus = CGPoint(x: canvas.width * 0.46, y: canvas.height * 0.48)
        let host = UIHostingController(rootView: Color.black
            .overlay { Image(uiImage: photo).resizable().scaledToFill() }
            .clipped()
            .overlay {
                CameraFocusOverlay(point: focus, viewport: canvas, orientation: .portrait, revision: 0,
                    exposure: 0.5, exposureRange: CameraExposureRange(), temperature: -1.2, showsTemperature: true,
                    adjustingExposure: false, adjustingTemperature: true)
            }
            .ignoresSafeArea())
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Camera focus overlay"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
