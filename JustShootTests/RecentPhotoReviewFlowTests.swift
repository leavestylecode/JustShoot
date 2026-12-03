import XCTest
import SwiftData
import SwiftUI
import CoreImage
@testable import JustShoot

/// Parks the injected PhotoKit re-read so a real pipeline stays visibly in flight.
private actor ReviewFlowGate {
    private var pending: [String: CheckedContinuation<Data, any Error>] = [:]

    func wait(_ id: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
        }
    }

    func resolve(_ id: String, with data: Data) {
        pending.removeValue(forKey: id)?.resume(returning: data)
    }
}

@MainActor
final class RecentPhotoReviewFlowTests: XCTestCase {
    func testReviewControlsStayEnabledWhenPresentingCameraControlsBecomeDisabled() async throws {
        let container = try container()
        let photos = try makePhotos(in: container)
        let ids = photos.map(\.id)
        var reviewEnabledByCameraState: [Bool: Bool] = [:]
        func camera(disabled: Bool) -> some View {
            Color.black
                .fullScreenCover(isPresented: .constant(true)) {
                    PhotoReviewNavigation(onClose: {}) {
                        PhotoDetailView(photo: photos[2], allPhotos: photos)
                            .background {
                                EnabledProbe { reviewEnabledByCameraState[disabled] = $0 }.id(disabled)
                            }
                    }
                }
                .disabled(disabled)
                .modelContainer(container)
        }
        let root = UIHostingController(rootView: camera(disabled: false))
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { cleanUp(window: window, ids: ids) }
        try await waitFor {
            reviewEnabledByCameraState[false] == true && root.presentedViewController?.isBeingPresented == false
        }

        root.rootView = camera(disabled: true)
        try await waitFor { reviewEnabledByCameraState[true] != nil }
        XCTAssertEqual(reviewEnabledByCameraState[true], true, "Preparing the camera must leave the photo controls interactive")
    }

    func testExternalDeletionStaysAdjacentAndClosingLastPhotoReturnsToCamera() async throws {
        let container = try container()
        let photos = try makePhotos(in: container)
        let ids = photos.map(\.id)
        var selection = ids[2]
        var closed = false
        let view = NavigationStack {
            PhotoDetailView(photo: photos[2], allPhotos: photos,
                onSelectionChanged: { selection = $0 }, onClose: { closed = true })
        }.modelContainer(container).tint(.white).preferredColorScheme(.dark)
        let window = try await host(view)
        defer { cleanUp(window: window, ids: ids) }
        try await waitFor {
            self.viewports(in: window).contains { viewport in
                viewport.convert(viewport.bounds, to: window).contains(CGPoint(x: window.bounds.midX, y: window.bounds.midY))
            }
        }
        XCTAssertEqual(selection, ids[2], "Opening another page must preserve the requested photo")
        try await snapshot(window, name: "recent-photos-all-films")
        container.mainContext.delete(photos[2])
        try container.mainContext.save()
        NotificationCenter.default.post(name: .photoLibraryDidReconcile, object: nil)
        try await waitFor { selection == ids[1] }
        XCTAssertFalse(closed)
        container.mainContext.delete(photos[1])
        try container.mainContext.save()
        NotificationCenter.default.post(name: .photoLibraryDidReconcile, object: nil)
        try await waitFor { selection == ids[0] }
        container.mainContext.delete(photos[0])
        try container.mainContext.save()
        NotificationCenter.default.post(name: .photoLibraryDidReconcile, object: nil)
        try await waitFor { closed }
    }

