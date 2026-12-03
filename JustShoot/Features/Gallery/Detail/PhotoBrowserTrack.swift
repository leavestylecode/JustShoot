import SwiftUI
import UIKit

/// Both tracks address the same catalog directly, including jumps across large libraries.
struct PhotoBrowserTrack<Cell: UICollectionViewCell>: UIViewRepresentable {
    enum Style: Equatable {
        case pages
        case thumbnails(CGFloat)
    }

    let style: Style
    let motion: PhotoBrowserMotion
    let catalog: PhotoGalleryCatalog
    @Binding var selection: UUID?
    var previewIDs: Set<UUID> = []
    var editingID: String?
    var capturePoster: UIImage?
    var loadsThumbnails = true
    var onThumbnailTap: ((UUID, Int, UIImage) -> Void)?
    let configure: (Cell, PhotoGalleryCatalog.Item, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TrackView {
        let view: TrackView
        switch style {
        case .pages:
            view = TrackView(frame: .zero, collectionViewLayout: PhotoPageLayout())
        case .thumbnails(let height):
            let layout = PhotoFilmstripLayout()
            layout.thumbnailHeight = height
            view = TrackView(frame: .zero, collectionViewLayout: layout)
            view.decelerationRate = .normal
            motion.filmstrip = view
        }
        view.backgroundColor = .clear
        view.showsHorizontalScrollIndicator = false
        view.scrollsToTop = false
        view.contentInsetAdjustmentBehavior = .never
        view.selfSizingInvalidation = .disabled
        view.isPagingEnabled = style == .pages
        view.isScrollEnabled = editingID == nil
        view.allowsSelection = style != .pages
        view.accessibilityIdentifier = style == .pages ? "gallery.pager" : "gallery.scrubber"
        view.register(Cell.self, forCellWithReuseIdentifier: "image")
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: TrackView, context: Context) {
        let old = context.coordinator.parent
        context.coordinator.parent = self
        if old.editingID != editingID { view.isScrollEnabled = editingID == nil }
        let catalogChanged = old.catalog !== catalog
        let revision = selection.flatMap { catalog[$0] }.map { PhotoEditChanges.shared[$0] } ?? 0
        let edited = view.editRevision != revision
        view.editRevision = revision
        let index = selection.flatMap { catalog.indexByID[$0] }
        let previousIndex = view.targetIndex
        let moved = previousIndex != index
        let hadSelection = view.targetIndex != nil
        view.targetIndex = index
        let styleChanged = style != view.style
        // Resolving the capture in its existing slot must keep the hosted viewport and zoom.
        let orderChanged = catalogChanged && old.catalog.ids != catalog.ids
        if styleChanged || orderChanged {
            if orderChanged, style != .pages, motion.scrubbing {
                view.isScrollEnabled = false
                view.isScrollEnabled = true
                motion.scrubbing = false
            }
            view.style = style
            view.needsPosition = true
            if orderChanged { view.reloadData() }
            view.setNeedsLayout()
        }
        if moved && !(style != .pages && motion.scrubbing) {
            // UIKit already positioned the pager when the user finished a swipe.
            view.position(animated: hadSelection && !catalogChanged && !motion.scrubbing && !UIAccessibility.isReduceMotionEnabled)
        }
        guard old.capturePoster !== capturePoster || old.loadsThumbnails != loadsThumbnails || old.editingID != editingID || edited || moved || styleChanged || catalogChanged || old.previewIDs != previewIDs else { return }
        if case .thumbnails = style, moved, !styleChanged, !catalogChanged, !edited, old.loadsThumbnails == loadsThumbnails {
            // UIKit lays out the continuous emphasis. Only the two changed
            // accessibility selections need reconfiguration while scrubbing.
            for item in [previousIndex, index].compactMap({ $0 }) {
                let path = IndexPath(item: item, section: 0)
                if let cell = view.cellForItem(at: path) { context.coordinator.configure(cell, at: path) }
            }
        } else {
            for cell in view.visibleCells {
                guard let path = view.indexPath(for: cell) else { continue }
                context.coordinator.configure(cell, at: path)
            }
        }
    }

    static func dismantleUIView(_ view: TrackView, coordinator: Coordinator) {
        view.delegate = nil
        if coordinator.parent.motion.filmstrip === view {
            coordinator.parent.motion.filmstrip = nil
            coordinator.parent.motion.scrubbing = false
        }
    }

    final class TrackView: UICollectionView {
        var editRevision = 0
        var style: Style?
        var targetIndex: Int?
        var needsPosition = true
        private var lastSize = CGSize.zero
        private weak var outgoingFrame: UIView?

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            if gesture === panGestureRecognizer, style == .pages {
                let velocity = panGestureRecognizer.velocity(in: self)
                if abs(velocity.y) > abs(velocity.x) { return false }
            }
            return super.gestureRecognizerShouldBegin(gesture)
        }

        override func layoutSubviews() {
            if let style, !bounds.isEmpty, bounds.size != lastSize || needsPosition {
                lastSize = bounds.size
                if case .thumbnails(let height) = style {
                    (collectionViewLayout as? PhotoFilmstripLayout)?.thumbnailHeight = height
                }
                collectionViewLayout.invalidateLayout()
                // Start at the selected photo before UIKit creates visible cells.
                // This matters when opening a large catalog near its newest end.
                if let targetIndex, numberOfSections > 0, targetIndex < numberOfItems(inSection: 0) {
                    if let pages = collectionViewLayout as? PhotoPageLayout {
                        bounds.origin.x = pages.offset(for: targetIndex)
                    } else if let strip = collectionViewLayout as? PhotoFilmstripLayout {
                        bounds.origin.x = strip.offset(for: CGFloat(targetIndex))
                    }
                }
                needsPosition = true
            }
            super.layoutSubviews()
            if needsPosition, !bounds.isEmpty {
                needsPosition = false
                position(animated: false)
            }
        }

        func position(animated: Bool) {
            guard !needsPosition, !bounds.isEmpty, let targetIndex,
                  numberOfSections > 0, targetIndex < numberOfItems(inSection: 0) else { return }
            let path = IndexPath(item: targetIndex, section: 0)
            if let strip = collectionViewLayout as? PhotoFilmstripLayout {
                let x = strip.offset(for: CGFloat(targetIndex))
                if abs(contentOffset.x - x) > 0.5 {
                    setContentOffset(CGPoint(x: x, y: 0), animated: animated)
                }
                return
            }
            if let frame = layoutAttributesForItem(at: path)?.frame, abs(frame.midX - bounds.midX) < 0.5 { return }
            guard animated else {
                outgoingFrame?.removeFromSuperview()
                scrollToItem(at: path, at: .centeredHorizontally, animated: false)
                return
            }
            // A strip tap can jump across hundreds of pages. Composite the visible frame
            // over the destination without visiting intermediate cells or changing selection again.
            let outgoing = snapshotView(afterScreenUpdates: false)
            outgoingFrame?.removeFromSuperview()
            scrollToItem(at: path, at: .centeredHorizontally, animated: false)
            layoutIfNeeded()
            guard let outgoing else { return }
            outgoingFrame = outgoing
            outgoing.frame = bounds
            outgoing.isUserInteractionEnabled = false
            outgoing.accessibilityElementsHidden = true
            addSubview(outgoing)
            UIView.animate(withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]) {
                outgoing.alpha = 0
            } completion: { _ in outgoing.removeFromSuperview() }
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        var parent: PhotoBrowserTrack
        private var feedback: UISelectionFeedbackGenerator?
        private var lastFeedbackIndex: Int?
        private var lastFeedbackTime: CFTimeInterval = 0
        private var lastPosterTime: CFTimeInterval = 0

        init(_ parent: PhotoBrowserTrack) { self.parent = parent }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.catalog.items.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            collectionView.dequeueReusableCell(withReuseIdentifier: "image", for: indexPath)
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            configure(cell, at: indexPath)
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? PhotoStripCell)?.endDisplay()
            (cell as? PhotoPageCell)?.endDisplay()
        }

        func configure(_ cell: UICollectionViewCell, at path: IndexPath) {
            guard let cell = cell as? Cell, parent.catalog.items.indices.contains(path.item) else { return }
            let item = parent.catalog.items[path.item]
            parent.configure(cell, item, item.id == parent.selection)
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            collectionView.deselectItem(at: indexPath, animated: false)
            endScrubFeedback()
            parent.motion.scrubbing = false
            if let view = collectionView as? TrackView, view.targetIndex == indexPath.item {
                view.position(animated: !UIAccessibility.isReduceMotionEnabled)
            }
            selectThumbnail(at: indexPath, in: collectionView)
        }

        private func selectThumbnail(at path: IndexPath, in view: UICollectionView) {
            guard parent.catalog.ids.indices.contains(path.item), parent.catalog.ids[path.item] != parent.selection else { return }
            if let cell = view.cellForItem(at: path) as? PhotoStripCell,
               let image = cell.displayedImage, cell.photoID == parent.catalog.ids[path.item] {
                parent.onThumbnailTap?(parent.catalog.ids[path.item], cell.revision, image)
            }
            select(path)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            if parent.style == .pages, parent.motion.scrubbing {
                if let strip = parent.motion.filmstrip {
                    strip.setContentOffset(strip.contentOffset, animated: false)
                }
            }
            parent.motion.scrubbing = parent.style != .pages
            if let layout = (scrollView as? UICollectionView)?.collectionViewLayout as? PhotoFilmstripLayout {
                let generator = UISelectionFeedbackGenerator()
                feedback = generator
                lastFeedbackIndex = Int(layout.index(at: scrollView.contentOffset.x).rounded())
                lastFeedbackTime = 0
                lastPosterTime = 0
                generator.prepare()
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let view = scrollView as? TrackView, !view.needsPosition else { return }
            if let strip = view.collectionViewLayout as? PhotoFilmstripLayout {
                guard parent.motion.scrubbing, view.isDragging || view.isDecelerating else { return }
                let index = Int(strip.index(at: view.contentOffset.x).rounded())
                let now = CACurrentMediaTime()
                if view.isDragging, lastFeedbackIndex != index {
                    lastFeedbackIndex = index
                    if now - lastFeedbackTime >= 0.08 {
                        feedback?.selectionChanged()
                        feedback?.prepare()
                        lastFeedbackTime = now
                    }
                }
                // Keep the photo under the finger current, even if the finger pauses.
                // During deceleration the strip moves natively between poster updates.
                guard parent.catalog.ids.indices.contains(index),
                      parent.catalog.ids[index] != parent.selection,
                      view.isDragging || now - lastPosterTime >= 1.0 / 30.0 else { return }
                lastPosterTime = now
                selectThumbnail(at: IndexPath(item: index, section: 0), in: view)
            } else if view.isDragging || view.isDecelerating, let pages = view.collectionViewLayout as? PhotoPageLayout {
                parent.motion.followPage(pages.index(at: view.contentOffset.x))
            }
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                      targetContentOffset target: UnsafeMutablePointer<CGPoint>) {
            guard let view = scrollView as? TrackView, let strip = view.collectionViewLayout as? PhotoFilmstripLayout else { return }
            target.pointee.x = strip.offset(for: strip.index(at: target.pointee.x).rounded())
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScroll(in: scrollView) }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { commitPage(in: scrollView) }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishScroll(in: scrollView) }
        }

        private func finishScroll(in scrollView: UIScrollView) {
            if let view = scrollView as? TrackView, let layout = view.collectionViewLayout as? PhotoFilmstripLayout {
                guard parent.motion.scrubbing else { return }
                let index = layout.index(at: view.contentOffset.x).rounded()
                selectThumbnail(at: IndexPath(item: Int(index), section: 0), in: view)
                view.setContentOffset(CGPoint(x: layout.offset(for: index), y: 0), animated: false)
                endScrubFeedback()
                parent.motion.scrubbing = false
            } else {
                commitPage(in: scrollView)
            }
        }

        private func endScrubFeedback() {
            feedback = nil
            lastFeedbackIndex = nil
        }

        private func commitPage(in scrollView: UIScrollView) {
            guard parent.editingID == nil, parent.style == .pages, let view = scrollView as? TrackView,
                  let path = view.indexPathForItem(at: CGPoint(x: view.bounds.midX, y: view.bounds.midY)) else { return }
            select(path)
        }

        private func select(_ path: IndexPath) {
            guard parent.catalog.ids.indices.contains(path.item) else { return }
            let id = parent.catalog.ids[path.item]
            if parent.selection != id { parent.selection = id }
        }
    }
}

