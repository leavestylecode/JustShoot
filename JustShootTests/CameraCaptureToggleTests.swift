import CoreImage
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class CameraCaptureToggleTests: XCTestCase {
    func testLivePhotoAndFlashIconsAreYellowOnlyWhenOnInBothCameraAppearances() async throws {
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        defer { window.isHidden = true }
        let context = CIContext()
        let size = CGSize(width: 208, height: 60)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        for scheme in [ColorScheme.light, .dark] {
            let controls = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { isOn in
                    CameraCaptureToggle(isOn: isOn, onSymbol: "livephoto", offSymbol: "livephoto.slash",
                        compact: true, rotation: .zero) {}.frame(width: 52)
                    CameraCaptureToggle(isOn: isOn, onSymbol: "bolt.fill", offSymbol: "bolt.slash.fill",
                        compact: true, rotation: .zero) {}.frame(width: 52)
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(scheme == .light ? Color.white : .black)
            .ignoresSafeArea()
            .modifier(CameraColorScheme(scheme: scheme))
            window.rootViewController = UIHostingController(rootView: controls)
            window.isHidden = false
            window.layoutIfNeeded()
            let snapshot = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let bounds = window.bounds
                window.drawHierarchy(in: bounds.offsetBy(dx: size.width / 2 - bounds.midX,
                    dy: size.height / 2 - bounds.midY), afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: snapshot)
            attachment.name = "Capture toggles - \(scheme) - on and off"
            attachment.lifetime = .keepAlways
            add(attachment)

            let image = CIImage(cgImage: try XCTUnwrap(snapshot.cgImage))
            let width = Int(image.extent.width) / 4
            let height = Int(image.extent.height)
            for index in 0..<4 {
                var pixels = [UInt8](repeating: 0, count: width * height * 4)
                context.render(image, toBitmap: &pixels, rowBytes: width * 4,
                    bounds: CGRect(x: index * width, y: 0, width: width, height: height),
                    format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                let yellow = stride(from: 0, to: pixels.count, by: 4).filter { offset in
                    pixels[offset] > 205 && pixels[offset + 1] > 160 && pixels[offset + 2] < 90
                }
                if index < 2 { XCTAssertGreaterThan(yellow.count, 40, "Expected a yellow icon in \(scheme)") }
                else { XCTAssertTrue(yellow.isEmpty, "An off icon should be neutral in \(scheme)") }
            }
        }
    }
}