    func testPreviewAlreadyCommittedBeforePresentationOpensSavedPhotoAcrossFilms() async throws {
        let container = try container()
        let photos = try makePhotos(in: container)
        let ids = photos.map(\.id)
        let preview = CapturePreview(id: ids[1], filterName: "second-film",
            image: try XCTUnwrap(UIImage(data: try XCTUnwrap(photos[1].imageData))))
        let pipeline = CapturePipeline()
        var closed = false
        let view = NavigationStack {
            CapturePreviewReview(preview: preview, catalog: PhotoGalleryCatalog(photos, pending: preview), pipeline: pipeline, onClose: { closed = true })
        }.modelContainer(container).tint(.white).preferredColorScheme(.dark)
        let window = try await host(view)
        defer { cleanUp(window: window, ids: ids) }
        // No lastCompletion exists: the preview's committed identity must recover the detail.
        XCTAssertNil(pipeline.lastCompletion)
        try await waitFor { !self.viewports(in: window).isEmpty }
        XCTAssertFalse(closed)
        try await snapshot(window, name: "recent-preview-committed")
        for photo in photos { container.mainContext.delete(photo) }
        try container.mainContext.save()
        NotificationCenter.default.post(name: .photoLibraryDidReconcile, object: nil)
        try await waitFor { closed }
    }

