import CoreImage
import SwiftData
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class RecentPhotoBadgeTests: XCTestCase {
    func testSavingSoftensOnlyTheNewThumbnailInEveryOrientation() async throws {
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let size = CGSize(width: 46, height: 46)
        let thumbnail = UIGraphicsImageRenderer(size: size).image { renderer in
            UIColor.white.setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            renderer.fill(CGRect(x: 21, y: 21, width: 4, height: 4))
        }
        let preview = CapturePreview(id: UUID(), filterName: "test", image: thumbnail)
        let context = CIContext()
        let states: [(angle: Double, orientation: UIDeviceOrientation, saving: Bool)] = [
            (0, .portrait, false), (0, .portrait, true),
            (90, .landscapeLeft, true), (-90, .landscapeRight, true), (180, .portraitUpsideDown, true)
        ]
        for state in states {
            let fixture = ThumbnailFixture(preview: preview, saving: state.saving)
            let host = UIHostingController(rootView: BadgeFixture(thumbnail: fixture,
                angle: .degrees(state.angle), orientation: state.orientation)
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
            if state.saving {
                XCTAssertGreaterThan(center, 100, "Saving should soften the central detail at \(state.angle)°")
                fixture.saving = false
                try await Task.sleep(for: .milliseconds(380))
                let resolved = snapshot()
                XCTAssertLessThan(try brightness(in: resolved, x: 23, y: 23), 30)
                XCTAssertEqual(try brightness(in: resolved, x: 6, y: 23), edge, accuracy: 12)
                if state.orientation == .portrait {
                    let attachment = XCTAttachment(image: resolved)
                    attachment.name = "Recent photo · saved"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            } else {
                XCTAssertLessThan(center, 30, "A busy shutter must leave the previous photo clear")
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
        let savedID = UUID()
        var saving: Bool

        init(preview: CapturePreview, saving: Bool) {
            self.preview = preview
            self.saving = saving
        }
    }

    private struct BadgeFixture: View {
        let thumbnail: ThumbnailFixture
        let angle: Angle
        let orientation: UIDeviceOrientation

        var body: some View {
            RecentPhotosBadge(lastThumbnailHint: .constant(thumbnail.saving ? nil
                : RecentPhotoThumbnail(id: thumbnail.savedID, image: thumbnail.preview.image, captureID: thumbnail.preview.id)),
                pendingPreview: thumbnail.saving ? thumbnail.preview : nil,
                isShutterBusy: !thumbnail.saving, isProcessing: thumbnail.saving,
                controlRotationAngle: angle, orientation: orientation)
        }
    }
}
