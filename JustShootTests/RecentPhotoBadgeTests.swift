import CoreImage
import SwiftData
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class RecentPhotoBadgeTests: XCTestCase {
    func testPreviewKeepsFineDetailAndDissolvesToTheSavedImage() async throws {
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let size = CGSize(width: 46, height: 46)
        func thumbnail(saved: Bool) -> UIImage {
            UIGraphicsImageRenderer(size: size).image { renderer in
                UIColor.white.setFill()
                renderer.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                if !saved { renderer.fill(CGRect(x: 8, y: 18, width: 8, height: 10)) }
                renderer.fill(CGRect(x: 21, y: 21, width: 4, height: 4))
            }
        }
        let preview = CapturePreview(id: UUID(), filterName: "test", image: thumbnail(saved: false))
        let savedImage = thumbnail(saved: true)
        let context = CIContext()
        let states: [(angle: Double, orientation: UIDeviceOrientation, saving: Bool, reduceMotion: Bool)] = [
            (0, .portrait, false, false), (0, .portrait, true, false), (0, .portrait, true, true),
            (90, .landscapeLeft, true, false), (-90, .landscapeRight, true, false),
            (180, .portraitUpsideDown, true, false)
        ]
        for state in states {
            let fixture = ThumbnailFixture(preview: preview, savedImage: savedImage, saving: state.saving)
            let host = UIHostingController(rootView: BadgeFixture(thumbnail: fixture,
                angle: .degrees(state.angle), orientation: state.orientation, reduceMotion: state.reduceMotion)
                .buttonStyle(.plain)
                .environment(\.horizontalSizeClass, .compact)
                .modelContainer(container)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .ignoresSafeArea())
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            func snapshot() -> UIImage {
                UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    let bounds = host.view.bounds
                    host.view.drawHierarchy(in: bounds.offsetBy(dx: size.width / 2 - bounds.midX,
                        dy: size.height / 2 - bounds.midY), afterScreenUpdates: true)
                }
            }
            func brightness(in image: UIImage, x: Int, y: Int) throws -> Int {
                let pixels = CIImage(cgImage: try XCTUnwrap(image.cgImage))
                var rgba = [UInt8](repeating: 0, count: 4)
                context.render(pixels, toBitmap: &rgba, rowBytes: 4,
                    bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB())
                return Int(rgba[0])
            }
            let image = snapshot()
            let edge = try brightness(in: image, x: 6, y: 23)
            let center = try brightness(in: image, x: 23, y: 23)
            XCTAssertGreaterThan(edge, 225, "The thumbnail must stay well lit")
            XCTAssertLessThan(center, 30, "The fine detail should remain visible at \(state.angle)°")
            if state.saving {
                if state.orientation == .portrait {
                    XCTAssertLessThan(try brightness(in: image, x: 12, y: 23), 30)
                }
                fixture.saving = false
                if state.orientation == .portrait {
                    var levels: [Int] = []
                    let deadline = CACurrentMediaTime() + 0.42
                    repeat {
                        try await Task.sleep(for: .milliseconds(12))
                        levels.append(try brightness(in: snapshot(), x: 12, y: 23))
                    } while CACurrentMediaTime() < deadline
                    if state.reduceMotion {
                        XCTAssertGreaterThan(try XCTUnwrap(levels.first), 225)
                    } else {
                        XCTAssertTrue(levels.contains(where: { (40...215).contains($0) }),
                            "The actual images should blend between preview and saved states: \(levels)")
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(400))
                }
                let resolved = snapshot()
                XCTAssertLessThan(try brightness(in: resolved, x: 23, y: 23), 30)
                XCTAssertGreaterThan(try brightness(in: resolved, x: 12, y: 23), 225)
                if state.orientation == .portrait {
                    let attachment = XCTAttachment(image: resolved)
                    attachment.name = "Recent photo · saved"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Recent photo · \(state.saving ? "saving" : "capturing") · \(state.angle)°"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @Observable
    final class ThumbnailFixture {
        let preview: CapturePreview
        let savedImage: UIImage
        let savedID = UUID()
        var saving: Bool

        init(preview: CapturePreview, savedImage: UIImage, saving: Bool) {
            self.preview = preview
            self.savedImage = savedImage
            self.saving = saving
        }
    }

    private struct BadgeFixture: View {
        let thumbnail: ThumbnailFixture
        let angle: Angle
        let orientation: UIDeviceOrientation
        let reduceMotion: Bool

        var body: some View {
            RecentPhotosBadge(lastThumbnailHint: .constant(thumbnail.saving ? nil
                : RecentPhotoThumbnail(id: thumbnail.savedID, image: thumbnail.savedImage, captureID: thumbnail.preview.id)),
                pendingPreview: thumbnail.saving ? thumbnail.preview : nil,
                isShutterBusy: !thumbnail.saving, isProcessing: thumbnail.saving,
                controlRotationAngle: angle, orientation: orientation, reduceMotion: reduceMotion)
        }
    }
}
