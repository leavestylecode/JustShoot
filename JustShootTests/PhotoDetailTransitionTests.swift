import CoreImage
import XCTest
import SwiftUI
import SwiftData
import UIKit
@testable import JustShoot

@MainActor
final class PhotoDetailTransitionTests: XCTestCase {
    func testProgressKeepsToolbarActionIconFootprints() {
        func labelSize(systemImage: String, isWorking: Bool) -> CGSize {
            let label = PhotoDetailView.ToolbarActionLabel(systemImage: systemImage, isWorking: isWorking)
            let host = UIHostingController(rootView: label.controlSize(.large))
            return host.sizeThatFits(in: CGSize(width: 200, height: 100))
        }

        for systemImage in ["square.and.arrow.up", "trash"] {
            let idle = labelSize(systemImage: systemImage, isWorking: false)
            XCTAssertGreaterThan(idle.width, 0)
            XCTAssertGreaterThan(idle.height, 0)
            XCTAssertEqual(labelSize(systemImage: systemImage, isWorking: true), idle, systemImage)
        }
    }

    private func makePhoto(color: UIColor = .orange) async throws -> Photo {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        let photo = Photo(assetLocalIdentifier: nil, imageData: data)
        _ = await ImageLoader.shared.loadThumbnail(imageData: data, photoId: photo.id, maxPixel: 120)
        return photo
    }