    func testPendingPreviewKeepsAllPhotosAvailable() async throws {
        let container = try container()
        let photos = try makePhotos(in: container)
        let ids = photos.map(\.id)
        let preview = CapturePreview(id: UUID(), filterName: "another-film",
            image: try XCTUnwrap(UIImage(data: try XCTUnwrap(photos[1].imageData))))
        let window = try await host(NavigationStack {
            CapturePreviewReview(preview: preview, catalog: PhotoGalleryCatalog(photos, pending: preview), pipeline: CapturePipeline(), onClose: {})
        }.modelContainer(container).tint(.white).preferredColorScheme(.dark))
        defer { cleanUp(window: window, ids: ids) }
        try await waitFor { self.viewports(in: window).contains { $0.photoID == preview.id } }
        let strip = try XCTUnwrap(filmstrip(in: window))
        XCTAssertEqual(strip.numberOfItems(inSection: 0), photos.count + 1)
        XCTAssertEqual(strip.targetIndex, photos.count)
        XCTAssertTrue((strip.cellForItem(at: IndexPath(item: photos.count, section: 0)) as? PhotoStripCell)?.displayedImage === preview.image)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Photo>()), photos.count)
        try await snapshot(window, name: "recent-preview-all-photos")
    }

    func testPendingPreviewUsesAppAppearanceOverAnIndependentlyDarkCamera() async throws {
        let suite = "capture-preview-appearance-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "appearance.background.enabled")
        defaults.set(BackgroundStyle.gradient.rawValue, forKey: "appearance.background.style")
        defaults.set(BackgroundPalette.cyan.rawValue, forKey: "appearance.background.palette")
        defaults.set(1.0, forKey: "appearance.background.intensity")
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try container()
        let sample = try XCTUnwrap(UIImage(systemName: "photo"))
        let preview = CapturePreview(id: UUID(), filterName: "test", image: sample)
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        window.overrideUserInterfaceStyle = .light
        let root = UIHostingController(rootView: Color.black.fullScreenCover(isPresented: .constant(true)) {
            PhotoReviewNavigation(onClose: {}) {
                CapturePreviewReview(preview: preview, catalog: PhotoGalleryCatalog([], pending: preview), pipeline: CapturePipeline(), onClose: {})
            }
        }
        .modifier(CameraColorScheme(scheme: .dark))
        .defaultAppStorage(defaults)
        .modelContainer(container))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { cleanUp(window: window, ids: []) }

        try await waitFor { !self.viewports(in: window).isEmpty && root.presentedViewController?.isBeingPresented == false }
        let viewport = try XCTUnwrap(viewports(in: window).first)
        func brightness() throws -> UInt8 {
            let point = CGPoint(x: window.bounds.midX, y: window.bounds.height * 0.2)
            XCTAssertFalse(viewport.contentView.convert(viewport.contentView.bounds, to: window).contains(point))
            let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in
                window.drawHierarchy(in: window.bounds.offsetBy(dx: -point.x, dy: -point.y), afterScreenUpdates: true)
            }
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(CIImage(cgImage: try XCTUnwrap(image.cgImage)), toBitmap: &pixel, rowBytes: 4,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
                               colorSpace: CGColorSpaceCreateDeviceRGB())
            return pixel[0]
        }
        XCTAssertGreaterThan(try brightness(), 235)
        defaults.set(AppAppearance.dark.rawValue, forKey: AppAppearance.key)
        try await waitFor { viewport.traitCollection.userInterfaceStyle == .dark }
        XCTAssertLessThan(try brightness(), 20)
        defaults.set(AppAppearance.automatic.rawValue, forKey: AppAppearance.key)
        try await waitFor { viewport.traitCollection.userInterfaceStyle == .light }
        XCTAssertGreaterThan(try brightness(), 235)
    }

    private func container() throws -> ModelContainer {
        try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    func testBrowsingAnotherPhotoIsPreservedWhenCaptureCompletes() async throws {
        let container = try container()
        let lut = try CubeLUT.parse("LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1")
        let ciImage = CIImage(color: CIColor(red: 0.4, green: 0.5, blue: 0.6))
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 64))
        let data = try XCTUnwrap(CIContext().jpegRepresentation(of: ciImage, colorSpace: FilmImagePipeline.colorSpace))
        let recipe = CaptureRecipe(id: UUID(), captureDate: Date(), filterName: "flow", displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: FilmPreset.fujiC200.renderProfile,
            grainSeed: 1, location: nil, lutDimension: lut.dimension, chromaticSceneCCT: nil,
            photoDisplayTime: nil, plan: .resolve(mode: .quality))
        let journalRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: journalRoot) }
        let journal = CaptureJournal(root: journalRoot)
        _ = try journal.stage(recipe: recipe, imageData: data, movieURL: nil, lut: lut,
            deferredPhoto: DeferredPhotoState(width: 48, height: 64, assetIdentifier: recipe.id.uuidString))
        let photos = try makePhotos(in: container)
        let gate = ReviewFlowGate()
        let pipeline = CapturePipeline(journal: journal,
            finalizeDeferredPhoto: { id, _ in try await gate.wait(id) },
            prepareDeferredEditingInput: { _ in nil },
            saveDeferredAdjustment: { _, _, _, _ in })
        await pipeline.configure(container: container)
        try await waitFor { pipeline.phases[recipe.id] == .preparing }

        let preview = CapturePreview(id: recipe.id, filterName: "flow",
            image: try XCTUnwrap(UIImage(data: data)))
        let window = try await host(NavigationStack {
            CapturePreviewReview(preview: preview, catalog: PhotoGalleryCatalog(photos, pending: preview), pipeline: pipeline, onClose: {})
        }.modelContainer(container).tint(.white).preferredColorScheme(.dark))
        defer { cleanUp(window: window, ids: photos.map(\.id) + [preview.id]) }

        try await waitFor { self.viewports(in: window).contains { $0.photoID == preview.id } }
        let strip = try XCTUnwrap(filmstrip(in: window))
        let path = IndexPath(item: 1, section: 0)
        strip.delegate?.collectionView?(strip, didSelectItemAt: path)
        try await waitFor { strip.targetIndex == path.item }
        await gate.resolve(recipe.id.uuidString, with: data)
        try await waitFor { pipeline.lastCompletion?.captureID == recipe.id }
        XCTAssertEqual(strip.targetIndex, path.item)
        XCTAssertEqual(strip.numberOfItems(inSection: 0), photos.count + 1)
        XCTAssertTrue(viewports(in: window).contains { $0.photoID == photos[path.item].id })
    }

    func testDevelopingPhotoSharpensInTheSameZoomedViewport() async throws {
        let container = try container()
        let photos = try makePhotos(in: container, size: CGSize(width: 800, height: 600))
        let final = photos[2]
        let source = try XCTUnwrap(UIImage(data: try XCTUnwrap(final.imageData)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 32, height: 24)
        let poster = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
        let pending = CapturePreview(id: final.id, filterName: "film-2", image: poster, captureDate: final.timestamp)
        let catalog = PhotoGalleryCatalog(Array(photos.prefix(2)), pending: pending)
        func detail(resolved: Photo?) -> some View {
            NavigationStack {
                PhotoDetailView(photoID: pending.id, catalog: catalog, initialImage: poster, galleryExpansion: nil,
                    resolvedCapture: resolved, onSelectionChanged: { _ in }, onClose: {})
            }.modelContainer(container).preferredColorScheme(.dark)
        }
        let root = UIHostingController(rootView: detail(resolved: nil))
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { cleanUp(window: window, ids: photos.map(\.id)) }
        try await waitFor { self.viewports(in: window).contains { $0.transitionImage === poster } }
        let viewport = try XCTUnwrap(viewports(in: window).first { $0.photoID == pending.id })
        let strip = try XCTUnwrap(filmstrip(in: window))
        let stripFrame = strip.convert(strip.bounds, to: window)
        try await snapshot(window, name: "detail-capture-pending")
        viewport.setZoomScale(2, animated: false)
        let frame = viewport.contentView.convert(viewport.contentView.bounds, to: window)
        root.rootView = detail(resolved: final)
        try await waitFor { (viewport.transitionImage?.cgImage?.width ?? 0) > 32 }
        if !UIAccessibility.isReduceMotionEnabled {
            let fade = try XCTUnwrap(viewport.contentView.layer.animation(forKey: kCATransition) as? CATransition)
            XCTAssertEqual(fade.type, .fade)
        }
        XCTAssertTrue(viewports(in: window).contains { $0 === viewport })
        XCTAssertEqual(viewport.zoomScale, 2, accuracy: 0.01)
        XCTAssertEqual(viewport.contentView.convert(viewport.contentView.bounds, to: window), frame)
        XCTAssertEqual(strip.convert(strip.bounds, to: window), stripFrame)
        XCTAssertEqual(strip.targetIndex, 2)
        viewport.setZoomScale(1, animated: false)
        try await snapshot(window, name: "detail-capture-resolved")
    }

    private func filmstrip(in view: UIView) -> PhotoBrowserTrack<PhotoStripCell>.TrackView? {
        if let strip = view as? PhotoBrowserTrack<PhotoStripCell>.TrackView { return strip }
        return view.subviews.lazy.compactMap { self.filmstrip(in: $0) }.first
    }

    private func makePhotos(in container: ModelContainer, size: CGSize = CGSize(width: 600, height: 800)) throws -> [Photo] {
        let colors: [UIColor] = [.systemOrange, .systemTeal, .systemIndigo]
        let photos = try colors.enumerated().map { index, color in
            let image = UIGraphicsImageRenderer(size: size).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.white.withAlphaComponent(0.6).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: (size.width - 400) / 2, y: (size.height - 400) / 2, width: 400, height: 400))
            }
            let photo = Photo(assetLocalIdentifier: nil,
                imageData: try XCTUnwrap(image.jpegData(compressionQuality: 0.9)),
                filmPresetName: index == 0 ? nil : "film-\(index)")
            photo.timestamp = Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60))
            container.mainContext.insert(photo)
            return photo
        }
        try container.mainContext.save()
        return photos
    }

    private func host<V: View>(_ view: V) async throws -> UIWindow {
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func cleanUp(window: UIWindow, ids: [UUID]) {
        window.isHidden = true
        window.rootViewController = nil
        for id in ids { ImageLoader.shared.removeDiskCache(for: id) }
    }

    private func viewports(in view: UIView) -> [ZoomingScrollView] {
        (view as? ZoomingScrollView).map { [$0] } ?? view.subviews.flatMap { viewports(in: $0) }
    }

    private func waitFor(file: StaticString = #filePath, line: UInt = #line, _ predicate: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !(await predicate()), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let settled = await predicate()
        XCTAssertTrue(settled, "Photo review did not settle", file: file, line: line)
    }

    private func snapshot(_ window: UIWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(300))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
        try XCTUnwrap(image.pngData()).write(to: url)
        print("photo_review_snapshot path=\(url.path)")
    }
}

private struct EnabledProbe: View {
    @Environment(\.isEnabled) private var isEnabled
    let changed: (Bool) -> Void

    var body: some View {
        Color.clear.onChange(of: isEnabled, initial: true) { _, enabled in changed(enabled) }
    }
}