/// Full-width, equal-sized pages need only the visible frames, even when the
/// first selected photo sits thousands of items from the start of the library.
final class PhotoPageLayout: UICollectionViewLayout {
    private var count: Int { collectionView?.numberOfItems(inSection: 0) ?? 0 }
    private var size: CGSize { collectionView?.bounds.size ?? .zero }
    private var reversed: Bool { collectionView?.effectiveUserInterfaceLayoutDirection == .rightToLeft }

    override var collectionViewContentSize: CGSize {
        CGSize(width: CGFloat(count) * size.width, height: size.height)
    }

    func offset(for item: Int) -> CGFloat {
        CGFloat(reversed ? count - 1 - item : item) * size.width
    }

    func index(at offset: CGFloat) -> CGFloat {
        guard size.width > 0 else { return 0 }
        let position = offset / size.width
        return reversed ? CGFloat(count - 1) - position : position
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        size != newBounds.size
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard size.width > 0, count > 0, !rect.isEmpty else { return [] }
        let first = Int(min(CGFloat(count), max(0, floor(rect.minX / size.width))))
        let end = Int(min(CGFloat(count), max(0, ceil(rect.maxX / size.width))))
        guard first < end else { return [] }
        return (first..<end).compactMap { slot in
            layoutAttributesForItem(at: IndexPath(item: reversed ? count - 1 - slot : slot, section: 0))
        }
    }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard path.section == 0, path.item < count else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = CGRect(origin: CGPoint(x: offset(for: path.item), y: 0), size: size)
        return attributes
    }
}