    private func grid(_ photos: [Photo], source: PhotoGridTransitionSource) -> (UICollectionView, PhotoGridView.Coordinator) {
        let parent = PhotoGridView(catalog: PhotoGalleryCatalog(photos), zoomColumns: .constant(0),
            isSelecting: .constant(false), selectedPhotos: .constant([]), onOpen: { _ in }, transitionSource: source)
        let coordinator = PhotoGridView.Coordinator(parent)
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            collectionViewLayout: SquareGridLayout())
        collection.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        coordinator.makeDataSource(for: collection)
        collection.delegate = coordinator
        coordinator.apply(PhotoGalleryCatalog(photos), animating: false)
        collection.layoutIfNeeded()
        source.collectionView = collection
        return (collection, coordinator)
    }

    func testPagerVisitsOnlyVisiblePhotosAtDeepOffsetsInBothDirections() throws {
        let layout = PhotoPageLayout()
        let view = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), collectionViewLayout: layout)
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "page")
        let source = UICollectionViewDiffableDataSource<Int, Int>(collectionView: view) { view, path, _ in
            view.dequeueReusableCell(withReuseIdentifier: "page", for: path)
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        snapshot.appendSections([0])
        snapshot.appendItems(Array(0..<5000))
        source.applySnapshotUsingReloadData(snapshot)
        for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
            view.semanticContentAttribute = direction
            let offset = (layout.offset(for: 4721) + layout.offset(for: 4722)) / 2
            let rect = CGRect(origin: CGPoint(x: offset, y: 0), size: view.bounds.size)
            XCTAssertEqual(layout.index(at: offset), 4721.5)
            let cells = try XCTUnwrap(layout.layoutAttributesForElements(in: rect))
            XCTAssertEqual(Set(cells.map { $0.indexPath.item }), [4721, 4722])
            XCTAssertTrue(cells.allSatisfy { $0.size == view.bounds.size })
        }
        withExtendedLifetime(source) {}
    }

    func testFilmstripCentersBothEndsAndInterpolatesWithoutChangingItsStride() throws {
        let layout = PhotoFilmstripLayout()
        let view = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 44), collectionViewLayout: layout)
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "thumbnail")
        let source = UICollectionViewDiffableDataSource<Int, Int>(collectionView: view) { view, path, _ in
            view.dequeueReusableCell(withReuseIdentifier: "thumbnail", for: path)
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        snapshot.appendSections([0])
        snapshot.appendItems(Array(0..<5000))
        source.applySnapshotUsingReloadData(snapshot)
        for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
            view.semanticContentAttribute = direction
            view.layoutIfNeeded()
            for index in [CGFloat(0), 2499, 2499.5, 4999] {
                view.contentOffset.x = layout.offset(for: index)
                XCTAssertEqual(layout.index(at: view.contentOffset.x), index, accuracy: 0.01)
                let item = try XCTUnwrap(layout.layoutAttributesForItem(at: .init(item: Int(index), section: 0)))
                if index == index.rounded() {
                    XCTAssertEqual(item.center.x, view.bounds.midX, accuracy: 0.1)
                    XCTAssertEqual(item.size.width, layout.thumbnailHeight)
                } else {
                    let next = try XCTUnwrap(layout.layoutAttributesForItem(at: .init(item: Int(index) + 1, section: 0)))
                    XCTAssertEqual((item.center.x + next.center.x) / 2, view.bounds.midX, accuracy: 1 / view.traitCollection.displayScale)
                    XCTAssertEqual(item.size.width, next.size.width, accuracy: 1 / view.traitCollection.displayScale)
                    XCTAssertFalse(item.frame.intersects(next.frame))
                }
                XCTAssertLessThan(try XCTUnwrap(layout.layoutAttributesForElements(in: view.bounds)).count, 28)
            }
        }
    }

    func testInformationSwipePreservesMomentumBeyondTheHeader() {
        let state = DragDismissController()
        let controller = PhotoInformationScroll<Color, Color>.Controller(page: .black, information: .white, dismisser: state)
        controller.loadViewIfNeeded()
        let scroll = controller.scroll
        scroll.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let anchor = scroll.revealOffset
        func projectedTarget(release: CGFloat, projected: CGFloat, velocity: CGFloat = 1) -> CGFloat {
            scroll.contentOffset.y = 0
            controller.scrollViewWillBeginDragging(scroll)
            XCTAssertEqual(state.informationPhase, .moving)
            scroll.contentOffset.y = release
            var target = CGPoint(x: 0, y: projected)
            controller.scrollViewWillEndDragging(scroll, withVelocity: CGPoint(x: 0, y: velocity), targetContentOffset: &target)
            controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
            return target.y
        }
        XCTAssertEqual(projectedTarget(release: 12, projected: 20, velocity: 0), 12)
        XCTAssertEqual(scroll.contentOffset.y, 0)
        XCTAssertEqual(projectedTarget(release: anchor / 2, projected: anchor + 40), anchor / 2)
        XCTAssertEqual(scroll.contentOffset.y, anchor)
        XCTAssertEqual(projectedTarget(release: anchor + 64, projected: anchor + 110), anchor + 110)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(state.informationPhase, .information)
        scroll.contentOffset.y = 0
        XCTAssertEqual(state.informationPhase, .photo)
        XCTAssertTrue(controller.information.view.accessibilityElementsHidden)
    }

    func testInformationAndChromeFollowTheFingerInBothDirections() {
        let state = DragDismissController()
        let controller = PhotoInformationScroll<Color, Color>.Controller(page: .black, information: .white, dismisser: state)
        controller.loadViewIfNeeded()
        let scroll = controller.scroll
        scroll.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.scrollViewWillBeginDragging(scroll)
        for fraction: CGFloat in [0.25, 0.5, 1, 0.5, 0.25, 0] {
            scroll.contentOffset.y = scroll.revealOffset * fraction
            XCTAssertEqual(state.informationProgress, fraction, accuracy: 0.001)
            XCTAssertEqual(controller.information.view.alpha, fraction * fraction * (3 - 2 * fraction), accuracy: 0.001)
        }
    }

    func testReversingAnInformationDragKeepsImmersiveModeUntilInformationSettles() {
        let state = DragDismissController()
        state.toggleChrome()
        state.informationPhase = .moving
        state.informationDidScroll(visible: true)
        XCTAssertTrue(state.chromeHidden)
        state.informationDidScroll(visible: false)
        state.informationPhase = .photo
        XCTAssertTrue(state.chromeHidden)
        state.informationDidScroll(visible: true)
        state.informationPhase = .information
        XCTAssertFalse(state.chromeHidden)
    }

    func testInfoButtonCanReverseAnUnfinishedReveal() async throws {
        let state = DragDismissController()
        let controller = PhotoInformationScroll<Color, Color>.Controller(page: .black, information: .white, dismisser: state)
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        window.layoutIfNeeded()
        let scroll = controller.scroll
        scroll.reveal(true)
        if !UIAccessibility.isReduceMotionEnabled {
            try await waitFor { state.informationProgress > 0 && state.informationProgress < 1 }
            let position = scroll.contentOffset
            scroll.reveal(false)
            XCTAssertEqual(scroll.contentOffset, position)
        } else {
            XCTAssertEqual(scroll.contentOffset.y, scroll.revealOffset)
            scroll.reveal(false)
        }
        try await waitFor { scroll.revealDestination == nil && state.informationPhase == .photo }
        XCTAssertEqual(scroll.contentOffset.y, 0)
        XCTAssertTrue(controller.information.view.accessibilityElementsHidden)
    }

    func testReleasedInformationSwipeTravelsThroughTheDetentBeforeSettling() async throws {
        let state = DragDismissController()
        let controller = PhotoInformationScroll<Color, Color>.Controller(page: .black, information: .white, dismisser: state)
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        window.layoutIfNeeded()
        let scroll = controller.scroll
        let anchor = scroll.revealOffset
        scroll.contentOffset.y = anchor / 3
        scroll.reveal(true, releaseVelocity: 650)
        if !UIAccessibility.isReduceMotionEnabled {
            try await waitFor { scroll.contentOffset.y > anchor + 1 }
            XCTAssertEqual(state.informationPhase, .moving)
            XCTAssertEqual(state.informationProgress, 1)
        }
        try await waitFor { state.informationPhase == .information }
        // UIScrollView can round its final offset to a physical pixel.
        XCTAssertEqual(scroll.contentOffset.y, anchor, accuracy: 0.5 / window.screen.scale)

        scroll.contentOffset.y = anchor / 2
        scroll.reveal(false, releaseVelocity: -650)
        if !UIAccessibility.isReduceMotionEnabled {
            try await waitFor { scroll.contentOffset.y < -1 }
            XCTAssertFalse(state.showingInfo)
        }
        try await waitFor { state.informationPhase == .photo }
        XCTAssertEqual(scroll.contentOffset.y, 0)
    }

    func testEditingKeepsTheCurrentStillViewportAndRestoresItOnCancel() async throws {
        let photo = try await makePhoto()
        defer { ImageLoader.shared.removeDiskCache(for: photo.id) }
        let original = try XCTUnwrap(UIImage(data: XCTUnwrap(photo.imageData)))
        let controller = DragDismissController()
        func page(_ editor: PhotoEditorState?) -> PagerImage {
            PagerImage(photo: photo, isCurrent: true, loadsPreview: false, previewMaxPixel: 1000,
                       dismisser: controller, initialImage: original, editor: editor)
        }
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        let host = UIHostingController(rootView: page(nil))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        try await waitFor { controller.currentViewport?.transitionImage === original }
        let viewport = try XCTUnwrap(controller.currentViewport)
        let editor = PhotoEditorState(assetID: "editor-test")
        host.rootView = page(editor)
        try await waitFor { !viewport.isUserInteractionEnabled }
        XCTAssertTrue(controller.currentViewport === viewport)
        XCTAssertTrue(viewport.transitionImage === original)
        let edited = UIGraphicsImageRenderer(size: original.size).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: original.size))
        }
        editor.preview = edited
        try await waitFor { viewport.transitionImage === edited }
        host.rootView = page(nil)
        try await waitFor { viewport.isUserInteractionEnabled && viewport.transitionImage === original }
        XCTAssertNil(host.presentedViewController)
    }

    func testZoomSourceFollowsCurrentPhotoAcrossReorderAndDeletion() async throws {
        let first = try await makePhoto(), second = try await makePhoto()
        defer {
            ImageLoader.shared.removeDiskCache(for: first.id)
            ImageLoader.shared.removeDiskCache(for: second.id)
        }
        let source = PhotoGridTransitionSource()
        let (collection, coordinator) = grid([first, second], source: source)
        source.currentPhotoID = second.id
        XCTAssertTrue(source.cell(for: second.id) === collection.cellForItem(at: IndexPath(item: 1, section: 0)))
        coordinator.apply(PhotoGalleryCatalog([second, first]), animating: false)
        collection.layoutIfNeeded()
        XCTAssertTrue(source.cell(for: second.id) === collection.cellForItem(at: IndexPath(item: 0, section: 0)))
        coordinator.apply(PhotoGalleryCatalog([first]), animating: false)
        collection.layoutIfNeeded()
        XCTAssertNil(source.cell(for: second.id))
        let offset = collection.contentOffset
        source.revealCurrentPhotoIfNeeded()
        XCTAssertEqual(collection.contentOffset, offset)
        XCTAssertNotNil(source.cell(for: first.id))
        collection.contentOffset.y = 500
        XCTAssertNil(source.cell(for: first.id))
    }

    func testClosingAfterPagingMatchesTheNewCellBeforeAnimation() async throws {
        let first = try await makePhoto(), last = try await makePhoto()
        let photos = [first] + (0..<90).map { _ in Photo(assetLocalIdentifier: nil, imageData: nil) } + [last]
        defer { [first, last].forEach { ImageLoader.shared.removeDiskCache(for: $0.id) } }
        let source = PhotoGridTransitionSource()
        let (collection, coordinator) = grid(photos, source: source)
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.addSubview(collection)
        let canvas = PhotoTransitionCanvas()
        canvas.frame = root.view.bounds
        root.view.addSubview(canvas)
        source.canvas = canvas
        defer { window.isHidden = true; window.rootViewController = nil }
        let startOffset = collection.contentOffset
        let expansion = GalleryPhotoExpansion(photo: first, catalog: PhotoGalleryCatalog(photos), source: source)
        let firstCell = try XCTUnwrap(source.cell(for: first.id))
        XCTAssertTrue(expansion.initialImage === firstCell.transitionImage)
        XCTAssertEqual(expansion.match?.tile, firstCell.convert(firstCell.bounds, to: window))
        expansion.open(reduceMotion: false)
        try await waitFor { expansion.phase == .viewing }
        XCTAssertEqual(collection.contentOffset, startOffset)
        XCTAssertNil(source.cell(for: last.id))
        var closed = false
        expansion.close(photoID: last.id, viewport: nil, reduceMotion: false) { closed = true }
        let lastCell = try XCTUnwrap(source.cell(for: last.id))
        XCTAssertEqual(expansion.match?.tile, lastCell.convert(lastCell.bounds, to: window))
        XCTAssertTrue(expansion.match?.image === lastCell.transitionImage)
        XCTAssertNotEqual(collection.contentOffset.y, startOffset.y)
        try await waitFor { closed }
        XCTAssertNil(source.currentPhotoID)
        withExtendedLifetime(coordinator) {}
    }

    func testSuspendingBeforeFirstDisplayCommitSettlesOpeningAndClosingOnce() async throws {
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let canvas = PhotoTransitionCanvas()
        canvas.frame = root.view.bounds
        root.view.addSubview(canvas)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let match = GalleryPhotoExpansion.Match(image: image, tile: CGRect(x: 10, y: 10, width: 50, height: 50))
        var events: [String] = []
        XCTAssertTrue(canvas.move(match, opening: true) { events.append("opened") })
        canvas.afterOpeningCommit { events.append("presented") }
        canvas.finishTransition()
        XCTAssertEqual(events, ["presented", "opened"])
        XCTAssertTrue(canvas.move(match, opening: false) { events.append("closed") })
        canvas.finishTransition()
        canvas.finishTransition()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(events, ["presented", "opened", "closed"])
    }

    func testReducedMotionAndDeletionDuringOpeningCanCloseWithoutAMatch() async throws {
        let photo = try await makePhoto()
        defer { ImageLoader.shared.removeDiskCache(for: photo.id) }
        let source = PhotoGridTransitionSource()
        let (collection, coordinator) = grid([photo], source: source)
        let expansion = GalleryPhotoExpansion(photo: photo, catalog: PhotoGalleryCatalog([photo]), source: source)
        expansion.open(reduceMotion: true)
        XCTAssertNil(expansion.match)
        coordinator.apply(PhotoGalleryCatalog([]), animating: false)
        collection.layoutIfNeeded()
        var completions = 0
        expansion.close(photoID: nil, viewport: nil, reduceMotion: true) { completions += 1 }
        expansion.close(photoID: nil, viewport: nil, reduceMotion: true) { completions += 1 }
        try await waitFor { completions == 1 }
        XCTAssertEqual(expansion.phase, .closing)
        XCTAssertNil(source.currentPhotoID)
    }

    func testCoveredGridKeepsVisibleTransitionImagesButOrdinaryHidingReleasesThem() async throws {
        let photo = try await makePhoto()
        let photoID = photo.id
        defer { ImageLoader.shared.removeDiskCache(for: photoID) }
        let source = PhotoGridTransitionSource()
        let (collection, coordinator) = grid([photo], source: source)
        let cell = try XCTUnwrap(source.cell(for: photo.id))
        source.currentPhotoID = photo.id
        let image = try XCTUnwrap(cell.transitionImage)
        coordinator.setActive(false, in: collection)
        XCTAssertTrue(cell.transitionImage === image)
        coordinator.setActive(true, in: collection)
        source.currentPhotoID = nil

        coordinator.parent.isBackgrounded = true
        coordinator.setActive(false, in: collection)
        XCTAssertTrue(cell.transitionImage === image)
        coordinator.parent.isBackgrounded = false
        coordinator.setActive(true, in: collection)

        coordinator.setActive(false, in: collection)
        XCTAssertNil(cell.transitionImage)
    }

    func testGalleryKeepsChosenLightAppearanceAcrossFirstPhotoAndLastDeletion() async throws {
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: NavigationStack { GalleryView(isRevealed: false) }
            .galleryViewerHost().preferredColorScheme(AppAppearance.light.scheme).modelContainer(container))
        window.rootViewController = root
        let photo = try await makePhoto()
        let id = photo.id
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            ImageLoader.shared.removeDiskCache(for: id)
        }
        try await waitFor { root.view.traitCollection.userInterfaceStyle == .light }
        container.mainContext.insert(photo)
        try container.mainContext.save()
        try await waitFor { self.photoGrid(in: root.view)?.numberOfItems(inSection: 0) == 1 }
        XCTAssertEqual(root.view.traitCollection.userInterfaceStyle, .light)
        container.mainContext.delete(photo)
        try container.mainContext.save()
        try await waitFor { self.photoGrid(in: root.view) == nil }
        XCTAssertEqual(root.view.traitCollection.userInterfaceStyle, .light)
    }

    func testCurrentPhotoDeletionKeepsFrameThroughNeighborAndLastPhotoTransitions() async throws {
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let first = try await makePhoto()
        let next = try await makePhoto(color: .blue)
        let firstID = first.id, nextID = next.id
        next.timestamp = first.timestamp.addingTimeInterval(1)
        container.mainContext.insert(first)
        container.mainContext.insert(next)
        try container.mainContext.save()

        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        let root = UIHostingController(rootView: NavigationStack { GalleryView(isRevealed: false) }
            .galleryViewerHost().modelContainer(container))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            for id in [firstID, nextID] { ImageLoader.shared.removeDiskCache(for: id) }
        }

        let path = IndexPath(item: 0, section: 0)
        try await waitFor { (self.photoGrid(in: root.view)?.cellForItem(at: path) as? PhotoCell)?.transitionImage != nil }
        let grid = try XCTUnwrap(photoGrid(in: root.view))
        grid.delegate?.collectionView?(grid, didSelectItemAt: path)
        try await waitFor { self.visiblePhoto(in: root.view)?.photoID == firstID }
        let scroll: PhotoInformationScrollView = try XCTUnwrap(identifiedView("gallery.information.scroll", in: root.view))
        let state = try XCTUnwrap(scroll.dismisser)

        func remove(_ photo: Photo, id: UUID) throws {
            // Keep the confirmed deletion's frame before SwiftData invalidates the row.
            scroll.holdPhotoFrame(for: id)
            XCTAssertTrue(state.replacingPhoto)
            container.mainContext.delete(photo)
            try container.mainContext.save()
            NotificationCenter.default.post(name: .photoLibraryDidReconcile, object: nil)
        }

        capture("photo-before-deletion", window)
        try remove(first, id: firstID)
        capture("photo-held-during-deletion", window)
        scroll.revealReplacementPhoto(firstID, reduceMotion: false)
        XCTAssertTrue(state.replacingPhoto)
        try await waitFor { !state.replacingPhoto && self.visiblePhoto(in: root.view)?.photoID == nextID }
        XCTAssertTrue(identifiedView("gallery.information.scroll", in: root.view) === scroll)
        capture("photo-after-deletion", window)

        try remove(next, id: nextID)
        try await waitFor { scroll.window == nil }
        XCTAssertFalse(state.replacingPhoto)
        XCTAssertNil(photoGrid(in: root.view))
    }

    func testDetailKeepsItsAppearanceWhenThePageGradientIsEnabled() async throws {
        let defaults = UserDefaults.standard
        let preferences: [String: Any] = [
            "gallery.density": 3, AppAppearance.key: AppAppearance.light.rawValue,
            "appearance.background.enabled": false,
            "appearance.background.style": "gradient", "appearance.background.palette": "crimson",
            "appearance.background.origin": "top", "appearance.background.intensity": 1.0,
            "appearance.background.range": 1.0
        ]
        let previousValues = preferences.keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in previousValues { defaults.set(value, forKey: key) } }
        for (key, value) in preferences { defaults.set(value, forKey: key) }

        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let sample = await FilmCardImageCache.shared.loadImage(imageName: FilmSampleScene.fuji.filename, maxPixel: 1000)
        let photo = Photo(assetLocalIdentifier: nil, imageData: try XCTUnwrap(sample?.jpegData(compressionQuality: 0.9)))
        let id = photo.id
        container.mainContext.insert(photo)
        try container.mainContext.save()

        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        func gallery(_ scheme: ColorScheme?) -> some View {
            NavigationStack { GalleryView(isRevealed: false) }.galleryViewerHost().modelContainer(container).preferredColorScheme(scheme)
        }
        let root = UIHostingController(rootView: gallery(.light))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            ImageLoader.shared.removeDiskCache(for: id)
        }

        try await waitFor { self.photoGrid(in: root.view)?.numberOfItems(inSection: 0) == 1 }
        let grid = try XCTUnwrap(photoGrid(in: root.view))
        grid.delegate?.collectionView?(grid, didSelectItemAt: IndexPath(item: 0, section: 0))
        try await waitFor { self.visiblePhoto(in: root.view) != nil }
        let detail = root
        try await Task.sleep(for: .milliseconds(450))
        let context = CIContext()
        func backgroundPixel(_ name: String) throws -> [UInt8] {
            let view = try XCTUnwrap(detail.view)
            let photo = try XCTUnwrap(visiblePhoto(in: view))
            let fitted = photo.contentView.convert(photo.contentView.bounds, to: view)
            let navigation = try XCTUnwrap(viewControllers(in: detail).compactMap { $0 as? UINavigationController }.first)
            let top = navigation.navigationBar.convert(navigation.navigationBar.bounds, to: view).maxY
            XCTAssertGreaterThan(fitted.minY, top + 4)
            let point = CGPoint(x: view.bounds.midX, y: (top + fitted.minY) / 2)
            let snapshot = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: snapshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let image = CIImage(cgImage: try XCTUnwrap(snapshot.cgImage))
            let row = CGRect(x: floor(point.x * snapshot.scale),
                             y: floor(image.extent.height - point.y * snapshot.scale), width: 1, height: 1)
            var rgba = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &rgba, rowBytes: 4, bounds: row, format: .RGBA8,
                           colorSpace: CGColorSpaceCreateDeviceRGB())
            return rgba
        }

        XCTAssertEqual(detail.traitCollection.userInterfaceStyle, .light)
        let light = try backgroundPixel("detail-light")
        XCTAssertGreaterThan(Int(light[0]), 235)
        XCTAssertGreaterThan(Int(light[2]), 235)
        defaults.set(true, forKey: "appearance.background.enabled")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try backgroundPixel("detail-light-gradient-enabled"), light)

        defaults.set(AppAppearance.dark.rawValue, forKey: AppAppearance.key)
        root.rootView = gallery(.dark)
        try await waitFor { detail.view.traitCollection.userInterfaceStyle == .dark }
        try await Task.sleep(for: .milliseconds(200))
        let dark = try backgroundPixel("detail-dark-gradient-enabled")
        XCTAssertLessThan(Int(dark[0]), 20)
        XCTAssertLessThan(Int(dark[2]), 20)

        defaults.set(AppAppearance.automatic.rawValue, forKey: AppAppearance.key)
        window.overrideUserInterfaceStyle = .light
        root.rootView = gallery(nil)
        try await waitFor { detail.overrideUserInterfaceStyle == .unspecified && detail.traitCollection.userInterfaceStyle == .light }
    }

    func testGalleryCanScrollLastRowAboveCapsuleTabBar() async throws {
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        for _ in 0..<120 {
            container.mainContext.insert(Photo(assetLocalIdentifier: nil, imageData: nil))
        }
        try container.mainContext.save()
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let selection = Binding<MainTab>.constant(.photos)
        let root = UIHostingController(rootView: TabView(selection: selection) {
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
            Color.clear.mainTabItem(.films)
        }.galleryViewerHost().environment(\.capsuleTabSelection, selection).modelContainer(container))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        try await waitFor { self.photoGrid(in: root.view)?.numberOfItems(inSection: 0) == 120 }
        let grid = try XCTUnwrap(photoGrid(in: root.view))
        grid.layoutIfNeeded()
        let last = IndexPath(item: 119, section: 0)
        try await waitFor { grid.cellForItem(at: last) != nil }
        let cell = try XCTUnwrap(grid.cellForItem(at: last))
        let bar: UITabBar = try XCTUnwrap(identifiedView("main.tabs", in: root.view))
        XCTAssertLessThanOrEqual(cell.convert(cell.bounds, to: window).maxY, bar.convert(bar.bounds, to: window).minY)
    }

    func testCapsuleRestoresSelectionAndExposesFourNamedIconOnlyTabs() async throws {
        var selectedTab = MainTab.library
        let selection = Binding(get: { selectedTab }, set: { selectedTab = $0 })
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: Color.clear.mainTabRoot(.library)
            .environment(\.capsuleTabSelection, selection))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        root.view.layoutIfNeeded()
        let bar: UITabBar = try XCTUnwrap(identifiedView("main.tabs", in: root.view))
        let items = try XCTUnwrap(bar.items)
        XCTAssertEqual(items.map(\.accessibilityLabel), MainTab.allCases.map { String(localized: $0.title) })
        XCTAssertTrue(items.allSatisfy { $0.title == nil && $0.largeContentSizeImage != nil })
        XCTAssertEqual(bar.selectedItem?.tag, MainTab.library.rawValue)
        let photos = try XCTUnwrap(items.first { $0.tag == MainTab.photos.rawValue })
        bar.delegate?.tabBar?(bar, didSelect: photos)
        XCTAssertEqual(selectedTab, .photos)
    }

    func testDenseGridTapZoomsBeforeOpeningAndRestoresGridAndToolbar() async throws {
        let suite = "gallery-inline-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(40, forKey: "gallery.density")
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let samples = try FilmSampleScene.allCases.prefix(10).map { scene in
            try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: scene.filename, withExtension: nil)))
        }
        let photos = (0..<90).map { Photo(assetLocalIdentifier: nil, imageData: samples[$0 % samples.count]) }
        photos.forEach { container.mainContext.insert($0) }
        try container.mainContext.save()
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        let root = UIHostingController(rootView: TabView {
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
            Color.clear.mainTabItem(.films)
        }.galleryViewerHost().defaultAppStorage(defaults).modelContainer(container))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            photos.forEach { ImageLoader.shared.removeDiskCache(for: $0.id) }
        }
        let path = IndexPath(item: 75, section: 0)
        try await waitFor {
            guard let grid = self.photoGrid(in: root.view) as? PhotoGridCollectionView else { return false }
            return grid.overviewCanvas.mountedBandCount > 0 && !grid.overviewCanvas.hasMissingVisibleThumbnails()
        }
        let grid = try XCTUnwrap(photoGrid(in: root.view) as? PhotoGridCollectionView)
        let layout = try XCTUnwrap(grid.collectionViewLayout as? SquareGridLayout)
        XCTAssertEqual(layout.columns, 30)
        XCTAssertTrue(grid.visibleCells.isEmpty)
        // A tiny library must still put its tappable photos below the title bar.
        XCTAssertGreaterThan(grid.adjustedContentInset.top, 0)
        let overviewFrame = try XCTUnwrap(layout.layoutAttributesForItem(at: path)?.frame)
        XCTAssertGreaterThan(overviewFrame.midY - grid.bounds.minY, grid.adjustedContentInset.top)
        let coordinator = try XCTUnwrap(grid.delegate as? PhotoGridView.Coordinator)
        capture("gallery-smallest-overview", window)
        XCTAssertFalse(coordinator.collectionView(grid, shouldBeginMultipleSelectionInteractionAt: path))
        for columns in [15, 5] {
            grid.delegate?.collectionView?(grid, didSelectItemAt: path)
            try await waitFor {
                guard (grid.collectionViewLayout as? SquareGridLayout)?.columns == columns,
                      !coordinator.zoom.isZooming else { return false }
                if SquareGridLayout.coversHeader(columns: columns) {
                    return grid.overviewCanvas.mountedBandCount > 0
                        && !grid.overviewCanvas.hasMissingVisibleThumbnails()
                }
                return (grid.cellForItem(at: path) as? PhotoCell)?.transitionImage != nil
            }
        }
        XCTAssertFalse(grid.isEditing)
        XCTAssertFalse(grid.accessibilityElementsHidden)
        XCTAssertNil(visiblePhoto(in: root.view))
        let cell = try XCTUnwrap(grid.cellForItem(at: path) as? PhotoCell)
        let navigation = try XCTUnwrap(viewControllers(in: root).compactMap { $0 as? UINavigationController }
            .first { grid.isDescendant(of: $0.view) })
        let stackDepth = navigation.viewControllers.count
        let originalToolbar = toolbarSignature(navigation)
        let tabs = try XCTUnwrap(viewControllers(in: root).compactMap { $0 as? UITabBarController }.first)
        let tabFrame = tabs.tabBar.convert(tabs.tabBar.bounds, to: window)
        let originalTab = tabs.selectedIndex
        let tabHidden = tabs.tabBar.isHidden
        let bottomBarHidden = navigation.isToolbarHidden
        let offset = grid.contentOffset
        func geometry() -> String {
            "grid=\(grid.convert(grid.bounds, to: window)) offset=\(grid.contentOffset) inset=\(grid.adjustedContentInset) cell=\(cell.frame)"
        }
        let originalGeometry = geometry()
        let tile = cell.convert(cell.bounds, to: window)
        let moving: UIView = try XCTUnwrap(identifiedView("gallery.movingPhoto", in: root.view))
        capture("gallery-before-expansion", window)
        for cycle in 0..<2 {
            grid.delegate?.collectionView?(grid, didSelectItemAt: path)
            // The grid must also hold still while the navigation and tab bars change.
            var sawMovingPhoto = false
            for _ in 0..<25 {
                try await Task.sleep(for: .milliseconds(12))
                if !moving.isHidden, let width = moving.layer.presentation()?.bounds.width,
                   width > tile.width + 2, width < window.bounds.width - 2 {
                    sawMovingPhoto = true
                }
                XCTAssertEqual(cell.convert(cell.bounds, to: window).midY, tile.midY, accuracy: 1, "\(originalGeometry) → \(geometry())")
                XCTAssertEqual(toolbarSignature(navigation), originalToolbar)
                XCTAssertEqual(navigation.isToolbarHidden, bottomBarHidden)
                XCTAssertEqual(tabs.tabBar.convert(tabs.tabBar.bounds, to: window), tabFrame)
                XCTAssertEqual(tabs.selectedIndex, originalTab)
                XCTAssertEqual(tabs.tabBar.isHidden, tabHidden)
            }
            if !UIAccessibility.isReduceMotionEnabled { XCTAssertTrue(sawMovingPhoto, "The selected thumbnail must visibly expand through intermediate sizes") }
            XCTAssertTrue(grid.accessibilityElementsHidden)
            try await waitFor {
                self.visiblePhoto(in: root.view) != nil
            }
            XCTAssertNil(root.presentedViewController)
            XCTAssertEqual(navigation.viewControllers.count, stackDepth)
            XCTAssertEqual(toolbarSignature(navigation), originalToolbar)
            XCTAssertEqual((grid.collectionViewLayout as? SquareGridLayout)?.columns, 5)
            if cycle == 0 {
                capture("gallery-expanded", window)
                let viewport = try XCTUnwrap(visiblePhoto(in: root.view))
                let originalHeight = viewport.bounds.height
                let scroll: PhotoInformationScrollView = try XCTUnwrap(identifiedView("gallery.information.scroll", in: root.view))
                let origin = viewport.convert(viewport.bounds, to: window).midY
                scroll.reveal(true)
                try await waitFor { abs(scroll.contentOffset.y - scroll.revealOffset) < 1 }
                let revealed = viewport.convert(viewport.bounds, to: window).midY
                XCTAssertLessThan(revealed, origin)
                XCTAssertEqual(viewport.bounds.height, originalHeight, accuracy: 1)
                let dy: CGFloat = 70
                scroll.contentOffset.y += dy
                XCTAssertEqual(viewport.convert(viewport.bounds, to: window).midY, revealed - dy, accuracy: 1)
                XCTAssertNil(root.presentedViewController)
                XCTAssertEqual(navigation.viewControllers.count, stackDepth)
                scroll.reveal(false)
                try await waitFor { self.visiblePhoto(in: root.view) === viewport && scroll.contentOffset.y < 1 }
                XCTAssertEqual(viewport.convert(viewport.bounds, to: window).midY, origin, accuracy: 1)
                let strip: UICollectionView = try XCTUnwrap(identifiedView("gallery.scrubber", in: root.view))
                let neighbor = IndexPath(item: path.item + 2, section: 0)
                let target = try XCTUnwrap((grid.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>)?.itemIdentifier(for: neighbor))
                strip.delegate?.collectionView?(strip, didSelectItemAt: IndexPath(item: path.item - 2, section: 0))
                try await Task.sleep(for: .milliseconds(35))
                strip.delegate?.collectionView?(strip, didSelectItemAt: neighbor)
                try await waitFor { self.visiblePhoto(in: root.view)?.photoID == target }
                try await waitFor { (strip.cellForItem(at: neighbor)?.accessibilityTraits.contains(.selected)) == true }
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(visiblePhoto(in: root.view)?.photoID, target)
                XCTAssertNotNil(visiblePhoto(in: root.view)?.transitionImage)
            }
            let visible = try XCTUnwrap(visiblePhoto(in: root.view))
            XCTAssertTrue(visible.accessibilityPerformEscape())
            let returnDeadline = ContinuousClock.now + .seconds(2)
            while !moving.isHidden, ContinuousClock.now < returnDeadline {
                XCTAssertEqual(toolbarSignature(navigation), originalToolbar)
                XCTAssertEqual(tabs.tabBar.isHidden, tabHidden)
                XCTAssertEqual(tabs.tabBar.convert(tabs.tabBar.bounds, to: window), tabFrame)
                try await Task.sleep(for: .milliseconds(16))
            }
            try await waitFor { grid.isUserInteractionEnabled && !grid.accessibilityElementsHidden && moving.isHidden }
            XCTAssertNil(visiblePhoto(in: root.view))
            XCTAssertTrue(self.photoGrid(in: root.view) === grid)
            XCTAssertTrue(grid.cellForItem(at: path) === cell)
            XCTAssertEqual(grid.contentOffset, offset)
        }
    }

    private func capture(_ name: String, _ view: UIView) {
        let attachment = XCTAttachment(image: UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        })
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func visiblePhoto(in view: UIView) -> ZoomingScrollView? {
        let point = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        var candidate = view.hitTest(point, with: nil)
        while let hit = candidate {
            if let viewport = hit as? ZoomingScrollView { return viewport }
            candidate = hit.superview
        }
        return nil
    }

    private func viewControllers(in controller: UIViewController) -> [UIViewController] {
        [controller] + controller.children.flatMap { viewControllers(in: $0) }
    }

    private func toolbarItems(_ navigation: UINavigationController) -> [UIBarButtonItem] {
        let item = navigation.navigationBar.topItem
        return (item?.leftBarButtonItems ?? []) + (item?.rightBarButtonItems ?? [])
            + (item?.leadingItemGroups ?? []).flatMap(\.barButtonItems)
            + (item?.trailingItemGroups ?? []).flatMap(\.barButtonItems)
    }

    private func toolbarSignature(_ navigation: UINavigationController) -> [String] {
        [navigation.navigationBar.topItem?.title ?? "nil", "hidden=\(navigation.isNavigationBarHidden)"]
            + toolbarItems(navigation).map {
                "\($0.accessibilityLabel ?? $0.title ?? "unlabeled") enabled=\($0.isEnabled)"
            }
    }

    private func photoGrid(in view: UIView) -> UICollectionView? {
        identifiedView("gallery.grid", in: view)
    }

    private func identifiedView<T: UIView>(_ identifier: String, in view: UIView) -> T? {
        if view.accessibilityIdentifier == identifier, let match = view as? T { return match }
        for child in view.subviews {
            if let match: T = identifiedView(identifier, in: child) { return match }
        }
        return nil
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(predicate(), "Presentation did not settle")
    }
}

