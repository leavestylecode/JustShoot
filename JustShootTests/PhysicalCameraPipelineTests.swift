import XCTest
import SwiftData
import SwiftUI
import CoreImage
import CoreLocation
import ImageIO
import AVFoundation
@preconcurrency import Photos
@testable import JustShoot

/// Explicitly opt in on a connected, unlocked device. Configuration checks take no
/// photos; framing checks retain temporary attachments without a Photos import.
/// Delivery and process-recovery checks explicitly opt in to importing assets into Photos.
/// Ordinary test runs never capture. Use a stationary, textured subject for framing.
final class PhysicalCameraPipelineTests: XCTestCase {
    @MainActor
    func testCameraEntryOpensTheCoverAndPresentsAFilmFrameWithoutTakingAPhoto() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_CAMERA_ENTRY"] == "1" else {
            throw XCTSkip("Enable live viewfinder validation on an authorized physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
            "Camera permission must already be authorized")
        try XCTSkipUnless(PHPhotoLibrary.authorizationStatus(for: .readWrite) != .notDetermined
            && CLLocationManager().authorizationStatus != .notDetermined,
            "Set Photos and location permissions before running without prompts")
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let source = FilmSource.preset(.fujiProvia100F)
        let key = "camera-entry-validation"
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: source, curve: .builtIn(.none))
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        for attempt in 1...2 {
            let camera = CameraManager()
            window.rootViewController = UIHostingController(rootView: ValidationViewfinder(camera: camera,
                key: key, texture: texture, profile: source.captureRenderProfile, showsEntryCover: true))
            window.makeKeyAndVisible()
            defer {
                camera.stopSession()
                window.rootViewController = nil
            }
            XCTAssertTrue(camera.entryPreparation.coversContent)
            camera.setPhotoCaptureMode(.quality, sound: false)
            camera.updateEntryLUT(expectedKey: key, preparedKey: key)
            // Leave the capture pipeline pending so this exercises its independent gate.
            let requestedAt = ProcessInfo.processInfo.systemUptime
            camera.requestCameraPermission()
            let deadline = ContinuousClock.now + .seconds(8)
            while !camera.entryPreparation.isPreviewRevealed, camera.entryPreparation.failure == nil,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(camera.entryPreparation.isPreviewRevealed, camera.entryPreparation.pendingRequirements)
            XCTAssertFalse(camera.entryPreparation.isRevealed)
            XCTAssertNil(camera.beginCaptureAdmission())
            let revealMS = Diagnostics.milliseconds(since: requestedAt)
            let presentationDeadline = ContinuousClock.now + .seconds(2)
            while camera.previewFrames.presentedFrame?.lutKey != key, ContinuousClock.now < presentationDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(camera.previewFrames.presentedFrame?.lutKey, key)
            print("camera_entry_validation attempt=\(attempt) cover_open_ms=\(revealMS) presented_frame_ms=\(Diagnostics.milliseconds(since: requestedAt))")
            if #available(iOS 18.0, *), let session = camera.session, session.supportsControls {
                while session.controlsDelegate == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertNotNil(session.controlsDelegate)
                XCTAssertFalse(session.controls.isEmpty)
            }

            if attempt == 2, let ultraWide = camera.focalInfo.ultraWideConstituent,
               let wideOption = camera.focalInfo.options.first(where: { $0.mm == ultraWide.nativeMm }) {
                let original = camera.currentFocalLength
                camera.updateEntryPipelineReady(true)
                let tele = camera.focalInfo.teleConstituent.flatMap { lens in
                    camera.focalInfo.options.first { $0.mm == lens.nativeMm }
                }
                for target in ([wideOption, original, tele, wideOption, original] as [FocalLengthOption?]).compactMap({ $0 })
                    where target != camera.currentFocalLength {
                    let selectedAt = ProcessInfo.processInfo.systemUptime
                    camera.setFocalLength(target)
                    XCTAssertEqual(camera.currentFocalLength, target)
                    let settledDeadline = ContinuousClock.now + .seconds(8)
                    let metal = try XCTUnwrap(cameraMetalView(in: window))
                    var maximumPresentedAge = 0.0
                    while camera.capturePreview(lutKey: key) == nil, ContinuousClock.now < settledDeadline {
                        XCTAssertEqual(metal.alpha, 1)
                        if let frame = camera.previewFrames.presentedFrame {
                            XCTAssertEqual(frame.lutKey, key)
                            maximumPresentedAge = max(maximumPresentedAge,
                                ProcessInfo.processInfo.systemUptime - frame.capturedAt)
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertNotNil(camera.capturePreview(lutKey: key), "A graded frame for \(target.mm)mm must reach the preview")
                    print("camera_focal_validation focal_mm=\(target.rawValue) capturable_preview_ms=\(Diagnostics.milliseconds(since: selectedAt)) max_presented_age_ms=\(maximumPresentedAge * 1000)")
                }
            }
        }
        #endif
    }

    @MainActor
    private func cameraMetalView(in view: UIView) -> CameraPreviewMetalView? {
        if let metal = view as? CameraPreviewMetalView { return metal }
        return view.subviews.lazy.compactMap { self.cameraMetalView(in: $0) }.first
    }

    @MainActor
    func testHDREntryKeepsDeliveringPreviewAcrossRepeatedNavigation() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_CAMERA_ENTRY"] == "1" else {
            throw XCTSkip("Enable live viewfinder validation on an authorized physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            && PHPhotoLibrary.authorizationStatus(for: .readWrite) != .notDetermined
            && CLLocationManager().authorizationStatus != .notDetermined, "Set permissions before running without prompts")
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let source = FilmSource.preset(.kodakPortra400)
        let key = "hdr-camera-entry-regression"
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: source, curve: .builtIn(.crossProcess))
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)

        for attempt in 1...4 {
            let camera = CameraManager()
            let start = ProcessInfo.processInfo.systemUptime
            window.rootViewController = UIHostingController(rootView: ValidationViewfinder(camera: camera,
                key: key, texture: texture, profile: source.captureRenderProfile, showsEntryCover: true)
                .onDisappear { camera.stopSession() })
            window.makeKeyAndVisible()
            defer {
                window.rootViewController = nil
                if camera.readiness != .idle { camera.stopSession() }
            }
            camera.setPhotoCaptureMode(.hdr, sound: false)
            camera.updateEntryPipelineReady(true)
            camera.updateEntryLUT(expectedKey: key, preparedKey: key)
            camera.requestCameraPermission()

            let entryDeadline = ContinuousClock.now + .seconds(8)
            while !camera.entryPreparation.isRevealed, camera.entryPreparation.failure == nil,
                  ContinuousClock.now < entryDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(camera.entryPreparation.isRevealed, camera.entryPreparation.pendingRequirements)
            let entryMS = Diagnostics.milliseconds(since: start)
            let frameAtEntry = camera.previewHealth().frameID
            let sampleUntil = ContinuousClock.now + .milliseconds(attempt == 1 ? 2_500 : 600)
            var maxFrameAge: TimeInterval = 0
            var maxMainGap: TimeInterval = 0
            var lastSample = ProcessInfo.processInfo.systemUptime
            repeat {
                try await Task.sleep(for: .milliseconds(30))
                let now = ProcessInfo.processInfo.systemUptime
                maxMainGap = max(maxMainGap, now - lastSample)
                lastSample = now
                if let frameAt = camera.previewHealth().lastFrameAt {
                    maxFrameAge = max(maxFrameAge, now - frameAt)
                }
            } while ContinuousClock.now < sampleUntil
            XCTAssertGreaterThan(camera.previewHealth().frameID, frameAtEntry + 4)
            XCTAssertLessThan(maxFrameAge, 0.5)
            XCTAssertLessThan(maxMainGap, 0.5)
            let closingAt = ProcessInfo.processInfo.systemUptime
            window.rootViewController = nil
            let unmountMS = (ProcessInfo.processInfo.systemUptime - closingAt) * 1_000
            try await Task.sleep(for: .milliseconds(40))
            let closeMS = (ProcessInfo.processInfo.systemUptime - closingAt) * 1_000
            print("hdr_camera_navigation attempt=\(attempt) entry_ms=\(entryMS) max_frame_age_ms=\(maxFrameAge * 1_000) max_main_gap_ms=\(maxMainGap * 1_000) unmount_ms=\(unmountMS) close_probe_ms=\(closeMS)")
            XCTAssertLessThan(unmountMS, 100)
            XCTAssertLessThan(closeMS, 200)
        }
        #endif
    }

    @MainActor
    func testHDRPreferenceCapabilityOnDevice() async throws {
        #if targetEnvironment(simulator)
        let expected = false
        #else
        let expectation = ProcessInfo.processInfo.environment["JUSTSHOOT_EXPECT_HDR_CAPTURE"]
        try XCTSkipUnless(expectation == "1" || expectation == "0", "Set the expected still-photo capability for the test device")
        let expected = expectation == "1"
        #endif
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        let supported = await CameraManager.deviceSupportsHDRCapture()
        XCTAssertEqual(supported, expected)
        XCTAssertEqual(AVCaptureDevice.authorizationStatus(for: .video), authorization)
    }

    @MainActor
    func testShutterTransitionDuringOneExposureWithoutSavingToPhotos() async throws {
        try await verifyShutterTransition(sound: .automatic, flash: .off)
    }

    @MainActor
    func testShutterTransitionWithForcedSoundAndFlashWithoutSavingToPhotos() async throws {
        try await verifyShutterTransition(sound: .on, flash: .on)
    }

    @MainActor
    func testShutterTransitionWithForcedSoundWithoutSavingToPhotos() async throws {
        try await verifyShutterTransition(sound: .on, flash: .off)
    }

    @MainActor
    func testMutedShutterTransitionWithoutSavingToPhotos() async throws {
        try await verifyShutterTransition(sound: .off, flash: .off)
    }

    @MainActor
    private func verifyShutterTransition(sound: ShutterSoundMode, flash: FlashMode) async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_SHUTTER_TRANSITION"] == "1" else {
            throw XCTSkip("Opt in to one physical exposure without a Photos import")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = CapturePipeline(journal: CaptureJournal(root: root))
        let container = try ModelContainer(for: Photo.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        await pipeline.configure(container: container)
        let camera = CameraManager()
        defer { camera.stopSession() }
        camera.setShutterSound(sound)
        camera.flashMode = flash
        let source = FilmSource.preset(.fujiProvia100F)
        let key = "shutter-transition-validation"
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: source, curve: .builtIn(.none))
        try await PreviewMetalResources.warmUpForRenderer()
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ValidationViewfinder(camera: camera, key: key,
            texture: texture, profile: source.captureRenderProfile, pipeline: pipeline, container: container))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        camera.setEntrySceneActive(true)
        camera.updateEntryPipelineReady(true)
        camera.updateEntryLUT(expectedKey: key, preparedKey: key)
        camera.setPhotoCaptureMode(.quality, sound: false)
        camera.requestCameraPermission()
        let deadline = ContinuousClock.now + .seconds(30)
        while (!camera.entryPreparation.isRevealed || !camera.isReadyToCapture), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let token = try XCTUnwrap(camera.beginCaptureAdmission())
        defer { camera.cancelCaptureAdmission(token) }
        let trace = DiagnosticTrace(id: token.id.uuidString)
        let reserved = await pipeline.reserve(lutBytes: lut.byteCount, id: token.id)
        XCTAssertEqual(try XCTUnwrap(reserved), token.id)
        defer { pipeline.cancelReservation(token.id) }
        let preview = await camera.waitForCapturePreview(lutKey: key, admission: token)
        let frame = try XCTUnwrap(preview)
        let recipe = CaptureRecipe(id: token.id, captureDate: .now, filterName: source.photoFilterName,
            displayLabel: nil, focalLength: token.focalLength, outputQuality: nil, profile: source.captureRenderProfile,
            grainSeed: frame.grainSeed, location: nil, lutDimension: lut.dimension, chromaticSceneCCT: nil)
        let overlay = ShutterTransitionView(frame: window.bounds)
        window.addSubview(overlay)
        defer { overlay.cancelBadgeReveal() }
        let viewport = CameraFraming.centeredCrop(in: overlay.bounds, aspect: camera.previewAspectRatio)
        let badge = CGRect(x: viewport.minX, y: viewport.maxY - 46, width: 46, height: 46)
        var exposure: ShutterExposure?
        var resumeTask: Task<Void, any Error>?
        defer { resumeTask?.cancel() }
        var nativeFinished = false
        var previewDelay: TimeInterval?
        var previewImage: UIImage?
        var stillSize: CGSize?
        var reopeningFrameAge: TimeInterval?
        var firstPostExposureFrame: TimeInterval?
        var badgeRevealTimes: [TimeInterval] = []
        overlay.onBadgeReveal = { id in
            XCTAssertEqual(id, token.id)
            badgeRevealTimes.append(CACurrentMediaTime())
        }
        func present() {
            guard let exposure else { return }
            overlay.present(exposure, image: previewImage, viewport: viewport, badge: badge,
                corner: 12, rotation: 0, reduceMotion: false, style: overlay.traitCollection.userInterfaceStyle)
        }
        let observation = pipeline.$lastPreview.compactMap { $0 }.sink { preview in
            guard let exposure, preview.id == exposure.id else { return }
            previewDelay = CACurrentMediaTime() - exposure.startedAt
            previewImage = preview.image
            present()
        }
        defer { observation.cancel() }
        camera.capturePhoto(admission: token, previewFrame: frame, trace: trace, onWillCapture: { startedAt in
            let moment = ShutterExposure(id: token.id, startedAt: startedAt, waitsForLivePreview: true)
            exposure = moment
            present()
            resumeTask = Task { @MainActor in
                let resumedAt = try await moment.waitForLivePreview(from: camera) {
                    exposure?.nativeExposureEndedAt
                }
                reopeningFrameAge = camera.previewFrames.presentedFrame.map { resumedAt - $0.capturedAt }
                exposure?.previewResumedAt = resumedAt
                present()
            }
        }, onExposureComplete: { endedAt in
            exposure?.nativeExposureEndedAt = endedAt
            pipeline.preparePreview(frame.orientedForCapture(rotationAngle: token.rotationAngle), recipe: recipe, lut: lut)
        }) { result in
            switch result {
            case let .success(capture):
                stillSize = CIImage(data: capture.imageData, options: [.applyOrientationProperty: true])?.extent.size
            case let .failure(error):
                XCTFail("Native shutter failed: \(error)")
            }
            nativeFinished = true
        }
        // Sample the presentation layer while the native delivery completes independently.
        let timeout = ContinuousClock.now + .seconds(15)
        var observedFlight = false
        var irisCoveredCenter = false
        var irisClearedCenter = false
        let center = CGPoint(x: viewport.width / 2 + 1, y: viewport.height / 2 + 2)
        var inputAge: TimeInterval = 0
        var presentedAge: TimeInterval = 0
        var mainGap: TimeInterval = 0
        var finderCovered = false
        var latestPoll = ProcessInfo.processInfo.systemUptime
        while ContinuousClock.now < timeout {
            let now = ProcessInfo.processInfo.systemUptime
            if let exposure, CACurrentMediaTime() - exposure.startedAt < 2 {
                mainGap = max(mainGap, now - latestPoll)
                if let last = camera.previewHealth().lastFrameAt { inputAge = max(inputAge, now - last) }
                if let current = camera.previewFrames.presentedFrame, let last = current.presentedAt {
                    presentedAge = max(presentedAge, now - last)
                    if firstPostExposureFrame == nil, let ended = exposure.nativeExposureEndedAt, current.capturedAt >= ended {
                        firstPostExposureFrame = last - exposure.startedAt
                    }
                }
            }
            latestPoll = now
            if let iris = overlay.layer.sublayers?.last?.sublayers?.first, let visible = iris.presentation() {
                let covered = !visible.isHidden && (iris.sublayers ?? []).contains { layer in
                    (layer.mask as? CAShapeLayer)?.presentation()?.path?.contains(center) == true
                }
                if covered { irisCoveredCenter = true }
                else if irisCoveredCenter { irisClearedCenter = true }
            }
            if let photo = overlay.layer.sublayers?.first?.presentation(), photo.opacity > 0.8 {
                finderCovered = finderCovered || photo.bounds.width >= viewport.width - 1
                if photo.bounds.width > badge.width + 1, photo.bounds.width < viewport.width - 1 {
                    observedFlight = true
                }
            }
            if nativeFinished, let exposure, CACurrentMediaTime() - exposure.startedAt > ShutterExposure.lifetime,
               firstPostExposureFrame != nil, !badgeRevealTimes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(12))
        }
        XCTAssertTrue(nativeFinished)
        XCTAssertTrue(irisCoveredCenter, "The displayed shutter blades must close over the viewfinder")
        XCTAssertTrue(irisClearedCenter, "The displayed shutter blades must reopen")
        XCTAssertFalse(finderCovered)
        let still = try XCTUnwrap(stillSize)
        let thumbnail = try XCTUnwrap(previewImage).size
        XCTAssertEqual(thumbnail.width / thumbnail.height, still.width / still.height, accuracy: 0.02)
        print("physical_shutter_orientation capture_deg=\(token.rotationAngle ?? -1) preview=\(thumbnail) still=\(still)")
        let delay = try XCTUnwrap(previewDelay)
        let shot = try XCTUnwrap(exposure)
        let reopeningDelay = try XCTUnwrap(shot.previewResumedAt) - shot.startedAt
        let reopeningAge = try XCTUnwrap(reopeningFrameAge)
        let flightDeadline = reopeningDelay + ShutterIrisTiming.opening + ShutterExposure.flightGrace
        if delay < flightDeadline - 0.03 { XCTAssertTrue(observedFlight) }
        if delay > flightDeadline + 0.03 { XCTAssertFalse(observedFlight) }
        XCTAssertGreaterThanOrEqual(reopeningDelay, ShutterIrisTiming.earliestOpening - 0.001)
        XCTAssertLessThanOrEqual(reopeningDelay, ShutterExposure.maximumPreviewWait + 0.001)
        XCTAssertEqual(badgeRevealTimes.count, 1)
        let badgeDelay = try XCTUnwrap(badgeRevealTimes.first) - shot.startedAt
        if observedFlight {
            let arrival = max(delay, reopeningDelay + ShutterIrisTiming.opening) + ShutterExposure.flightDuration
            XCTAssertGreaterThanOrEqual(badgeDelay, arrival - 0.01)
        }
        let postExposureFrame = try XCTUnwrap(firstPostExposureFrame)
        print("physical_shutter_transition preview_after_exposure_ms=\(Int(delay * 1_000)) flight_observed=\(observedFlight)")
        print("physical_shutter_preview input_age_ms=\(inputAge * 1_000) presented_age_ms=\(presentedAge * 1_000) main_gap_ms=\(mainGap * 1_000) finder_covered_by_still=\(finderCovered) reopen_after_exposure_ms=\(reopeningDelay * 1_000) reopened_frame_age_ms=\(reopeningAge * 1_000) first_post_exposure_frame_ms=\(postExposureFrame * 1_000) badge_reveal_ms=\(badgeDelay * 1_000)")

        if #available(iOS 18.0, *) {
            let log = String(decoding: try await DiagnosticLogStore.shared.snapshot(), as: UTF8.self)
            let shotLines = log.split(separator: "\n").filter { $0.contains("run=\(Diagnostics.runID) id=\(trace.id) ") }
            let route = try XCTUnwrap(shotLines.first { $0.contains("event=shutter_sound_route ") })
            let request = shotLines.filter { $0.contains("event=shutter_audio_feedback_begin ") }
            let playback = shotLines.filter { $0.contains("event=shutter_audio_feedback_end ") }
            let capture = try XCTUnwrap(shotLines.first { $0.contains("event=exposure_begin_native ") })
            XCTAssertTrue(capture.contains("flash_enabled=\(flash == .on)"))
            if route.contains("supported=true") { XCTAssertTrue(route.contains("native_suppressed=true")) }
            let expectsPlayback = sound != .off && route.contains("native_suppressed=true")
            XCTAssertEqual(request.count, expectsPlayback ? 1 : 0)
            XCTAssertEqual(playback.count, expectsPlayback ? 1 : 0)
            if expectsPlayback {
                let requestLine = try XCTUnwrap(request.first)
                let timing = try XCTUnwrap(requestLine.split(separator: " ").first { $0.hasPrefix("callback_to_request_ms=") })
                XCTAssertLessThan(try XCTUnwrap(Double(timing.dropFirst("callback_to_request_ms=".count))), 50)
                let result = try XCTUnwrap(playback.first)
                if sound == .on { XCTAssertTrue(result.contains("status=routed_player")) }
                else { XCTAssertTrue(result.contains("status=system_sound") || result.contains("status=routed_player")) }
            }
        }
        #endif
    }

    @MainActor
    func testHDRShutterRendersProRAWWithoutSavingToPhotos() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_HDR_CAPTURE"] == "1" else {
            throw XCTSkip("Enable HDR capture validation on a physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        try XCTSkipUnless(PhotoCaptureMode.supportsHDR, "HDR capture requires iOS 18")
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
            "Camera permission must already be authorized")
        let camera = CameraManager()
        defer { camera.stopSession() }
        let source = FilmSource.preset(.fujiProvia100F)
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: source, curve: .builtIn(.none))
        let key = "hdr-capture-validation"
        try await PreviewMetalResources.warmUpForRenderer()
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
        let scene = try await TestWindowScene.foreground()
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ValidationViewfinder(camera: camera,
            key: key, texture: texture, profile: source.captureRenderProfile))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousWindow?.makeKey() }
        camera.setEntrySceneActive(true)
        camera.updateEntryPipelineReady(true)
        camera.updateEntryLUT(expectedKey: key, preparedKey: key)
        camera.requestCameraPermission()
        let deadline = ContinuousClock.now + .seconds(30)
        while !(camera.entryPreparation.isRevealed && camera.isReadyToCapture), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(camera.isReadyToCapture)
        guard let format = camera.rawCaptureFormat, format.kind == .appleProRAW else {
            throw XCTSkip("An Apple ProRAW camera is required")
        }
        let ordinaryStillUsesDeferredDelivery = camera.usesDeferredPhotoDelivery
        // Configure an output that supports direct still delivery even on 24 MP devices.
        camera.setPhotoCaptureMode(.livePhoto, sound: false)
        let switchDeadline = ContinuousClock.now + .seconds(10)
        while (!camera.isReadyToCapture || camera.usesDeferredPhotoDelivery), ContinuousClock.now < switchDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(camera.usesDeferredPhotoDelivery)
        XCTAssertEqual(camera.directHDRCaptureFormat, format)
        let admission = try XCTUnwrap(camera.beginCaptureAdmission())
        defer { camera.cancelCaptureAdmission(admission) }
        let preview = await camera.waitForCapturePreview(lutKey: key, admission: admission)
        let frame = try XCTUnwrap(preview)
        let result: Result<CaptureResult, CameraCaptureFailure> = await withCheckedContinuation { continuation in
            camera.capturePhoto(admission: admission, raw: true, expectedRAWFormat: format,
                hdr: true, previewFrame: frame) { continuation.resume(returning: $0) }
        }
        let capture = try result.get()
        XCTAssertNil(capture.deferredPhoto)
        let raw = try XCTUnwrap(CGImageSourceCreateWithData(capture.imageData as CFData, nil))
        XCTAssertTrue(RawFilmRenderer.isDNG(raw))
        XCTAssertNil(capture.livePhotoMovieURL)
        let recipe = CaptureRecipe(id: admission.id, captureDate: .now, filterName: source.photoFilterName,
            displayLabel: nil, focalLength: admission.focalLength, outputQuality: nil, profile: source.captureRenderProfile,
            grainSeed: frame.grainSeed, location: nil, lutDimension: lut.dimension, chromaticSceneCCT: nil,
            photoDisplayTime: nil, raw: RawCaptureRecipe(unifiedLUT: lut), plan: .resolve(mode: .hdr, directHDRAvailable: true),
            frozenChromaticGain: frame.chromaticGain, lutIntensity: frame.lutIntensity)
        let rendered = await Task.detached {
            CapturePhotoRenderer.render(source: capture.imageData, recipe: recipe, lut: lut,
                rawLUT: nil, grainSeed: recipe.grainSeed)
        }.value
        let bytes = try XCTUnwrap(rendered)
        let image = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(image) as String?, "public.heic")
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        let width = try XCTUnwrap(properties[kCGImagePropertyPixelWidth as String] as? Int)
        let height = try XCTUnwrap(properties[kCGImagePropertyPixelHeight as String] as? Int)
        XCTAssertGreaterThan(width * height, 10_000_000)
        XCTAssertLessThanOrEqual(width * height, 12_600_000)
        camera.setPhotoCaptureMode(.quality)
        let restoreDeadline = ContinuousClock.now + .seconds(10)
        while !camera.isReadyToCapture, ContinuousClock.now < restoreDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(camera.isReadyToCapture)
        XCTAssertEqual(camera.usesDeferredPhotoDelivery, ordinaryStillUsesDeferredDelivery)
        #endif
    }

    @MainActor
    func testStationaryCameraKeepsAFreshLocationForTheShutter() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_LOCATION"] == "1" else {
            throw XCTSkip("Enable location validation on a stationary, authorized physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical location updates required")
        #else
        let status = CLLocationManager().authorizationStatus
        try XCTSkipUnless(status == .authorizedWhenInUse || status == .authorizedAlways)
        let provider = CameraLocationProvider { _ in }
        provider.start()
        defer { provider.stop() }
        let deadline = ContinuousClock.now + .seconds(45)
        while provider.location(at: .now) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        let first = try XCTUnwrap(provider.location(at: .now), "No usable initial location")
        try await Task.sleep(for: .seconds(38))
        let latest = try XCTUnwrap(provider.location(at: .now), "Location expired while the camera was stationary")
        XCTAssertGreaterThan(latest.timestamp, first.timestamp)
        #endif
    }

    @MainActor
    func testEditableCameraExposureCanBeReopenedAndRestored() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_EDITABLE_CAPTURE"] == "1" else {
            throw XCTSkip("Opt in to capturing and editing one photo in Photos on a physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical camera")
        #else
        try await PhotoLibrary.ensureAuthorized()
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .video) == .authorized ||
            AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let pipeline = CapturePipeline(journal: CaptureJournal(root: root))
        await pipeline.configure(container: container)
        let camera = CameraManager()
        defer { camera.stopSession() }
        let film = FilmSource.preset(.fujiC200)
        let curve = FilmCurve.builtIn(.matte)
        let key = film.lutCacheKey(curve: curve)
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: film, curve: curve)
        let resource = try await PhotoFilmResources.shared.retain(film)
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ValidationViewfinder(camera: camera,
            key: key, texture: texture, profile: film.captureRenderProfile, intensity: CameraCapturePolicy.defaultLUTIntensity))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        camera.setEntrySceneActive(true)
        camera.updateEntryPipelineReady(true)
        camera.updateEntryLUT(expectedKey: key, preparedKey: key)
        camera.setPhotoCaptureMode(.quality, sound: false)
        camera.requestCameraPermission()
        let ready = ContinuousClock.now + .seconds(45)
        while !(camera.entryPreparation.isRevealed && camera.isReadyToCapture && camera.capturePreview(lutKey: key, lutIntensity: CameraCapturePolicy.defaultLUTIntensity) != nil),
              ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(50)) }
        let coordinator = CameraCoordinator(camera: camera, pipeline: pipeline)
        let selection = CameraCaptureSelection(source: film, lutKey: key, lut: lut, profile: film.captureRenderProfile,
            adjustment: nil, plan: .resolve(mode: .quality, deferredDelivery: camera.usesDeferredPhotoDelivery),
            curve: .preset(.matte), curveFields: "", colorFields: "", lutIntensity: CameraCapturePolicy.defaultLUTIntensity,
            filmResource: resource)
        await coordinator.capture(selection: selection, currentLookKey: { key },
            onAccepted: {}, onWillCapture: { _, _ in })
        let deadline = ContinuousClock.now + .seconds(90)
        while pipeline.lastCompletion == nil && coordinator.error == nil && pipeline.lastError == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let row = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Photo>()).first,
            coordinator.error ?? pipeline.lastError ?? "Camera did not deliver a photo")
        let id = try XCTUnwrap(row.assetLocalIdentifier)
        deletePhotoFixtureAfterTest(id)
        let session = try await PhotoEditSession.open(id: id, films: [film])
        let shot = try XCTUnwrap(session.asShotRecipe)
        XCTAssertEqual(shot.filmID, film.id)
        XCTAssertEqual(shot.curve, .preset(.matte))
        XCTAssertEqual(shot.intensity, Double(CameraCapturePolicy.defaultLUTIntensity))
        var edit = shot
        edit.curve = .preset(.none)
        edit.intensity = 0.42
        try await session.save(edit)
        let reopened = try await PhotoEditSession.open(id: id, films: [film])
        XCTAssertEqual(reopened.initialRecipe, edit)
        try await reopened.save(shot)
        let saved = try await PhotoLibrary.currentStill(id: id)
        let image = try XCTUnwrap(CGImageSourceCreateWithData(saved.data as CFData, nil))
        let meta = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        let width = try XCTUnwrap(meta[kCGImagePropertyPixelWidth as String] as? Int)
        let height = try XCTUnwrap(meta[kCGImagePropertyPixelHeight as String] as? Int)
        XCTAssertGreaterThan(width * height, 8_000_000)
        XCTAssertEqual(meta[kCGImagePropertyDepth as String] as? Int, 10)
        print("editable_camera_roundtrip width=\(width) height=\(height) depth=\(meta[kCGImagePropertyDepth as String] ?? 0)")
        #endif
    }

    /// Opt-in same-scene framing evidence. Keeps test attachments, never Photos assets.
    @MainActor
    func testLivePhotoShutterFramingWithoutSavingToPhotos() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_LIVE_FRAMING"] == "1" else {
            throw XCTSkip("Fix the phone on a textured subject and opt in to framing capture")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical device required")
        #else
        try XCTSkipUnless(LivePhotoEncoderConfiguration.isSupported, "Live Photo capture requires iOS 18")
        let requestsAudio = ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_AUDIO"] == "1"
        let requiresMusic = ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_WITH_MUSIC"] == "1"
        let session = AVAudioSession.sharedInstance()
        if requiresMusic {
            try XCTSkipUnless(requestsAudio && session.isOtherAudioPlaying, "Play background music to validate silent Live Photo capture")
        }
        if requestsAudio && !requiresMusic {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw XCTSkip("Microphone permission is required for audio validation") }
        }
        let camera = CameraManager()
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { camera.stopSession(); UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled }
        let source = FilmSource.preset(.fujiProvia100F)
        let lut = try await FilmCapturePreparation.shared.displayLUT(source: source, curve: .builtIn(.none))
        let key = "live-framing-validation"
        try await PreviewMetalResources.warmUpForRenderer()
        let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
        let scene = try await TestWindowScene.foreground()
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ValidationViewfinder(camera: camera,
            key: key, texture: texture, profile: source.captureRenderProfile))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousWindow?.makeKey() }
        camera.setEntrySceneActive(true)
        camera.updateEntryPipelineReady(true)
        camera.updateEntryLUT(expectedKey: key, preparedKey: key)
        camera.setPhotoCaptureMode(.quality, sound: false)
        camera.requestCameraPermission()
        var deadline = Date().addingTimeInterval(30)
        while camera.capturePreview(lutKey: key) == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(scene.effectiveGeometry.interfaceOrientation, .portrait)
        XCTAssertEqual(camera.previewInterfaceOrientation, .portrait)
        XCTAssertEqual(camera.controlsOrientation, camera.currentDeviceOrientation)
        let selectedFocals = ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_FOCALS"]?
            .split(separator: ",").compactMap { Int($0) }
        var focals = camera.focalInfo.options.filter { selectedFocals?.contains($0.value) ?? true }
            .sorted { abs($0.value - 35) < abs($1.value - 35) }
        let waitForRotation = ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_WAIT_FOR_ROTATION"] == "1"
        let requestedOrientations = Set(ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_ORIENTATIONS"]?
            .split(separator: ",").compactMap { Int($0) } ?? [1, 2, 3, 4])
        var observedOrientations = Set<Int>()
        if waitForRotation {
            guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Physical iPad rotation required") }
            XCTAssertFalse(requestedOrientations.isEmpty)
            XCTAssertTrue(requestedOrientations.isSubset(of: [1, 2, 3, 4]))
            focals = Array(repeating: try XCTUnwrap(focals.first), count: requestedOrientations.count)
        }
        var completedFocals = 0
        while completedFocals < focals.count {
            let focal = focals[completedFocals]
            var expectedOrientation: UIDeviceOrientation?
            if waitForRotation {
                // Observe physical holding while the interface stays portrait.
                // Never override the user's system rotation-lock setting.
                deadline = Date().addingTimeInterval(300)
                while (!requestedOrientations.contains(camera.currentDeviceOrientation.rawValue)
                       || observedOrientations.contains(camera.currentDeviceOrientation.rawValue)), Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let orientation = camera.currentDeviceOrientation
                guard requestedOrientations.contains(orientation.rawValue), !observedOrientations.contains(orientation.rawValue) else {
                    throw XCTSkip("No new physical holding orientation observed within five minutes")
                }
                XCTAssertEqual(scene.effectiveGeometry.interfaceOrientation, .portrait)
                XCTAssertEqual(camera.previewInterfaceOrientation, .portrait)
                expectedOrientation = orientation
            }
            camera.setPhotoCaptureMode(.quality, sound: false)
            camera.setFocalLength(focal, animated: false)
            deadline = Date().addingTimeInterval(20)
            while camera.capturePreview(lutKey: key) == nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            camera.setFocusAndExposure(normalizedPoint: CGPoint(x: 0.2, y: 0.5))
            try await Task.sleep(for: .seconds(1))
            let ordinaryFrame = try XCTUnwrap(camera.capturePreview(lutKey: key))
            let expectsAudio = requestsAudio && !session.isOtherAudioPlaying
            let outputs = session.currentRoute.outputs.map(\.portType)
            let rate = session.sampleRate
            camera.setPhotoCaptureMode(.livePhoto, sound: requestsAudio)
            deadline = Date().addingTimeInterval(20)
            while (!camera.livePhotoCaptureState.canCapture || camera.capturePreview(lutKey: key) == nil), Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(camera.livePhotoCaptureState.canCapture)
            try await Task.sleep(for: .seconds(1))
            if requiresMusic {
                XCTAssertFalse(expectsAudio)
                XCTAssertTrue(session.isOtherAudioPlaying)
                XCTAssertEqual(session.currentRoute.outputs.map(\.portType), outputs)
                XCTAssertEqual(session.sampleRate, rate)
                XCTAssertFalse(camera.session?.inputs.compactMap { $0 as? AVCaptureDeviceInput }
                    .contains { $0.device.hasMediaType(.audio) } ?? true)
            }
            if let expectedOrientation {
                // Mode setup can span a physical turn. Retry that pose rather than
                // counting an orientation that was never actually photographed.
                guard camera.currentDeviceOrientation == expectedOrientation else { continue }
                XCTAssertEqual(camera.controlsOrientation, expectedOrientation)
                XCTAssertEqual(scene.effectiveGeometry.interfaceOrientation, .portrait)
            }
            let captureOrientation = camera.previewInterfaceOrientation
            let captureDeviceOrientation = camera.currentDeviceOrientation
            let evidencePrefix = "\(focal.value)mm-window-\(captureOrientation.rawValue)-device-\(captureDeviceOrientation.rawValue)"
            let admission = try XCTUnwrap(camera.beginCaptureAdmission())
            let presentedFrame = await camera.waitForCapturePreview(lutKey: key, admission: admission)
            let frame = try XCTUnwrap(presentedFrame)
            XCTAssertEqual(frame.rotation, CameraOrientationPolicy.previewRotation(for: camera.previewInterfaceOrientation))
            // When the interface follows the physical device, the preview and native
            // capture must agree on upright orientation, not just agree with our policy.
            if camera.controlsOrientation == .portrait, let captureAngle = admission.rotationAngle {
                let nativeRotation = UInt32((Int((captureAngle / 90).rounded()) % 4 + 4) % 4)
                XCTAssertEqual(frame.rotation, nativeRotation, "Window and native camera disagree on upright")
            }
            XCTAssertEqual(frame.outputSize.width / frame.outputSize.height, camera.previewAspectRatio, accuracy: 0.01)
            if waitForRotation {
                let expectedAngle: Double
                switch captureDeviceOrientation {
                case .landscapeLeft: expectedAngle = 0
                case .landscapeRight: expectedAngle = 180
                case .portraitUpsideDown: expectedAngle = 270
                default: expectedAngle = 90
                }
                XCTAssertEqual(try XCTUnwrap(admission.rotationAngle), expectedAngle, accuracy: 0.01)
            }
            print("live_window_rotation interface=\(camera.previewInterfaceOrientation.rawValue) device=\(captureDeviceOrientation.rawValue) controls=\(camera.controlsOrientation.rawValue) native_deg=\(admission.rotationAngle ?? -1) \(frame.framingDiagnosticFields)")
            let result: Result<CaptureResult, CameraCaptureFailure> = await withCheckedContinuation { continuation in
                camera.capturePhoto(admission: admission, live: true, previewFrame: frame) {
                    continuation.resume(returning: $0)
                }
            }
            let captured = try result.get()
            let movie = try XCTUnwrap(captured.livePhotoMovieURL)
            defer { try? FileManager.default.removeItem(at: movie) }
            if let expectedOrientation {
                guard camera.currentDeviceOrientation == expectedOrientation else { continue }
                XCTAssertEqual(camera.previewInterfaceOrientation, .portrait)
                XCTAssertEqual(scene.effectiveGeometry.interfaceOrientation, .portrait)
                observedOrientations.insert(captureDeviceOrientation.rawValue)
            }
            XCTAssertGreaterThan((try FileManager.default.attributesOfItem(atPath: movie.path)[.size] as? Int) ?? 0, 0)
            if focal.value == 35 {
                try await verifyLivePairWithoutSaving(captured, lut: lut, expectsAudio: expectsAudio)
            }
            let stats = camera.livePhotoBufferStatistics
            XCTAssertLessThanOrEqual(stats.maximumPendingFrames, 2)
            print("live_buffer_probe focal_mm=\(focal.value) encoded=\(stats.encodedFrames) dropped=\(stats.droppedFrames) max_pending=\(stats.maximumPendingFrames) max_encode_ms=\(stats.maximumEncodeMilliseconds)")
            let diagnostics = try await Task.detached {
                let context = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace, .cacheIntermediates: false])
                let photo = try XCTUnwrap(CIImage(data: captured.imageData, options: [.applyOrientationProperty: true]))
                let scale = 1200 / max(photo.extent.width, photo.extent.height)
                let scaledPhoto = photo.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let preview = frame.inputImage(maximumPixel: 1200)
                let ordinary = ordinaryFrame.inputImage(maximumPixel: 1200)
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
                generator.appliesPreferredTrackTransform = true
                let videoImage = try await generator.image(at: captured.photoDisplayTime).image
                let video = CIImage(cgImage: videoImage)
                let videoScale = 1200 / max(video.extent.width, video.extent.height)
                var result: [(String, Data)] = []
                for (name, image) in [("ordinary-preview", ordinary), ("live-shutter-preview", preview), ("live-native-still", scaledPhoto),
                                      ("live-video-frame", video.transformed(by: CGAffineTransform(scaleX: videoScale, y: videoScale)))] {
                    let png = try XCTUnwrap(context.pngRepresentation(of: image, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace))
                    result.append((name, png))
                }
                print("live_framing_preview focal_mm=\(focal.value) \(frame.framingDiagnosticFields)")
                print("live_framing_native focal_mm=\(focal.value) \(CameraPhotoDiagnostics.fields(imageData: captured.imageData, resolvedDimensions: .init(width: 0, height: 0)))")
                return result
            }.value
            for (name, png) in diagnostics {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "\(evidencePrefix)-\(name)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            completedFocals += 1
            if requiresMusic { XCTAssertTrue(session.isOtherAudioPlaying) }
            if ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_SKIP_ROUNDTRIP"] == "1" { continue }
            // Distinguish a mode-switch initialization error from steady-state proxy zoom.
            let alternate = camera.focalInfo.options.first { $0 != focal } ?? focal
            for target in [alternate, focal] {
                camera.setFocalLength(target, animated: false)
                deadline = Date().addingTimeInterval(20)
                while camera.capturePreview(lutKey: key) == nil, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            let returnedFrame = try XCTUnwrap(camera.capturePreview(lutKey: key))
            print("live_framing_returned focal_mm=\(focal.value) \(returnedFrame.framingDiagnosticFields)")
            let returnedPNG = try await Task.detached {
                let context = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace, .cacheIntermediates: false])
                return try XCTUnwrap(context.pngRepresentation(of: returnedFrame.inputImage(maximumPixel: 1200),
                    format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace))
            }.value
            let returnedAttachment = XCTAttachment(data: returnedPNG, uniformTypeIdentifier: "public.png")
            returnedAttachment.name = "\(evidencePrefix)-live-after-zoom-roundtrip"
            returnedAttachment.lifetime = .keepAlways
            add(returnedAttachment)
        }
        if waitForRotation { XCTAssertEqual(observedOrientations, requestedOrientations) }
        if ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_CHECK_LIFECYCLE"] == "1" {
            let microphoneAttached = camera.session?.inputs.compactMap { $0 as? AVCaptureDeviceInput }
                .contains { $0.device.hasMediaType(.audio) } ?? false
            try await verifyOverlappingCapturesAndImmediateClose(camera, key: key, lut: lut, expectsAudio: microphoneAttached)
        }
        #endif
    }

    @MainActor
    private func verifyOverlappingCapturesAndImmediateClose(_ camera: CameraManager, key: String, lut: CubeLUT, expectsAudio: Bool) async throws {
        let released = AsyncStream<Void>.makeStream()
        let firstAdmission = try XCTUnwrap(camera.beginCaptureAdmission())
        let firstPreview = await camera.waitForCapturePreview(lutKey: key, admission: firstAdmission)
        let firstFrame = try XCTUnwrap(firstPreview)
        let first = Task { @MainActor in
            await withCheckedContinuation { continuation in
                camera.capturePhoto(admission: firstAdmission, live: true, previewFrame: firstFrame,
                    onShutterReady: { released.continuation.yield(()); released.continuation.finish() }) {
                        continuation.resume(returning: $0)
                    }
            }
        }
        for await _ in released.stream { break }
        let deadline = Date().addingTimeInterval(5)
        while !camera.isReadyToCapture, Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }
        let secondAdmission = try XCTUnwrap(camera.beginCaptureAdmission())
        let secondPreview = await camera.waitForCapturePreview(lutKey: key, admission: secondAdmission)
        let secondFrame = try XCTUnwrap(secondPreview)
        let second = Task { @MainActor in
            await withCheckedContinuation { continuation in
                camera.capturePhoto(admission: secondAdmission, live: true, previewFrame: secondFrame) {
                    continuation.resume(returning: $0)
                }
            }
        }
        let firstValue = await first.value
        let secondValue = await second.value
        let results = [try firstValue.get(), try secondValue.get()]
        let firstURL = try XCTUnwrap(results[0].livePhotoMovieURL)
        let secondURL = try XCTUnwrap(results[1].livePhotoMovieURL)
        defer { try? FileManager.default.removeItem(at: firstURL); try? FileManager.default.removeItem(at: secondURL) }
        XCTAssertNotEqual(firstURL, secondURL)
        XCTAssertNil(results[0].warning)
        XCTAssertNil(results[1].warning)
        let closing = AsyncStream<Void>.makeStream()
        let closeAdmission = try XCTUnwrap(camera.beginCaptureAdmission())
        let closePreview = await camera.waitForCapturePreview(lutKey: key, admission: closeAdmission)
        let closeFrame = try XCTUnwrap(closePreview)
        let closeResult = Task { @MainActor in
            await withCheckedContinuation { continuation in
                camera.capturePhoto(admission: closeAdmission, live: true, previewFrame: closeFrame,
                    onShutterReady: { closing.continuation.yield(()); closing.continuation.finish() }) {
                        continuation.resume(returning: $0)
                    }
            }
        }
        for await _ in closing.stream { break }
        camera.stopSession()
        let closedValue = await closeResult.value
        let closed = try closedValue.get()
        let closedURL = try XCTUnwrap(closed.livePhotoMovieURL)
        defer { try? FileManager.default.removeItem(at: closedURL) }
        XCTAssertNil(closed.warning)
        try await verifyLivePairWithoutSaving(closed, lut: lut, expectsAudio: expectsAudio)
        print("live_lifecycle_probe overlapping=true close_pair_playable=true")
    }

    /// Runs the existing production grade/pairing stages without importing anything into Photos.
    @MainActor
    private func verifyLivePairWithoutSaving(_ captured: CaptureResult, lut: CubeLUT, expectsAudio: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-pair-validation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(captured.livePhotoMovieURL)
        let movie = root.appendingPathComponent("paired.mov")
        let photo = root.appendingPathComponent("paired.heic")
        let bytes = try await Task.detached {
            let result = try await LivePhotoProcessor.process(sourceURL: source,
                lutCacheKey: "live-framing-validation", capturedLUT: lut, grain: .disabled,
                grainBaseSeed: 1, photoDisplayTime: captured.photoDisplayTime, outputURL: movie)
            return try XCTUnwrap(FilmProcessor.shared.applyLUTPreservingMetadata(imageData: captured.imageData,
                lutCacheKey: "live-framing-validation", capturedLUT: lut,
                contentIdentifier: result.contentIdentifier))
        }.value
        try bytes.write(to: photo)
        let canPlay: Bool = await withCheckedContinuation { continuation in
            PHLivePhoto.request(withResourceFileURLs: [photo, movie], placeholderImage: nil,
                targetSize: CGSize(width: 240, height: 320), contentMode: .aspectFit) { live, info in
                    guard info[PHLivePhotoInfoIsDegradedKey] as? Bool != true else { return }
                    print("live_pair_probe playable=\(live != nil) error=\(String(describing: info[PHLivePhotoInfoErrorKey]))")
                    continuation.resume(returning: live != nil)
                }
        }
        XCTAssertTrue(canPlay, "The graded resources must load as a Live Photo without a Photos import")
        let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, expectsAudio ? 1 : 0)
        print("live_pair_audio tracks=\(tracks.count) expected=\(expectsAudio)")
    }

    /// Exercises production cold-start and mode switching without taking photos.
    @MainActor
    func testCameraPageResumesLivePhotoWithMicrophoneAndFreshFilmFrames() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_CAMERA_CONFIGURATION"] == "1" else {
            throw XCTSkip("Enable live camera configuration validation on a physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        try XCTSkipUnless(LivePhotoEncoderConfiguration.isSupported
            && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && PHPhotoLibrary.authorizationStatus(for: .readWrite) != .notDetermined
            && CLLocationManager().authorizationStatus != .notDetermined,
            "Set camera, microphone, Photos and location permissions before testing without prompts")
        try XCTSkipUnless(!AVAudioSession.sharedInstance().isOtherAudioPlaying,
            "Microphone validation needs an idle audio route")

        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let suite = "camera-resume-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(PhotoCaptureMode.livePhoto.rawValue, forKey: "photoCaptureMode")
        let curves = FilmCurveLibrary(defaults: defaults)
        XCTAssertTrue(curves.select(.builtIn(.fadedS)))
        let schema = Schema([Photo.self, CustomLUT.self])
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let source = FilmSource.preset(.kodakPortra400)
        let expectedLook = source.lutCacheKey(curve: curves.selectedCurve)
        let settings = FilmPageSettings(defaults: defaults)
        let start = ProcessInfo.processInfo.systemUptime
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CameraView(source: source, filmSettings: settings)
        }.modifier(TestWindowScenePhase(scene: scene))
            .defaultAppStorage(defaults).environmentObject(curves).modelContainer(container))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        var manager: CameraManager?
        var lastProbe = start
        var maxGap: TimeInterval = 0
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            try await Task.sleep(for: .milliseconds(20))
            let now = ProcessInfo.processInfo.systemUptime
            maxGap = max(maxGap, now - lastProbe)
            lastProbe = now
            if manager == nil {
                manager = (cameraMetalView(in: window)?.delegate as? RealtimePreviewView.Coordinator)?.manager
            }
            if manager?.entryPreparation.isPreviewRevealed == true,
               manager?.previewFrames.presentedFrame?.lutKey == expectedLook { break }
        } while ContinuousClock.now < deadline
        print("camera_page_entry first_frame_ms=\(Diagnostics.milliseconds(since: start)) max_main_gap_ms=\(maxGap * 1_000)")
        let camera = try XCTUnwrap(manager)
        defer { camera.stopSession() }
        // Exercise shutter admission without opening the device's on-disk capture journal.
        camera.updateEntryPipelineReady(true)
        XCTAssertTrue(camera.entryPreparation.isPreviewRevealed, camera.entryPreparation.pendingRequirements)
        XCTAssertEqual(camera.previewFrames.presentedFrame?.lutKey, expectedLook)
        XCTAssertLessThan(maxGap, 1, "Camera page mounting blocked the main actor")
        let session = try XCTUnwrap(camera.session)
        let device = try XCTUnwrap(session.inputs.compactMap { $0 as? AVCaptureDeviceInput }
            .first { $0.device.hasMediaType(.video) }?.device)

        for attempt in 1...3 {
            let previousGeneration = camera.diagnosticGeneration
            let bias: Float = attempt.isMultiple(of: 2) ? -0.5 : 0.5
            camera.setExposureBias(bias)
            // A mode switch may still own the photo output when the app is suspended.
            if attempt == 2 { camera.setPhotoCaptureMode(.hdr) }
            if attempt == 3 {
                NotificationCenter.default.post(name: AVCaptureSession.wasInterruptedNotification, object: session,
                    userInfo: [AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue])
                let deadline = ContinuousClock.now + .seconds(2)
                while camera.diagnosticGeneration == previousGeneration, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertGreaterThan(camera.diagnosticGeneration, previousGeneration)
            }
            camera.setEntrySceneActive(false)
            camera.pauseSessionForBackground()
            await withCheckedContinuation { done in CameraManager.hardwareQueue.async { done.resume() } }
            XCTAssertFalse(session.isRunning)
            if attempt == 2 { camera.setPhotoCaptureMode(.livePhoto) }
            camera.setEntrySceneActive(true)
            let resumedAt = ProcessInfo.processInfo.systemUptime
            camera.resumeSessionIfPossible()
            let generation = camera.diagnosticGeneration
            XCTAssertGreaterThan(generation, previousGeneration)
            let deadline = ContinuousClock.now + .seconds(8)
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                if camera.entryPreparation.isPreviewRevealed, camera.isCaptureAvailable, camera.livePhotoCaptureState.canCapture,
                   let frame = camera.previewFrames.presentedFrame, frame.generation == generation,
                   frame.lutKey == expectedLook, abs(device.exposureTargetBias - bias) < 0.01 { break }
            } while ContinuousClock.now < deadline
            let frame = try XCTUnwrap(camera.previewFrames.presentedFrame)
            XCTAssertTrue(camera.entryPreparation.isPreviewRevealed, camera.entryPreparation.pendingRequirements)
            XCTAssertTrue(camera.isCaptureAvailable, "Photo output remained unavailable after resuming")
            XCTAssertFalse(camera.usesDeferredPhotoDelivery)
            XCTAssertTrue(camera.livePhotoCaptureState.canCapture)
            XCTAssertTrue(session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.contains { $0.device.hasMediaType(.audio) })
            XCTAssertEqual(frame.generation, generation)
            XCTAssertEqual(frame.lutKey, expectedLook)
            XCTAssertGreaterThanOrEqual(frame.capturedAt, resumedAt)
            XCTAssertEqual(device.exposureTargetBias, bias, accuracy: 0.01)
            print("live_photo_resume attempt=\(attempt) frame_ms=\(Diagnostics.milliseconds(since: resumedAt)) generation=\(generation) ev=\(device.exposureTargetBias)")

            camera.resumeSessionIfPossible()
            NotificationCenter.default.post(name: AVCaptureSession.runtimeErrorNotification, object: session,
                userInfo: [AVCaptureSessionErrorKey: NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue)])
            await withCheckedContinuation { done in CameraManager.hardwareQueue.async { done.resume() } }
            let nextFrameDeadline = ContinuousClock.now + .seconds(2)
            while (camera.previewFrames.presentedFrame?.capturedAt ?? 0) <= frame.capturedAt,
                  ContinuousClock.now < nextFrameDeadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(camera.previewFrames.presentedFrame?.capturedAt ?? 0, frame.capturedAt)
            XCTAssertEqual(camera.diagnosticGeneration, generation)
        }

        if ProcessInfo.processInfo.environment["JUSTSHOOT_SWITCH_TO_PHOTOS"] == "1" {
            // The device runner brings this test host forward again after opening Photos.
            let generation = camera.diagnosticGeneration
            var backgrounded = false
            let observation = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
                .sink { _ in backgrounded = true }
            defer { observation.cancel() }
            print("live_photo_opening_photos generation=\(generation)")
            let opened = await UIApplication.shared.open(try XCTUnwrap(URL(string: "photos-redirect://")))
            XCTAssertTrue(opened)
            let deadline = ContinuousClock.now + .seconds(60)
            repeat {
                try await Task.sleep(for: .milliseconds(40))
                if backgrounded, scene.activationState == .foregroundActive, camera.diagnosticGeneration > generation,
                   camera.entryPreparation.isRevealed, camera.isCaptureAvailable, camera.livePhotoCaptureState.canCapture,
                   let frame = camera.previewFrames.presentedFrame, frame.generation == camera.diagnosticGeneration,
                   frame.lutKey == expectedLook { break }
            } while ContinuousClock.now < deadline
            XCTAssertTrue(backgrounded)
            XCTAssertEqual(scene.activationState, .foregroundActive)
            XCTAssertGreaterThan(camera.diagnosticGeneration, generation)
            XCTAssertTrue(camera.livePhotoCaptureState.canCapture)
            let admission = try XCTUnwrap(camera.beginCaptureAdmission(), camera.entryPreparation.pendingRequirements)
            XCTAssertTrue(camera.cancelCaptureAdmission(admission))
            XCTAssertEqual(camera.previewFrames.presentedFrame?.generation, camera.diagnosticGeneration)
            XCTAssertEqual(camera.previewFrames.presentedFrame?.lutKey, expectedLook)
            XCTAssertTrue(session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.contains { $0.device.hasMediaType(.audio) })
            print("live_photo_returned_from_photos generation=\(camera.diagnosticGeneration)")
        }
        #endif
    }

    @MainActor
    func testLivePhotoPreviewConfigurationSurvivesColdStartAndRoundTrips() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_CAMERA_CONFIGURATION"] == "1" else {
            throw XCTSkip("Set JUSTSHOOT_VALIDATE_CAMERA_CONFIGURATION=1 on a physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Camera permission must already be authorized")
        }
        let verifyMusic = ProcessInfo.processInfo.environment["JUSTSHOOT_FRAMING_WITH_MUSIC"] == "1"
        let session = AVAudioSession.sharedInstance()
        if verifyMusic { try XCTSkipUnless(session.isOtherAudioPlaying, "Start background music before testing the route") }
        let outputs = session.currentRoute.outputs.map(\.portType)
        let rate = session.sampleRate
        let monitor = Task.detached {
            guard verifyMusic else { return 0 }
            var samples = 0
            while !Task.isCancelled {
                if !session.isOtherAudioPlaying || session.sampleRate != rate ||
                    session.currentRoute.outputs.map(\.portType) != outputs { return -1 }
                samples += 1
                try? await Task.sleep(for: .milliseconds(15))
            }
            return samples
        }
        defer { monitor.cancel() }
        for startsLive in [false, true] {
            let camera = CameraManager()
            defer { camera.stopSession() }
            let hdrEnabled = PhotoCaptureMode.hdrEnabledByDefault
            camera.setEntrySceneActive(true)
            camera.setPhotoCaptureMode(.preferred(livePhoto: startsLive, hdrEnabled: hdrEnabled), sound: verifyMusic)
            camera.requestCameraPermission()
            for live in [startsLive, !startsLive, startsLive] {
                let expectsLive = live && LivePhotoEncoderConfiguration.isSupported
                camera.setPhotoCaptureMode(.preferred(livePhoto: expectsLive, hdrEnabled: hdrEnabled), sound: verifyMusic)
                let deadline = Date().addingTimeInterval(20)
                var configured = false
                while Date() < deadline {
                    if camera.isCaptureAvailable,
                       let video = camera.session?.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first,
                       !video.automaticallyConfiguresOutputBufferDimensions,
                       camera.livePhotoCaptureState.canCapture == expectsLive {
                        configured = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(configured, "cold_live=\(startsLive) requested_live=\(live) state=\(camera.livePhotoCaptureState)")
                let video = try XCTUnwrap(camera.session?.outputs.compactMap { $0 as? AVCaptureVideoDataOutput }.first)
                XCTAssertFalse(video.deliversPreviewSizedOutputBuffers)
                XCTAssertFalse(expectsLive && camera.usesDeferredPhotoDelivery)
                XCTAssertEqual(camera.livePhotoCaptureState.canCapture, expectsLive)
                print("configuration_probe cold_live=\(startsLive) requested_live=\(live) proxy=\(video.deliversPreviewSizedOutputBuffers) live=\(camera.livePhotoCaptureState.canCapture)")
            }
            if verifyMusic && startsLive {
                camera.pauseSessionForBackground()
                await withCheckedContinuation { done in CameraManager.hardwareQueue.async { done.resume() } }
                camera.resumeSessionIfPossible()
                await withCheckedContinuation { done in CameraManager.hardwareQueue.async { done.resume() } }
                XCTAssertEqual(camera.session?.isRunning, true)
                XCTAssertFalse(camera.session?.inputs.compactMap { $0 as? AVCaptureDeviceInput }
                    .contains { $0.device.hasMediaType(.audio) } ?? true)
            }
            camera.stopSession()
        }
        await withCheckedContinuation { done in CameraManager.hardwareQueue.async { done.resume() } }
        monitor.cancel()
        if verifyMusic {
            let samples = await monitor.value
            XCTAssertGreaterThan(samples, 0, "Background playback, sample rate, or output route changed")
            print("live_music_continuity samples=\(samples) rate=\(rate) outputs=\(outputs.map(\.rawValue))")
        }
        #endif
    }

    @MainActor
    func testRealCaptureThroughDurablePipelineAndPhotos() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_CAMERA"] == "1" else {
            throw XCTSkip("Set JUSTSHOOT_VALIDATE_CAMERA=1 on a physical device")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("A physical camera is required")
        #else
        let producesRestart = ProcessInfo.processInfo.environment["JUSTSHOOT_RESTART_STAGE"] == "write"
        let verifyBurst = ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_BURST"] == "1"
        let verifyDelivery = ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_FILM_DELIVERY"] == "1"
        let verifyDeferredHDR = ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_DEFERRED_HDR"] == "1"
        let verifyDeferred = verifyDeferredHDR || ProcessInfo.processInfo.environment["JUSTSHOOT_VALIDATE_DEFERRED"] == "1"
        if verifyDeferredHDR { try XCTSkipUnless(PhotoCaptureMode.supportsHDR, "HDR requires iOS 18") }
        let switchToPhotos = ProcessInfo.processInfo.environment["JUSTSHOOT_SWITCH_TO_PHOTOS"] == "1"
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        // Exercise shipping behavior without changing the device's persisted diagnostic preferences.
        let diagnosticExports = ProcessInfo.processInfo.environment["JUSTSHOOT_STAGE_EXPORTS"] == "1"
        defaults.setVolatileDomain(arguments.merging(["processingStageDiagnostics": diagnosticExports]) { _, new in new },
            forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        let journal = CaptureJournal(root: producesRestart ? Self.restartDirectory.appendingPathComponent("jobs")
            : FileManager.default.temporaryDirectory.appendingPathComponent("camera-validation-\(UUID().uuidString)"))
        if producesRestart, FileManager.default.fileExists(atPath: Self.restartDirectory.path) {
            // Only this opt-in test owns this directory. A fresh producer starts a new validation pair.
            try FileManager.default.removeItem(at: Self.restartDirectory)
        }
        defer { if !producesRestart { try? FileManager.default.removeItem(at: journal.root) } }
        let schema = Schema([Photo.self, CustomLUT.self])
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let pipeline = CapturePipeline(journal: journal)
        await pipeline.configure(container: container)
        let camera = CameraManager()
        defer { camera.stopSession() }
        let entrySource = FilmSource.preset(verifyBurst ? .kodakPortra400 : .fujiProvia100F)
        let preview = try await FilmCapturePreparation.shared.displayLUT(source: entrySource, curve: .builtIn(.none))
        let renderContext = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace, .cacheIntermediates: false])
        try await PreviewMetalResources.warmUpForRenderer()
        let previewKey = "physical-validation-entry"
        let initialTexture = try await PreviewLUTTextureCache.shared.prepare(key: previewKey, lut: preview)
        let scene = try await TestWindowScene.foreground()
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ValidationViewfinder(camera: camera, key: previewKey,
            texture: initialTexture, profile: entrySource.captureRenderProfile, pipeline: pipeline, container: container))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        camera.setEntrySceneActive(true)
        camera.updateEntryPipelineReady(pipeline.isPrepared)
        camera.updateEntryLUT(expectedKey: previewKey, preparedKey: previewKey)
        camera.setPhotoCaptureMode(.quality, sound: false)
        camera.requestCameraPermission()
        let entryDeadline = Date().addingTimeInterval(45)
        while !camera.entryPreparation.isRevealed && Date() < entryDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(camera.entryPreparation.isRevealed,
            "entry=\(camera.entryPreparation.phase) pending=\(camera.entryPreparation.pendingRequirements)")
        if verifyBurst {
            try await verifyBurstDelivery(camera: camera, pipeline: pipeline, journal: journal, container: container,
                source: entrySource, key: previewKey, lut: preview)
            return
        }
        let format = camera.rawCaptureFormat

        // Exercise capture with a previously saved custom table and its index entry.
        let customID = UUID()
        let customName = "validation-\(customID).jslut"
        let customURL = CustomLUT.storageDirectory.appendingPathComponent(customName)
        defer { try? FileManager.default.removeItem(at: customURL) }
        let table = try FilmProcessor.shared.loadCubeLUT(resourceName: FilmPreset.kodakPortra400.lutResourceName)
        try FileManager.default.createDirectory(at: CustomLUT.storageDirectory, withIntermediateDirectories: true)
        try FilmProcessor.encodeCompiledLUT(table).write(to: customURL, options: .atomic)
        let custom = CustomLUT(displayName: "Saved custom film", fileName: customName, iso: 400, dimension: table.dimension)
        container.mainContext.insert(custom)
        try container.mainContext.save()
        let customSource = FilmSource.from(custom)
        let initialFocal = camera.currentFocalLength
        let captures: [(FocalLengthOption, FilmSource, PhotoCaptureMode)]
        if verifyDeferred {
            let wide = camera.focalInfo.options.first { $0.rawValue == 24 } ?? initialFocal
            captures = [(wide, .preset(.kodakPortra400), verifyDeferredHDR ? .hdr : .quality)]
        } else if switchToPhotos || producesRestart {
            let live = switchToPhotos && ProcessInfo.processInfo.environment["JUSTSHOOT_BACKGROUND_LIVE"] == "1"
            captures = [(initialFocal, .preset(.kodakPortra400), live ? .livePhoto : .quality)]
        } else if verifyDelivery {
            captures = [FilmPreset.kodakPortra400, .kodakPortra400, .kodakGold200, .kodakTriX400, .kodakPortra400]
                .map { (initialFocal, .preset($0), .quality) }
        } else {
            captures = camera.focalInfo.options.map { ($0, .preset(.fujiProvia100F), .quality) }
                + [(initialFocal, .preset(.kodakPortra400), .quality), (initialFocal, customSource, .quality)]
                + (LivePhotoEncoderConfiguration.isSupported ? [(initialFocal, customSource, .livePhoto)] : [])
        }
        for (index, capture) in captures.enumerated() {
            let (focal, source, mode) = capture
            camera.setFocalLength(focal, animated: false)
            let reading = camera.automaticWhiteBalanceReading ?? .neutral
            let adjusted = try await ColorTemperatureLUT.shared.prepare(source: source, curve: .builtIn(.none),
                selection: .temperature(5_100), tint: .value(8), reference: reading)
            let cube = try await FilmCapturePreparation.shared.prepareRendering(for: adjusted)
            let key = "physical-validation-\(UUID().uuidString)"
            let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: cube)
            camera.updateEntryLUT(expectedKey: key, preparedKey: key)
            host.rootView = ValidationViewfinder(camera: camera, key: key, texture: texture,
                profile: source.captureRenderProfile, pipeline: pipeline, container: container)
            camera.setPhotoCaptureMode(mode, sound: false)
            let modeDeadline = Date().addingTimeInterval(10)
            while !camera.isReadyToCapture && Date() < modeDeadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            let usesDeferredDelivery = camera.usesDeferredPhotoDelivery
            if verifyDeferred && !usesDeferredDelivery {
                throw XCTSkip("This camera configuration does not select deferred delivery at its maximum resolution")
            }
            if verifyDelivery && !verifyDeferred && usesDeferredDelivery {
                throw XCTSkip("The direct delivery audit requires a camera configuration that selects direct delivery")
            }
            let plan = PhotoCapturePlan.resolve(mode: mode, deferredDelivery: usesDeferredDelivery,
                directHDRAvailable: camera.directHDRCaptureFormat != nil)
            if plan.capturesLivePhoto {
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(camera.livePhotoCaptureState.canCapture)
            }
            let rawLUT: RawFilmLUT? = nil
            let rawRecipe = plan.capturesRAW ? RawCaptureRecipe(unifiedLUT: cube) : nil
            XCTAssertEqual(plan.version, 2)
            XCTAssertEqual(plan.inputSpace, .displaySRGB)
            let renderDeadline = Date().addingTimeInterval(15)
            while (!camera.entryPreparation.isCurrentLookRendered || camera.capturePreview(lutKey: key) == nil),
                  Date() < renderDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(camera.entryPreparation.isCurrentLookRendered, "The real Metal view must present the selected look")
            let admission = try XCTUnwrap(camera.beginCaptureAdmission())
            let presentedFrame = await camera.waitForCapturePreview(lutKey: key, admission: admission)
            let previewFrame = try XCTUnwrap(presentedFrame)
            if !plan.capturesLivePhoto {
                XCTAssertLessThanOrEqual(max(CVPixelBufferGetWidth(previewFrame.buffer), CVPixelBufferGetHeight(previewFrame.buffer)),
                    Int(CameraPerformancePolicy.maximumCaptureBufferLongEdge))
                XCTAssertEqual(previewFrame.crop, 1, "Scaled video must not receive the proxy's extra digital zoom")
            }
            let reservation = await pipeline.reserve(lutBytes: cube.data.count + (rawLUT?.data.count ?? 0))
            let id = try XCTUnwrap(reservation)
            let recipe = CaptureRecipe(id: id, captureDate: Date(), filterName: source.photoFilterName,
                displayLabel: nil, focalLength: admission.focalLength, outputQuality: nil, profile: source.captureRenderProfile,
                grainSeed: previewFrame.grainSeed, location: nil, lutDimension: cube.dimension, chromaticSceneCCT: nil,
                photoDisplayTime: nil, raw: rawRecipe, plan: plan,
                colorAdjustment: ResolvedCameraColorAdjustment.resolve(temperature: .temperature(5_100),
                    tint: .value(8), reading: reading), frozenChromaticGain: previewFrame.chromaticGain)
            let trace = DiagnosticTrace(id: id.uuidString)
            var proxyPlaceholder: String?
            var checkpointFile: FileHandle?
            var didEnterBackground = false
            var delayedExit: Task<Void, Never>?
            let requestBackground = verifyDelivery && switchToPhotos && index == captures.count - 1
            let exitDelayMs = Int(ProcessInfo.processInfo.environment["JUSTSHOOT_SWITCH_DELAY_MS"] ?? "") ?? 0
            let background = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
                .sink { _ in
                    didEnterBackground = true
                    camera.pauseSessionForBackground()
                    Task { await pipeline.enterBackground() }
                }
            let foreground = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { _ in
                    guard requestBackground && didEnterBackground else { return }
                    trace.event("test_returned_to_camera")
                    Task { await pipeline.retryPending() }
                }
            let phase = pipeline.$phases.sink { phases in
                if verifyDeferred, phases[id] == .saving { proxyPlaceholder = try? journal.assetPlaceholder(for: id) }
                if verifyDelivery, phases[id] == .saving, checkpointFile == nil {
                    checkpointFile = try? FileHandle(forReadingFrom: journal.file("rendered.image", for: id))
                }
            }
            defer {
                delayedExit?.cancel()
                phase.cancel()
                background.cancel()
                foreground.cancel()
                try? checkpointFile?.close()
            }
            let start = ProcessInfo.processInfo.systemUptime
            let result: Result<CaptureResult, CameraCaptureFailure> = await withCheckedContinuation { continuation in
                camera.capturePhoto(admission: admission, live: plan.capturesLivePhoto, raw: plan.capturesRAW,
                    expectedRAWFormat: plan.capturesRAW ? format : nil, previewFrame: previewFrame, trace: trace,
                    onExposureComplete: { _ in
                        trace.event("exposure_complete_main")
                        pipeline.preparePreview(previewFrame, recipe: recipe, lut: cube)
                        if requestBackground {
                            let openPhotos = {
                                trace.event("test_open_photos", "delay_ms=\(exitDelayMs)")
                                UIApplication.shared.open(URL(string: "photos-redirect://")!) { XCTAssertTrue($0) }
                            }
                            if exitDelayMs == 0 { openPhotos() }
                            else {
                                delayedExit = Task {
                                    try? await Task.sleep(for: .milliseconds(exitDelayMs))
                                    if !Task.isCancelled { openPhotos() }
                                }
                            }
                        }
                    }, onStillCaptured: { still in
                    await pipeline.checkpointStill(still, recipe: recipe, lut: cube, rawLUT: rawLUT)
                }, onFinalStill: { pipeline.deliverFinalStill($0, id: id) }) { continuation.resume(returning: $0) }
            }
            let captured = try result.get()
            let deliveryMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            let original = try XCTUnwrap(CGImageSourceCreateWithData(captured.imageData as CFData, nil))
            XCTAssertEqual(RawFilmRenderer.isDNG(original), plan.capturesRAW)
            XCTAssertEqual(captured.livePhotoMovieURL != nil, plan.capturesLivePhoto)
            if plan.capturesRAW, source == .preset(.fujiProvia100F),
               ProcessInfo.processInfo.environment["JUSTSHOOT_RAW_DIAGNOSTICS"] == "1" {
                try await attachUnifiedDiagnostics(captured.imageData)
            }
            let props = CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [String: Any]
            if usesDeferredDelivery, let deferred = captured.deferredPhoto {
                XCTAssertFalse(plan.capturesRAW)
                XCTAssertGreaterThan(deferred.width * deferred.height, 20_000_000)
            }
            let model = (props?[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFModel as String]
            let completedRecipe = recipe.withPhotoDisplayTime(captured.photoDisplayTime.isValid && captured.photoDisplayTime.isNumeric
                ? captured.photoDisplayTime.seconds : nil)
            if producesRestart {
                XCTAssertEqual(try journal.job(for: id).awaitingCaptureCompletion, true)
                let second = CaptureRecipe(id: UUID(), captureDate: recipe.captureDate.addingTimeInterval(0.1),
                    filterName: recipe.filterName, displayLabel: nil, focalLength: recipe.focalLength, outputQuality: nil,
                    profile: recipe.profile, grainSeed: recipe.grainSeed, location: nil, lutDimension: cube.dimension,
                    chromaticSceneCCT: nil, photoDisplayTime: nil, plan: recipe.plan, frozenChromaticGain: recipe.frozenChromaticGain)
                let rendered = await Task.detached {
                    CapturePhotoRenderer.render(source: captured.imageData, recipe: second, lut: cube, rawLUT: nil, grainSeed: second.grainSeed)
                }.value
                let bytes = try XCTUnwrap(rendered)
                var job = try journal.stage(recipe: second, imageData: captured.imageData, movieURL: nil, lut: cube)
                try journal.writeRenderedImage(bytes, for: job.id)
                job.rendered = true
                try journal.update(job)
                let asset = try await PhotoLibrary.save(imageData: bytes, creationDate: second.captureDate,
                    latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: second.id,
                    fileNumber: job.recipe.fileNumber, journal: journal)
                let state = RestartState(pid: ProcessInfo.processInfo.processIdentifier, original: id, saved: second.id, asset: asset)
                try JSONEncoder().encode(state).write(to: Self.restartDirectory.appendingPathComponent("state.json"), options: .atomic)
                print("physical_restart_staged jobs=2 original_checkpoint=true photos_committed=true")
                return
            }
            pipeline.enqueue(captured, recipe: completedRecipe, lut: cube, rawLUT: rawLUT)
            let saveDeadline = Date().addingTimeInterval(60)
            while pipeline.lastCompletion?.id != id && Date() < saveDeadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(pipeline.lastCompletion?.id, id, pipeline.lastError ?? "No completion")
            let context = ModelContext(container)
            let row = try XCTUnwrap(context.fetch(FetchDescriptor<Photo>()).first { $0.id == id })
            let assetID = try XCTUnwrap(row.assetLocalIdentifier)
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject)
            XCTAssertEqual(asset.mediaSubtypes.contains(.photoLive), plan.capturesLivePhoto)
            XCTAssertGreaterThan(asset.pixelWidth * asset.pixelHeight, 10_000_000)
            if let deferred = captured.deferredPhoto {
                XCTAssertEqual(asset.pixelWidth * asset.pixelHeight, deferred.width * deferred.height)
            }
            let imageData: Data? = await withCheckedContinuation { continuation in
                let options = PHImageRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = false
                PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                    continuation.resume(returning: data)
                }
            }
            let output = try XCTUnwrap(imageData)
            let outputSource = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
            let outputProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outputSource, 0, nil) as? [String: Any])
            XCTAssertEqual(outputProps[kCGImagePropertyProfileName as String] as? String, "sRGB IEC61966-2.1")
            XCTAssertEqual(outputProps[kCGImagePropertyOrientation as String] as? Int, 1)
            XCTAssertNil(outputProps[kCGImagePropertyDNGDictionary as String])
            XCTAssertTrue(try journal.jobs().isEmpty)
            if plan.capturesLivePhoto {
                let playable = await AssetImageLoader.shared.livePhoto(id: assetID,
                    targetSize: CGSize(width: 320, height: 320), trace: trace) != nil
                XCTAssertTrue(playable, "The saved Photos asset must load for Live Photo playback")
                print("physical_live_library playable=\(playable)")
            }
            if verifyDeferred {
                if requestBackground { XCTAssertTrue(didEnterBackground) }
                let deferred = try XCTUnwrap(captured.deferredPhoto)
                XCTAssertGreaterThan(deferred.width * deferred.height, 20_000_000)
                let resources = PHAssetResource.assetResources(for: asset)
                XCTAssertTrue(resources.contains { $0.type == .adjustmentData })
                let preserved = await AssetImageLoader.shared.imageData(id: assetID, original: true)
                let original = try XCTUnwrap(preserved)
                if verifyDeferredHDR, #available(iOS 18.0, *) {
                    XCTAssertEqual(plan.format, .processedHDR)
                    XCTAssertNotNil(pipeline.lastCompletion?.thumbnail)
                    XCTAssertEqual(CGImageSourceGetType(outputSource) as String?, "public.heic")
                    XCTAssertEqual(outputProps[kCGImagePropertyPixelWidth as String] as? Int, asset.pixelWidth)
                    XCTAssertEqual(outputProps[kCGImagePropertyPixelHeight as String] as? Int, asset.pixelHeight)
                    let sourceHDR = try XCTUnwrap(CIImage(data: original, options: [.expandToHDR: true]))
                    let filmHDR = try XCTUnwrap(CIImage(data: output, options: [.expandToHDR: true]))
                    XCTAssertGreaterThan(sourceHDR.contentHeadroom, 1, "Aim the camera at a scene with bright highlights")
                    XCTAssertGreaterThan(filmHDR.contentHeadroom, 1)
                    XCTAssertTrue(CGImageSourceCopyAuxiliaryDataInfoAtIndex(outputSource, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
                        || CGImageSourceCopyAuxiliaryDataInfoAtIndex(outputSource, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil)
                    print("physical_deferred_hdr source_headroom=\(sourceHDR.contentHeadroom) film_headroom=\(filmHDR.contentHeadroom)")
                }
                XCTAssertNotEqual(original, output)
                XCTAssertEqual(proxyPlaceholder, assetID)
                // Simulate a restart after PhotoKit developed/renamed the proxy and before its manifest update.
                let retried = try await PhotoLibrary.saveDeferredProxy(Data(), recipe: recipe, reservedAsset: XCTUnwrap(proxyPlaceholder))
                XCTAssertEqual(retried, assetID)
                print("physical_deferred_delivery id=\(id) size=\(asset.pixelWidth)x\(asset.pixelHeight) original_bytes=\(original.count) edited_bytes=\(output.count)")
                continue
            }
            if verifyDelivery && !verifyDeferred {
                XCTAssertNil(captured.deferredPhoto)
                let resources = PHAssetResource.assetResources(for: asset)
                XCTAssertFalse(resources.contains { $0.type == .adjustmentData || $0.type == .photoProxy })
                let photo = try XCTUnwrap(resources.first { $0.type == .photo })
                let originalURL = journal.root.appendingPathComponent("\(id).heic")
                try await PHAssetResourceManager.default().writeData(for: photo, toFile: originalURL, options: nil)
                let originalInPhotos = try Data(contentsOf: originalURL)
                let renderedCheckpoint = try XCTUnwrap(checkpointFile).readToEnd()
                XCTAssertEqual(originalInPhotos, renderedCheckpoint, "The first Photos original must contain the rendered film bytes")
                XCTAssertNotEqual(originalInPhotos, captured.imageData)
                if requestBackground {
                    let deadline = Date().addingTimeInterval(8)
                    while !didEnterBackground, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
                    XCTAssertTrue(didEnterBackground)
                }
                print("physical_film_delivery id=\(id) film=\(source.photoFilterName) original_matches=\(originalInPhotos == renderedCheckpoint) background=\(didEnterBackground) size=\(asset.pixelWidth)x\(asset.pixelHeight)")
                continue
            }
            let previewImage = await CapturePreviewRenderer.image(frame: previewFrame, lut: cube, recipe: recipe)
            let renderedPreview = try XCTUnwrap(previewImage)
            let previewAttachment = XCTAttachment(image: renderedPreview)
            previewAttachment.name = "viewfinder-\(focal.rawValue)mm-\(source.photoFilterName)-\(plan.format.rawValue)"
            previewAttachment.lifetime = .keepAlways
            add(previewAttachment)
            let attachment = XCTAttachment(data: output, uniformTypeIdentifier: CGImageSourceGetType(outputSource)! as String)
            attachment.name = "\(focal.rawValue)mm-\(source.photoFilterName)-\(plan.format.rawValue)-sRGB"
            attachment.lifetime = .keepAlways
            add(attachment)
            let libraryImage = try XCTUnwrap(FilmImagePipeline.decodePhoto(output, applyOrientation: true))
            let comparison = ["preview": CaptureComparisonDiagnostics.statistics(
                CIImage(cgImage: try XCTUnwrap(renderedPreview.cgImage)), context: renderContext),
                "library": CaptureComparisonDiagnostics.statistics(libraryImage, context: renderContext)]
            let metrics = XCTAttachment(data: try JSONEncoder().encode(comparison), uniformTypeIdentifier: "public.json")
            metrics.name = "paired-brightness-color-\(focal.rawValue)mm-\(source.photoFilterName)-\(plan.format.rawValue)"
            metrics.lifetime = .keepAlways
            add(metrics)
            print("physical_capture_validated model=\(model ?? "unknown") os=\(UIDevice.current.systemVersion) focal_mm=\(focal.rawValue) preview_crop=\(previewFrame.crop) frame_id=\(previewFrame.frameID) source_revision=\(previewFrame.sourceRevision) film=\(source.photoFilterName) format=\(plan.format.rawValue) input=\(plan.inputSpace.rawValue) raw_bytes=\(captured.imageData.count) output_bytes=\(output.count) size=\(asset.pixelWidth)x\(asset.pixelHeight) delivery_ms=\(Int(deliveryMs)) total_ms=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1_000))")
        }
        #endif
    }

    private struct RestartState: Codable {
        let pid: Int32
        let original: UUID
        let saved: UUID
        let asset: String
    }

    private static var restartDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("PhysicalCaptureRestartValidation", isDirectory: true)
    }

    @MainActor
    func testRecoverRealShutterInNewProcess() async throws {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_RESTART_STAGE"] == "read" else {
            throw XCTSkip("Run the opted-in physical producer and consumer in separate test processes")
        }
        let directory = Self.restartDirectory
        let state = try JSONDecoder().decode(RestartState.self, from: Data(contentsOf: directory.appendingPathComponent("state.json")))
        XCTAssertNotEqual(state.pid, ProcessInfo.processInfo.processIdentifier)
        let journal = CaptureJournal(root: directory.appendingPathComponent("jobs"))
        let expectedStems = try Dictionary(uniqueKeysWithValues: journal.jobs().map { job in
            (job.id, CaptureFilename.stem(number: try XCTUnwrap(job.recipe.fileNumber)))
        })
        let original = try Data(contentsOf: journal.file("original.image", for: state.original))
        let existing = try Data(contentsOf: journal.file("rendered.image", for: state.saved))
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let pipeline = CapturePipeline(journal: journal)
        var renderedFile: FileHandle?
        let phases = pipeline.$phases.sink {
            if $0[state.original] == .saving, renderedFile == nil {
                renderedFile = try? FileHandle(forReadingFrom: journal.file("rendered.image", for: state.original))
            }
        }
        defer { phases.cancel(); try? renderedFile?.close() }
        await pipeline.configure(container: container)
        await pipeline.retryPending()
        let deadline = Date().addingTimeInterval(60)
        while try !journal.jobs().isEmpty || pipeline.pendingCount != 0 {
            guard Date() < deadline else { return XCTFail(pipeline.lastError ?? "Recovery did not drain") }
            try await Task.sleep(for: .milliseconds(100))
        }
        await pipeline.retryPending()
        let rows = try ModelContext(container).fetch(FetchDescriptor<Photo>())
        XCTAssertEqual(Set(rows.map(\.id)), [state.original, state.saved])
        XCTAssertEqual(rows.count, 2)
        var matches: [String: Int] = [:]
        let date = try XCTUnwrap(rows.first?.timestamp)
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@",
            date.addingTimeInterval(-2) as NSDate, date.addingTimeInterval(2) as NSDate)
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            if let filename = PhotoLibrary.stillFilename(id: asset.localIdentifier) {
                matches[(filename as NSString).deletingPathExtension, default: 0] += 1
            }
        }
        let rendered = try XCTUnwrap(renderedFile).readToEnd()
        for row in rows {
            let stem = try XCTUnwrap(expectedStems[row.id])
            XCTAssertEqual(matches[stem], 1)
            let assetID = try XCTUnwrap(row.assetLocalIdentifier)
            XCTAssertEqual(PhotoLibrary.stillFilename(id: assetID).map { ($0 as NSString).deletingPathExtension }, stem)
            if row.id == state.saved { XCTAssertEqual(assetID, state.asset) }
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject)
            let photo = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .photo })
            let output = directory.appendingPathComponent("\(row.id).heic")
            try await PHAssetResourceManager.default().writeData(for: photo, toFile: output, options: nil)
            let bytes = try Data(contentsOf: output)
            XCTAssertEqual(bytes, row.id == state.saved ? existing : rendered)
            XCTAssertNotEqual(bytes, original)
        }
        try FileManager.default.removeItem(at: directory)
        print("physical_restart_recovered distinct_process=true assets=2 exactly_once=true")
    }

    @MainActor
    private func verifyBurstDelivery(camera: CameraManager, pipeline: CapturePipeline, journal: CaptureJournal,
                                    container: ModelContainer, source: FilmSource, key: String, lut: CubeLUT) async throws {
        let coordinator = CameraCoordinator(camera: camera, pipeline: pipeline)
        let selection = CameraCaptureSelection(source: source, lutKey: key, lut: lut, profile: source.captureRenderProfile,
            adjustment: nil, plan: .resolve(mode: .quality), curve: .preset(.none), curveFields: "", colorFields: "")
        var accepted: [UUID] = []
        var previews: [UUID] = []
        let switchToPhotos = ProcessInfo.processInfo.environment["JUSTSHOOT_SWITCH_TO_PHOTOS"] == "1"
        var pendingAtExit: Int?
        let observation = pipeline.$lastPreview.compactMap { $0?.id }.sink { id in
            previews.append(id)
            if switchToPhotos, accepted.count == 10, accepted.last == id {
                DiagnosticTrace(id: id.uuidString).event("test_open_photos", "burst=10")
                UIApplication.shared.open(URL(string: "photos-redirect://")!) { XCTAssertTrue($0) }
            }
        }
        let background = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { _ in
                pendingAtExit = pipeline.pendingCount
                camera.pauseSessionForBackground()
                Task { await pipeline.enterBackground() }
            }
        let foreground = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { _ in
                if pendingAtExit != nil { Task { await pipeline.retryPending() } }
            }
        defer { observation.cancel(); background.cancel(); foreground.cancel() }
        var peakPending = 0
        let start = ProcessInfo.processInfo.systemUptime
        for index in 0..<10 {
            let deadline = Date().addingTimeInterval(15)
            while (coordinator.isShutterBusy || !camera.isReadyToCapture || !pipeline.canCapture), Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            await coordinator.capture(selection: selection, currentLookKey: { key },
                onAccepted: { if let id = coordinator.activeShutterID { accepted.append(id) } }, onWillCapture: { _, _ in })
            XCTAssertNil(coordinator.error)
            guard accepted.count == index + 1 else { return XCTFail("Shutter was not admitted at index \(index)") }
            peakPending = max(peakPending, pipeline.pendingCount)
        }
        let issueSeconds = ProcessInfo.processInfo.systemUptime - start
        let deadline = Date().addingTimeInterval(90)
        while pipeline.lastCompletion?.captureID != accepted.last || pipeline.pendingCount != 0 {
            guard Date() < deadline else { return XCTFail(pipeline.lastError ?? coordinator.error ?? "Burst did not drain") }
            try await Task.sleep(for: .milliseconds(100))
        }
        let rows = try ModelContext(container).fetch(FetchDescriptor<Photo>())
        XCTAssertEqual(rows.count, 10)
        XCTAssertEqual(Set(rows.map(\.id)), Set(accepted))
        XCTAssertEqual(previews.last, accepted.last)
        if switchToPhotos { XCTAssertGreaterThan(try XCTUnwrap(pendingAtExit), 0) }
        let positions = previews.compactMap { accepted.firstIndex(of: $0) }
        XCTAssertEqual(positions, positions.sorted(), "An older thumbnail replaced a newer shot")
        let assets = Set(rows.compactMap(\.assetLocalIdentifier))
        XCTAssertEqual(assets.count, 10)
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: Array(assets), options: nil).count, 10)
        let stems = try accepted.map { captureID in
            let assetID = try XCTUnwrap(rows.first { $0.id == captureID }?.assetLocalIdentifier)
            let filename = try XCTUnwrap(PhotoLibrary.stillFilename(id: assetID))
            return (filename as NSString).deletingPathExtension
        }
        XCTAssertEqual(Set(stems).count, accepted.count)
        XCTAssertTrue(stems.allSatisfy { $0.hasPrefix(CaptureFilename.prefix) })
        XCTAssertTrue(try journal.jobs().isEmpty)
        print("physical_burst shots=\(rows.count) previews=\(previews.count) peak_pending=\(peakPending) pending_at_exit=\(pendingAtExit ?? 0) issue_seconds=\(issueSeconds) drain_seconds=\(ProcessInfo.processInfo.systemUptime - start)")
    }

    /// Replay one native exposure through every built-in look at full resolution.
    /// Render work stays off MainActor while the physical camera continues streaming.
    @MainActor
    private func attachUnifiedDiagnostics(_ data: Data) async throws {
        let original = XCTAttachment(data: data, uniformTypeIdentifier: "com.adobe.raw-image")
        original.name = "unified-original-proraw"
        original.lifetime = .keepAlways
        add(original)
        for preset in FilmPreset.allCases {
            let cube = try await FilmCapturePreparation.shared.displayLUT(source: .preset(preset), curve: .builtIn(.none))
            let result = try await Task.detached(priority: .userInitiated) {
                try autoreleasepool {
                    let context = CIContext(options: [.workingColorSpace: FilmImagePipeline.colorSpace,
                        .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
                    let recipe = RawCaptureRecipe(unifiedLUT: cube)
                    let decoder = try XCTUnwrap(CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image"))
                    let baseline = decoder.baselineExposure, boost = decoder.boostAmount, local = decoder.localToneMapAmount
                    RawFilmRenderer.configure(decoder, recipe: recipe)
                    XCTAssertEqual(decoder.baselineExposure, baseline)
                    XCTAssertEqual(decoder.boostAmount, boost)
                    XCTAssertEqual(decoder.localToneMapAmount, local)
                    let capture = CaptureRecipe(id: UUID(), captureDate: Date(), filterName: preset.rawValue,
                        displayLabel: nil, focalLength: 35, outputQuality: nil,
                        profile: FilmSource.preset(preset).captureRenderProfile, grainSeed: 1,
                        location: nil, lutDimension: cube.dimension, chromaticSceneCCT: nil,
                        photoDisplayTime: nil, raw: recipe,
                        plan: PhotoCapturePlan(version: 2, format: .appleProRAW, inputSpace: .displaySRGB, approximateLook: false))
                    let encoded = try XCTUnwrap(CapturePhotoRenderer.render(source: data, recipe: capture,
                        lut: cube, rawLUT: nil, grainSeed: 1))
                    let image = try XCTUnwrap(CIImage(data: encoded))
                    let scale = 512 / max(image.extent.width, image.extent.height)
                    let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    let png = try XCTUnwrap(context.pngRepresentation(of: small, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace))
                    let width = Int(small.extent.width), height = Int(small.extent.height)
                    var pixels = [Float](repeating: 0, count: width * height * 4)
                    context.render(small, toBitmap: &pixels, rowBytes: width * 16,
                        bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf,
                        colorSpace: FilmImagePipeline.colorSpace)
                    let luma = stride(from: 0, to: pixels.count, by: 4).map {
                        pixels[$0] * 0.2126 + pixels[$0 + 1] * 0.7152 + pixels[$0 + 2] * 0.0722
                    }.sorted()
                    XCTAssertTrue(luma.allSatisfy(\.isFinite))
                    print("unified_look_validated film=\(preset.rawValue) baseline=\(baseline) median=\(luma[luma.count / 2]) p90=\(luma[luma.count * 9 / 10]) output_bytes=\(encoded.count)")
                    return png
                }
            }.value
            let attachment = XCTAttachment(data: result, uniformTypeIdentifier: "public.png")
            attachment.name = "unified-sRGB-\(preset.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

/// A standalone UIKit-hosted test window needs the scene phase that WindowGroup supplies in the app.
private struct TestWindowScenePhase: ViewModifier {
    let scene: UIWindowScene
    @State private var phase = ScenePhase.active

    func body(content: Content) -> some View {
        content.environment(\.scenePhase, phase)
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification, object: scene)) { _ in phase = .inactive }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification, object: scene)) { _ in phase = .background }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification, object: scene)) { _ in phase = .active }
    }
}