/// Keep the hosted viewport independent of system bar insets and UICollectionView's cell layout.
/// Only this inner surface moves with the finger.
final class PhotoPageCell: UICollectionViewCell {
    struct Page: View {
        let image: PagerImage
        let id: UUID
        let revision: Int

        var body: some View { image.id(revision).id(id) }
    }

    let surface = UIView()
    private var host: UIHostingController<Page?>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(surface)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.bounds = CGRect(origin: .zero, size: contentView.bounds.size)
        surface.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    func display(_ image: PagerImage, id: UUID, revision: Int) {
        let page = Page(image: image, id: id, revision: revision)
        if let host { host.rootView = page; return }
        let controller = UIHostingController<Page?>(rootView: page)
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        host = controller
        attachHost()
        controller.view.frame = surface.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.addSubview(controller.view)
        if let parent = controller.parent { controller.didMove(toParent: parent) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, let host, host.parent != nil {
            host.willMove(toParent: nil)
            host.removeFromParent()
        } else if window != nil, let host, host.parent == nil {
            attachHost()
            if let parent = host.parent { host.didMove(toParent: parent) }
        }
    }

    private func attachHost() {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let parent = next as? UIViewController {
                if let host { parent.addChild(host) }
                return
            }
            responder = next
        }
    }

    func endDisplay() {
        contentView.layer.removeAnimation(forKey: "opacity")
        host?.rootView = nil
        surface.transform = .identity
    }
}