extension PhotoDetailTransitionTests {
    func testDeepLibraryInteractionFrameIntervals() async throws {
        let suite = "gallery-frames-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(3, forKey: "gallery.density")
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let samples = try FilmSampleScene.allCases.prefix(8).map { scene in
            try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: scene.filename, withExtension: nil)))
        }
        let photos = (0..<800).map { index in
            let photo = Photo(assetLocalIdentifier: nil, imageData: samples[index % samples.count])
            photo.timestamp = Date(timeIntervalSince1970: Double(2000 + index))
            container.mainContext.insert(photo)
            return photo
        }
        try container.mainContext.save()
        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let previous = window.windowScene?.windows.first(where: \.isKeyWindow)
        let root = UIHostingController(rootView: NavigationStack { GalleryView(isRevealed: false) }
            .galleryViewerHost().defaultAppStorage(defaults).modelContainer(container))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            photos.forEach { ImageLoader.shared.removeDiskCache(for: $0.id) }
        }
        try await waitFor { self.photoGrid(in: root.view)?.numberOfItems(inSection: 0) == photos.count }
        let grid = try XCTUnwrap(photoGrid(in: root.view))
        let path = IndexPath(item: 670, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
        try await waitFor { (grid.cellForItem(at: path) as? PhotoCell)?.transitionImage != nil }
        let frames = GalleryFrameProbe()
        frames.start()
        defer { frames.stop() }
        for cycle in 1...3 {
            try await Task.sleep(for: .milliseconds(500))
            frames.begin("open", cycle: cycle)
            grid.delegate?.collectionView?(grid, didSelectItemAt: path)
            try await Task.sleep(for: .milliseconds(950))
            frames.report()
            let viewport = try XCTUnwrap(visiblePhoto(in: root.view))
            XCTAssertEqual(viewport.photoID, photos[path.item].id)
            let pager: UICollectionView = try XCTUnwrap(identifiedView("gallery.pager", in: root.view))
            XCTAssertLessThanOrEqual(pager.visibleCells.count, 2)
            frames.begin("page", cycle: cycle)
            pager.setContentOffset(CGPoint(x: pager.contentOffset.x + pager.bounds.width, y: pager.contentOffset.y), animated: true)
            try await Task.sleep(for: .milliseconds(850))
            frames.report()
            let next = try XCTUnwrap(visiblePhoto(in: root.view))
            XCTAssertEqual(next.photoID, photos[path.item + 1].id)
            let pan = GalleryTestPan()
            let callback = NSSelectorFromString("handleDismissPan:")
            XCTAssertTrue(next.responds(to: callback))
            let restingCenter = next.contentView.convert(next.contentView.bounds, to: window).midY
            XCTAssertEqual(next.bounds.height, pager.bounds.height, accuracy: 1, "The page must fill its viewport")
            frames.begin("drag", cycle: cycle)
            pan.simulatedState = .began
            _ = next.perform(callback, with: pan)
            for step in 1...18 {
                try await Task.sleep(for: .milliseconds(16))
                pan.simulatedState = .changed
                pan.displacement = CGPoint(x: 0, y: step * 5)
                _ = next.perform(callback, with: pan)
            }
            try await Task.sleep(for: .milliseconds(20))
            let visibleDuringDrag = try XCTUnwrap(visiblePhoto(in: root.view))
            XCTAssertEqual(visibleDuringDrag.photoID, photos[path.item + 1].id)
            let image = visibleDuringDrag.contentView
            let draggedFrame = image.convert(image.bounds, to: window)
            XCTAssertEqual(draggedFrame.midY - restingCenter, pan.displacement.y, accuracy: 1)
            pan.simulatedState = .cancelled
            _ = next.perform(callback, with: pan)
            try await Task.sleep(for: .milliseconds(450))
            frames.report()
            let restored = try XCTUnwrap(visiblePhoto(in: root.view))
            XCTAssertEqual(restored.photoID, photos[path.item + 1].id)
            XCTAssertEqual(restored.contentView.convert(restored.contentView.bounds, to: window).midY, restingCenter, accuracy: 1)
            frames.begin("close", cycle: cycle)
            XCTAssertTrue(restored.accessibilityPerformEscape())
            try await Task.sleep(for: .milliseconds(750))
            frames.report()
            XCTAssertFalse(grid.accessibilityElementsHidden)
        }
    }
}

