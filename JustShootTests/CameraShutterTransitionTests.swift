import SwiftData
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class CameraShutterTransitionTests: XCTestCase {
    func testShutterCoversThenClearsTheEntireViewfinder() throws {
        for size in [CGSize(width: 390, height: 520), CGSize(width: 820, height: 615)] {
            let poses = AperturePose.poses(in: size, motion: .shutter)
            let open = try XCTUnwrap(poses.first)
            XCTAssertEqual(open.radius, poses.last?.radius)
            let closed = try XCTUnwrap(poses.first { $0.radius == 0 })
            XCTAssertGreaterThan(closed.time, 0)
            for pose in [open, closed, try XCTUnwrap(poses.last)] {
                let faces = (0..<AperturePose.bladeCount).map { pose.outline(for: $0, in: size).face }
                for x in stride(from: 1.0, to: size.width, by: 23) {
                    for y in stride(from: 1.0, to: size.height, by: 29) {
                        XCTAssertEqual(faces.contains { $0.contains(CGPoint(x: x, y: y)) }, pose.radius == 0)
                    }
                }
            }
        }
    }

    func testReducedMotionAndLateImagesDoNotStartAFlight() throws {
        let view = ShutterTransitionView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let viewport = CGRect(x: 0, y: 40, width: 320, height: 426)
        let target = CGRect(x: 16, y: 530, width: 46, height: 46)
        let image = try sample()
        func show(_ exposure: ShutterExposure, reduced: Bool) {
            view.present(exposure, image: image, viewport: viewport, badge: target,
                corner: 12, rotation: 0, reduceMotion: reduced, style: .dark)
        }
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let now = ShutterExposure(id: UUID())
        show(now, reduced: false)
        XCTAssertNotNil(photo.animation(forKey: "flight"))
        show(now, reduced: true)
        XCTAssertNil(photo.animation(forKey: "flight"))
        XCTAssertNil(photo.contents)
        let dim = try XCTUnwrap(view.layer.sublayers?.last?.animation(forKey: "dim"))
        XCTAssertEqual(dim.duration, ShutterExposure.dimDuration)
        show(ShutterExposure(id: UUID(), startedAt: CACurrentMediaTime() - 2), reduced: false)
        XCTAssertNil(photo.animation(forKey: "flight"))
        XCTAssertNil(photo.contents)
    }

    func testFirstLayoutOneFrameLateKeepsTheExposureTimeForBothMotionModes() throws {
        let shot = ShutterExposure(id: UUID())
        for reduceMotion in [false, true] {
            let view = ShutterTransitionView()
            view.present(shot, image: nil, viewport: CGRect(x: 0, y: 0, width: 320, height: 426),
                         badge: nil, corner: 12, rotation: 0, reduceMotion: reduceMotion,
                         style: .dark, at: shot.startedAt + 1.0 / 60)
            let viewport = try XCTUnwrap(view.layer.sublayers?.last)
            let layer = reduceMotion ? viewport : try XCTUnwrap(viewport.sublayers?.first?.sublayers?.last)
            let animation = try XCTUnwrap(layer.animation(forKey: reduceMotion ? "dim" : "path"))
            XCTAssertEqual(layer.convertTime(animation.beginTime, to: nil), shot.startedAt, accuracy: 0.0001)
        }
    }

    func testFlightStartsAfterTheIrisClearsAndSkipsLateImages() throws {
        let image = try sample()
        let shot = ShutterExposure(id: UUID())
        let source = CGRect(x: 0, y: 40, width: 320, height: 426)
        let badge = CGRect(x: 16, y: 530, width: 46, height: 46)
        for (mount, delivery, shouldFly) in [(0.0, 0.30, true), (0, 0.45, true), (0.07, 0.30, true),
                                             (0, 0.50, false), (0.14, 0.30, false)] {
            let view = ShutterTransitionView()
            func show(image: UIImage?, at time: Double) {
                view.present(shot, image: image, viewport: source, badge: badge,
                    corner: 12, rotation: 0, reduceMotion: false, style: .dark, at: shot.startedAt + time)
            }
            show(image: nil, at: mount)
            show(image: image, at: delivery)
            let photo = try XCTUnwrap(view.layer.sublayers?.first)
            guard shouldFly else {
                XCTAssertNil(photo.animation(forKey: "flight"))
                continue
            }
            let flight = try XCTUnwrap(photo.animation(forKey: "flight"))
            let start = photo.convertTime(shot.startedAt, from: nil)
            XCTAssertEqual(flight.beginTime - start, max(ShutterIrisTiming.duration, delivery), accuracy: 0.001)
            XCTAssertLessThanOrEqual(flight.beginTime - start + flight.duration, ShutterExposure.lifetime)

            let next = ShutterExposure(id: UUID(), startedAt: shot.startedAt + delivery + 0.1)
            view.present(next, image: nil, viewport: source, badge: badge,
                corner: 12, rotation: 0, reduceMotion: false, style: .dark, at: next.startedAt)
            XCTAssertNil(photo.animation(forKey: "flight"))
            XCTAssertNil(photo.contents)
        }
    }

    func testLateFirstLayoutUsesTheRemainingDimInsteadOfReplayingTheIris() throws {
        var shot = ShutterExposure(id: UUID(), waitsForLivePreview: true)
        let view = ShutterTransitionView()
        let mounted = shot.startedAt + 0.14
        view.present(shot, image: nil, viewport: CGRect(x: 0, y: 0, width: 320, height: 426),
                     badge: nil, corner: 12, rotation: 0, reduceMotion: false, style: .dark, at: mounted)
        let viewport = try XCTUnwrap(view.layer.sublayers?.last)
        let dim = try XCTUnwrap(viewport.animation(forKey: "dim"))
        XCTAssertEqual(viewport.convertTime(dim.beginTime, to: nil), shot.startedAt, accuracy: 0.001)
        XCTAssertEqual(dim.duration, ShutterExposure.dimDuration)
        XCTAssertTrue(viewport.sublayers?.allSatisfy(\.isHidden) ?? true)

        shot = ShutterExposure(id: UUID(), startedAt: shot.startedAt, waitsForLivePreview: true)
        view.present(shot, image: nil, viewport: viewport.frame, badge: nil, corner: 12,
                     rotation: 0, reduceMotion: false, style: .dark, at: shot.startedAt + 0.40)
        XCTAssertNil(viewport.animation(forKey: "dim"))
        XCTAssertEqual(viewport.opacity, 0)
    }

    func testShutterSchedulesReopeningByTheDeadlineAndShortensTheHoldForFreshFrames() throws {
        let image = try sample()
        var shot = ShutterExposure(id: UUID(), waitsForLivePreview: true)
        let source = CGRect(x: 0, y: 40, width: 320, height: 426)
        let badge = CGRect(x: 16, y: 530, width: 46, height: 46)
        let view = ShutterTransitionView()
        func show(at offset: TimeInterval) {
            view.present(shot, image: image, viewport: source, badge: badge, corner: 12,
                rotation: 0, reduceMotion: false, style: .dark, at: shot.startedAt + offset)
        }
        show(at: 0)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let blade = try XCTUnwrap(view.layer.sublayers?.last?.sublayers?.first?.sublayers?.first?.mask as? CAShapeLayer)
        let fallback = try XCTUnwrap(blade.animation(forKey: "path") as? CAKeyframeAnimation)
        XCTAssertEqual(fallback.duration, ShutterExposure.maximumPreviewWait + ShutterIrisTiming.opening, accuracy: 0.001)
        let fallbackOpening = try XCTUnwrap(fallback.keyTimes?.first {
            $0.doubleValue * fallback.duration > ShutterIrisTiming.closing + 0.01
        }).doubleValue * fallback.duration
        XCTAssertEqual(fallbackOpening, ShutterExposure.maximumPreviewWait, accuracy: 0.001)
        show(at: 0.25)
        XCTAssertNil(photo.animation(forKey: "flight"))

        let delay = 0.28
        let resumedAt = shot.startedAt + delay
        shot.previewResumedAt = resumedAt
        show(at: delay)
        let opening = try XCTUnwrap(blade.animation(forKey: "path") as? CAKeyframeAnimation)
        XCTAssertEqual(blade.convertTime(opening.beginTime, to: nil), shot.startedAt, accuracy: 0.001)
        let shortenedOpening = try XCTUnwrap(opening.keyTimes?.first {
            $0.doubleValue * opening.duration > ShutterIrisTiming.closing + 0.01
        }).doubleValue * opening.duration
        XCTAssertEqual(shortenedOpening, delay, accuracy: 0.001)
        XCTAssertEqual(opening.duration, delay + ShutterIrisTiming.opening, accuracy: 0.001)
        let flight = try XCTUnwrap(photo.animation(forKey: "flight"))
        XCTAssertEqual(photo.convertTime(flight.beginTime, to: nil), resumedAt + ShutterIrisTiming.opening, accuracy: 0.001)
    }

    func testRecentFramesFromBeforeExposureEndedCannotOpenTheIris() {
        let shot = ShutterExposure(id: UUID(), startedAt: 10, waitsForLivePreview: true)
        XCTAssertNil(shot.previewOpening(at: 10.20, exposureEndedAt: 10.16, frameCapturedAt: 10.19))
        XCTAssertNil(shot.previewOpening(at: 10.24, exposureEndedAt: 10.22, frameCapturedAt: 10.21))
        XCTAssertNil(shot.previewOpening(at: 10.30, exposureEndedAt: 10.12, frameCapturedAt: 10.15))
        XCTAssertEqual(shot.previewOpening(at: 10.24, exposureEndedAt: 10.20, frameCapturedAt: 10.23), 10.24)
        XCTAssertEqual(shot.previewOpening(at: 10.60, exposureEndedAt: nil, frameCapturedAt: nil),
                       shot.startedAt + ShutterExposure.maximumPreviewWait)
    }

    func testBadgeIsRevealedAtFlightArrivalAndLateImagesRevealDirectly() async throws {
        let source = CGRect(x: 0, y: 40, width: 320, height: 426)
        let badge = CGRect(x: 16, y: 530, width: 46, height: 46)
        let image = try sample()
        let view = ShutterTransitionView()
        var shot = ShutterExposure(id: UUID())
        shot.badgeSnapshot = RecentPhotoThumbnail(id: UUID(), image: nil)
        let arrival = shot.startedAt + ShutterIrisTiming.duration + ShutterExposure.flightDuration
        var revealed: [UUID] = []
        view.onBadgeReveal = { id in
            XCTAssertGreaterThanOrEqual(CACurrentMediaTime(), arrival - 0.01)
            revealed.append(id)
        }
        view.present(shot, image: image, viewport: source, badge: badge, corner: 12,
                     rotation: 0, reduceMotion: false, style: .dark, at: shot.startedAt)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertTrue(revealed.isEmpty)
        try await Task.sleep(for: .seconds(max(0, arrival - CACurrentMediaTime()) + 0.06))
        XCTAssertEqual(revealed, [shot.id])
        XCTAssertEqual(photo.opacity, 1)
        shot.badgeSnapshot = nil
        view.present(shot, image: image, viewport: source, badge: badge, corner: 12,
                     rotation: 0, reduceMotion: false, style: .dark)
        XCTAssertEqual(photo.opacity, 0)

        let late = ShutterExposure(id: UUID(), startedAt: CACurrentMediaTime() - 0.60)
        view.present(late, image: nil, viewport: source, badge: badge, corner: 12,
                     rotation: 0, reduceMotion: false, style: .dark, at: late.startedAt)
        view.present(late, image: image, viewport: source, badge: badge, corner: 12,
                     rotation: 0, reduceMotion: false, style: .dark)
        XCTAssertNil(view.layer.sublayers?.first?.animation(forKey: "flight"))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(revealed, [shot.id, late.id])
    }

    func testFlightInDarkCameraWithLightAppAppearance() async throws {
        try await checkPhoneTransition(scheme: .dark)
    }

    func testFlightInLightCameraWithDarkAppAppearance() async throws {
        try await checkPhoneTransition(scheme: .light)
    }

    func testVisiblePhasesAtPlaybackSpeedWithDelayedPreview() async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let view = ShutterTransitionView(frame: host.view.bounds)
        host.view.addSubview(view)
        let source = CameraFraming.centeredCrop(in: view.bounds, aspect: 0.75)
        let target = CGRect(x: 16, y: view.bounds.maxY - 84, width: 46, height: 46)
        let image = try sample()
        let shot = ShutterExposure(id: UUID())
        func present(_ image: UIImage?) {
            view.present(shot, image: image, viewport: source, badge: target,
                         corner: 12, rotation: 0, reduceMotion: false, style: .dark)
        }
        present(nil)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let iris = try XCTUnwrap(view.layer.sublayers?.last?.sublayers?.first)
        let blades = (iris.sublayers ?? []).compactMap { $0.mask as? CAShapeLayer }
        XCTAssertEqual(blades.count, AperturePose.bladeCount)
        let center = CGPoint(x: source.width / 2 + 1, y: source.height / 2 + 2)
        var delivered = false
        var closed = [TimeInterval]()
        var coveredByStill = false
        var travelling = [TimeInterval]()
        var reachedBadge = false
        while CACurrentMediaTime() - shot.startedAt < 1.65 {
            let time = CACurrentMediaTime() - shot.startedAt
            if time >= 0.373, !delivered {
                present(image)
                delivered = true
            }
            if blades.contains(where: { $0.presentation()?.path?.contains(center) == true }) {
                closed.append(time)
            }
            if let frame = photo.presentation(), frame.opacity > 0.05 {
                if frame.opacity > 0.5 {
                    coveredByStill = coveredByStill || frame.bounds.width >= source.width - 1
                    if frame.bounds.width > target.width + 2 {
                        travelling.append(time)
                    }
                }
                if target.insetBy(dx: 16, dy: 16).contains(frame.position) {
                    reachedBadge = true
                }
            }
            try await Task.sleep(for: .milliseconds(12))
        }
        func span(_ observations: [TimeInterval]) -> TimeInterval {
            (observations.last ?? 0) - (observations.first ?? 0)
        }
        XCTAssertFalse(closed.isEmpty, "At least one presented frame must fully cover the finder")
        XCTAssertLessThan(span(closed), 0.10, "A delayed thumbnail must not hold the iris closed")
        XCTAssertFalse(coveredByStill)
        XCTAssertGreaterThan(span(travelling), 0.18)
        XCTAssertTrue(reachedBadge)
        XCTAssertEqual(photo.position, CGPoint(x: target.midX, y: target.midY))
        print("shutter_visible_phases closed_ms=\(Int(span(closed) * 1000)) travel_ms=\(Int(span(travelling) * 1000))")
    }

    private func checkPhoneTransition(scheme: ColorScheme) async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let image = try sample()
        let exposure = ShutterExposure(id: UUID(), startedAt: CACurrentMediaTime() + 30)
        let container = try ModelContainer(for: Photo.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let host = UIHostingController(rootView: IPhoneCameraPage(showsPicker: false) {
            Image(systemName: "bolt.slash.fill").cameraTool(compact: true)
            Image(systemName: "drop.halffull").cameraTool(compact: true)
        } content: {
            cameraFixture(image, exposure: exposure)
        }
        .modifier(CameraColorScheme(scheme: scheme))
        .modelContainer(container).preferredColorScheme(scheme == .dark ? .light : .dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let view = try await flightView(in: host.view)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let viewport = try XCTUnwrap(view.layer.sublayers?.last?.frame)
        XCTAssertNotNil(photo.animation(forKey: "flight"))
        XCTAssertEqual(photo.bounds.width, 46, accuracy: 1)
        XCTAssertGreaterThan(photo.frame.minY, viewport.maxY)
        XCTAssertLessThan(photo.position.x, viewport.midX)
        XCTAssertFalse(view.isUserInteractionEnabled)
        let iris = try XCTUnwrap(view.layer.sublayers?.last?.sublayers?.first)
        let finishes = (iris.sublayers ?? []).compactMap { $0 as? CAGradientLayer }
        XCTAssertEqual(finishes.count, AperturePose.bladeCount)
        let tones = try finishes.flatMap { finish in
            try XCTUnwrap(finish.colors as? [CGColor]).map { try XCTUnwrap($0.components?.first) }
        }
        let highlight = try XCTUnwrap(tones.max())
        let shadow = try XCTUnwrap(tones.min())
        if scheme == .light {
            XCTAssertGreaterThan(shadow, 0.45)
            XCTAssertLessThan(highlight, 0.85)
        } else {
            XCTAssertLessThan(highlight, 0.32)
        }
        XCTAssertGreaterThan(highlight - shadow, 0.14)

        let start = view.layer.convertTime(exposure.startedAt, from: nil)
        view.layer.speed = 0
        // Sample the render server on a 25 fps clock. Export all frames only for motion review.
        let export = ProcessInfo.processInfo.environment["JUSTSHOOT_EXPORT_SHUTTER_FRAMES"] == "1"
        let keyFrames = [4, 8, 13, 20, 29, 37]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format)
        for index in export ? Array(0...39) : keyFrames {
            view.layer.timeOffset = start + Double(index) / 25
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(45))
            let frame = try XCTUnwrap(photo.presentation())
            if frame.opacity > 0.01 {
                XCTAssertLessThanOrEqual(frame.bounds.width, viewport.width * 0.38 + 1)
            }
            if index == 13 {
                XCTAssertGreaterThan(frame.opacity, 0.9)
                XCTAssertGreaterThan(frame.bounds.width, photo.bounds.width)
                XCTAssertGreaterThan(frame.position.y, viewport.midY)
            }
            let screenshot = renderer.image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: screenshot)
            attachment.name = String(format: "shutter-%@-%02d", scheme == .dark ? "dark" : "light", index)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testRotatingDuringFlightRetargetsFromTheVisiblePhotoAndKeepsArrivalTime() async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let view = ShutterTransitionView(frame: host.view.bounds)
        host.view.addSubview(view)
        let image = try sample()
        let source = CGRect(x: 0, y: 60, width: 320, height: 426)
        let left = CGRect(x: 16, y: 560, width: 46, height: 46)
        let right = CGRect(x: 370, y: 190, width: 56, height: 56)
        let shot = ShutterExposure(id: UUID(), startedAt: CACurrentMediaTime() + 5)
        view.present(shot, image: image, viewport: source, badge: left, corner: 12, rotation: .pi / 2,
                     reduceMotion: false, style: .dark, at: shot.startedAt)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let original = try XCTUnwrap(photo.animation(forKey: "flight"))
        let startAnimations = try XCTUnwrap((original as? CAAnimationGroup)?.animations).compactMap { $0 as? CABasicAnimation }
        let startRotation = try XCTUnwrap(startAnimations.first { $0.keyPath == "transform.rotation.z" }?.fromValue as? CGFloat)
        XCTAssertEqual(startRotation, .pi / 2, accuracy: 0.001)
        let startBounds = try XCTUnwrap(startAnimations.first { $0.keyPath == "bounds" }?.fromValue as? CGRect)
        XCTAssertEqual(startBounds.width / startBounds.height, source.height / source.width, accuracy: 0.001)
        let arrival = original.beginTime + original.duration
        let middle = original.beginTime + original.duration * 0.45
        view.layer.speed = 0
        view.layer.timeOffset = middle
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(60))
        let before = try XCTUnwrap(photo.presentation())
        let departingPosition = before.position
        let departingWidth = before.bounds.width
        // Rotation alone must retarget a square badge, whose layout frame does not change.
        view.present(shot, image: nil, viewport: source, badge: left, corner: 12, rotation: -.pi / 2,
                     reduceMotion: false, style: .dark, at: middle)
        let turned = try XCTUnwrap(photo.animation(forKey: "flight") as? CAAnimationGroup)
        XCTAssertLessThan(turned.duration, original.duration)
        let z = try XCTUnwrap(turned.animations?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == "transform.rotation.z" })
        XCTAssertEqual(try XCTUnwrap(z.toValue as? CGFloat), -.pi / 2, accuracy: 0.01)

        let wide = CGRect(x: 0, y: 30, width: 426, height: 320)
        view.present(shot, image: nil, viewport: wide, badge: right, corner: 0, rotation: .pi,
                     reduceMotion: false, style: .dark, at: middle)
        let redirected = try XCTUnwrap(photo.animation(forKey: "flight") as? CAAnimationGroup)
        XCTAssertEqual(redirected.beginTime + redirected.duration, arrival, accuracy: 0.005)
        let movement = try XCTUnwrap(redirected.animations?.first as? CAKeyframeAnimation)
        let path = try XCTUnwrap(movement.path)
        var first = CGPoint.zero
        var curved = false
        path.applyWithBlock { element in
            switch element.pointee.type {
            case .moveToPoint: first = element.pointee.points[0]
            case .addQuadCurveToPoint: curved = true
            default: break
            }
        }
        XCTAssertTrue(curved)
        XCTAssertEqual(first.x, departingPosition.x, accuracy: 1)
        XCTAssertEqual(first.y, departingPosition.y, accuracy: 1)
        let size = try XCTUnwrap(redirected.animations?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == "bounds" })
        XCTAssertEqual(try XCTUnwrap(size.fromValue as? CGRect).width, departingWidth, accuracy: 1)
        XCTAssertEqual(photo.position, CGPoint(x: right.midX, y: right.midY))
        XCTAssertEqual(photo.bounds.size, right.size)
    }

    func testTabletOverlayResolvesTheRightHandBadge() async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let image = try sample()
        let feedback = CameraShutterTransition(exposure: ShutterExposure(id: UUID(), startedAt: CACurrentMediaTime() + 30),
            image: image, viewfinderCorner: 0, badgeRotation: .zero, reduceMotion: false)
        let layout = IPadCameraLayout(aspect: 0.75, showsPicker: false, toolCount: 3, zoomCount: 4,
            permissionCount: 0, shutterTransition: feedback) { _ in
            Color.gray
        } tools: { _ in EmptyView() } shutter: { Color.white.frame(width: 72, height: 72) } recentPhoto: {
            Color.gray.frame(width: 56, height: 56)
                .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.recentPhoto: $0] }
        } zoom: { EmptyView() } picker: { EmptyView() } overlays: { _ in EmptyView() }
        let host = UIHostingController(rootView: layout)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let view = try await flightView(in: host.view)
        let photo = try XCTUnwrap(view.layer.sublayers?.first)
        let viewport = try XCTUnwrap(view.layer.sublayers?.last?.frame)
        XCTAssertEqual(photo.bounds.size, CGSize(width: 56, height: 56))
        XCTAssertEqual(photo.position.x, viewport.maxX - 60, accuracy: 1)
        XCTAssertGreaterThan(photo.position.y, viewport.midY)
    }

    private func flightView(in root: UIView) async throws -> ShutterTransitionView {
        func canvas(in view: UIView) -> ShutterTransitionView? {
            (view as? ShutterTransitionView) ?? view.subviews.lazy.compactMap { canvas(in: $0) }.first
        }
        let deadline = CACurrentMediaTime() + 3
        while canvas(in: root)?.layer.sublayers?.first?.animation(forKey: "flight") == nil,
              CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return try XCTUnwrap(canvas(in: root))
    }

    private func sample() throws -> UIImage {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "vault-torii", withExtension: "jpg"))
        return try XCTUnwrap(UIImage(contentsOfFile: url.path))
    }

    private func cameraFixture(_ image: UIImage, exposure: ShutterExposure) -> some View {
        let preview = CapturePreview(id: exposure.id, filterName: "test", image: image)
        return IPhoneCameraLayout(showsPicker: false) {
            Color.black.aspectRatio(0.75, contentMode: .fit).overlay {
                Image(uiImage: image).resizable().scaledToFill()
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.viewfinder: $0] }
        } focalLengths: {
            FocalLengthStrip(focalInfo: .placeholder, current: FocalLengthOption(35),
                contentRotation: .zero) { _ in }
        } pickerRows: {
            EmptyView()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            IPhoneCameraCaptureBar {
                RecentPhotosBadge(lastThumbnailHint: .constant(nil), pendingPreview: preview,
                    isShutterBusy: false, isProcessing: false, controlRotationAngle: .zero, orientation: .portrait)
            } shutter: {
                CameraShutterButton(isCapturing: false, isPreparingFilm: false, canCapture: true,
                    isPressed: false, action: {})
            } filmPicker: {
                FilmSourceCoverThumbnail(source: .preset(.fujiProvia100F)).frame(width: 46, height: 46)
            }
        }
        .modifier(CameraShutterTransition(exposure: exposure, image: image, viewfinderCorner: 12, badgeRotation: .zero, reduceMotion: false))
    }
}