private struct ValidationViewfinder: View {
    @ObservedObject var camera: CameraManager
    let key: String
    let texture: PreviewLUTTexture
    let profile: FilmRenderProfile
    var pipeline: CapturePipeline?
    var container: ModelContainer?
    var showsEntryCover = false
    var intensity: Float = 1

    var body: some View {
        RealtimePreviewView(manager: camera, resourcesReady: camera.entryPreparation.resourcesReady,
            lutCacheKey: key, preparedLUT: texture, lutIntensity: intensity,
            grain: profile.grain, optics: profile.optics, chromatic: profile.effectiveChromatic)
            .aspectRatio(camera.previewAspectRatio, contentMode: .fit)
            .background(.black)
        .overlay {
            if showsEntryCover {
                CameraEntryViewfinderCover(isOpen: camera.entryPreparation.isPreviewRevealed, shutterAnimationEnabled: true)
            }
        }
            .overlay(alignment: .bottomLeading) {
                if let pipeline, let container {
                    ValidationBadge(pipeline: pipeline).modelContainer(container)
                }
            }
    }
}

private struct ValidationBadge: View {
    @ObservedObject var pipeline: CapturePipeline
    @State private var hint: RecentPhotoThumbnail?

    var body: some View {
        RecentPhotosBadge(lastThumbnailHint: $hint, pendingPreview: pipeline.lastPreview,
            isShutterBusy: false, isProcessing: pipeline.lastPreview.map { pipeline.isProcessing($0.id) } ?? false,
            controlRotationAngle: .zero, orientation: .portrait)
    }
}