@MainActor
private final class GalleryTestPan: UIPanGestureRecognizer {
    var displacement = CGPoint.zero
    override func translation(in view: UIView?) -> CGPoint { displacement }
    var simulatedState = UIGestureRecognizer.State.possible
    override var state: UIGestureRecognizer.State {
        get { simulatedState }
        set { simulatedState = newValue }
    }
}

@MainActor
private final class GalleryFrameProbe: NSObject {
    private var link: CADisplayLink?
    private var previous = CACurrentMediaTime()
    private var label = ""
    private var intervals: [Double] = []

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() { link?.invalidate() }

    func begin(_ stage: String, cycle: Int) {
        label = "\(stage) cycle=\(cycle)"
        intervals.removeAll(keepingCapacity: true)
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        if !label.isEmpty { intervals.append((now - previous) * 1000) }
        previous = now
    }

    func report() {
        let sorted = intervals.sorted()
        guard !sorted.isEmpty else { XCTFail("No display callbacks for \(label)"); return }
        print("GALLERY_FRAMES \(label) callbacks=\(sorted.count) max_ms=\(Int(sorted.last!)) p95_ms=\(Int(sorted[Int(Double(sorted.count - 1) * 0.95)])) over50=\(sorted.filter { $0 > 50 }.count)")
        label = ""
    }
}
