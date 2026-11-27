import SwiftUI
import UIKit

/// Resolve a fresh cell by photo identity for both directions of the transition.
/// Never retain a reusable cell or use an index captured before a deletion/reorder.
@MainActor
final class PhotoGridTransitionSource {
    weak var collectionView: UICollectionView?
    weak var canvas: PhotoTransitionCanvas?
    var currentPhotoID: UUID?
    private var originalInset: UIEdgeInsets?

    // Older navigation containers adjust the grid's scroll inset while the covering
    // view appears. Preserve the visible tile's window coordinates for the match.
    func holdLegacyInsets() {
        guard #unavailable(iOS 26), let collectionView, originalInset == nil else { return }
        let offset = collectionView.contentOffset
        let adjusted = collectionView.adjustedContentInset
        originalInset = collectionView.contentInset
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.contentInset = adjusted
        collectionView.contentOffset = offset
    }

    func releaseLegacyInsets() {
        guard let originalInset, let collectionView else { return }
        self.originalInset = nil
        collectionView.contentInset = originalInset
        collectionView.contentInsetAdjustmentBehavior = .automatic
    }

    func cell(for id: UUID) -> PhotoCell? {
        guard let collectionView,
              let dataSource = collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>,
              let indexPath = dataSource.indexPath(for: id),
              let cell = collectionView.cellForItem(at: indexPath) as? PhotoCell,
              cell.photoID == id, cell.frame.intersects(collectionView.bounds) else { return nil }
        return cell
    }

    private weak var concealedCell: PhotoCell?

    func conceal(_ cell: PhotoCell) {
        restoreThumbnail()
        concealedCell = cell
        cell.setTransitionCovered(true)
    }

    func restoreThumbnail() {
        concealedCell?.setTransitionCovered(false)
        concealedCell = nil
    }

    func revealCurrentPhotoIfNeeded() {
        guard let currentPhotoID, let collectionView,
              let dataSource = collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>,
              let indexPath = dataSource.indexPath(for: currentPhotoID) else { return }
        collectionView.layoutIfNeeded()
        let viewport = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        guard !viewport.isEmpty,
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        if !frame.intersects(viewport) {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        cell(for: currentPhotoID)?.seedCachedTransitionImage()
    }
}

/// A gallery selection lives in the same navigation stack as its grid. The moving
/// image is clipped to the cell at one end and shows its full aspect ratio at the other.
@MainActor @Observable
final class GalleryPhotoExpansion: Identifiable {
    enum Phase { case opening, viewing, closing }

    struct Match {
        let image: UIImage
        let tile: CGRect
        var detail: CGRect?
    }

    let startID: UUID
    let catalog: PhotoGalleryCatalog
    let source: PhotoGridTransitionSource
    let initialImage: UIImage?
    private(set) var phase = Phase.opening
    private(set) var expanded = false
    private(set) var match: Match?
    private(set) var showsGridDuringReturn = false

    init(photo: Photo, catalog: PhotoGalleryCatalog, source: PhotoGridTransitionSource) {
        self.startID = photo.id
        self.catalog = catalog
        self.source = source
        source.currentPhotoID = photo.id
        source.holdLegacyInsets()
        let cell = source.cell(for: photo.id)
        initialImage = cell?.transitionImage
        if let cell, let image = initialImage, let window = cell.window {
            match = Match(image: image, tile: cell.convert(cell.bounds, to: window))
            source.conceal(cell)
        }
    }

    func open(reduceMotion: Bool, present: @escaping () -> Void = {}) {
        guard phase == .opening, !expanded else { return }
        if !reduceMotion, let match, let canvas = source.canvas, canvas.move(match, opening: true, completion: { [weak self] in
            guard let self, self.phase == .opening else { return }
            self.finishOpening()
        }) {
            canvas.afterOpeningCommit {
                present()
                DispatchQueue.main.async {
                    guard self.phase == .opening else { return }
                    withAnimation(.easeInOut(duration: PhotoTransitionCanvas.duration)) { self.expanded = true }
                }
            }
        } else {
            present()
            expanded = true
            finishOpening()
        }
    }

    private func finishOpening() {
        expanded = true
        phase = .viewing
        match = nil
        source.restoreThumbnail()
    }

    func prepareReturn(to id: UUID?) {
        let offset = source.collectionView?.contentOffset
        source.currentPhotoID = id
        source.revealCurrentPhotoIfNeeded()
        // Retained visible cells already supply the backdrop. Resume loading only if
        // paging actually moved the grid to another part of the library.
        if offset != source.collectionView?.contentOffset { showsGridDuringReturn = true }
        if let id, let cell = source.cell(for: id) { source.conceal(cell) }
    }

    func cancelReturn() {
        guard phase == .viewing else { return }
        showsGridDuringReturn = false
        source.restoreThumbnail()
    }

    func close(photoID: UUID?, viewport: ZoomingScrollView?, reduceMotion: Bool, completion: @escaping () -> Void) {
        guard phase != .closing else { return }
        prepareReturn(to: photoID)
        if reduceMotion || photoID == nil {
            match = nil
        } else if phase == .viewing {
            match = nil
            if let photoID, let cell = source.cell(for: photoID), let window = cell.window,
               let image = (viewport?.photoID == photoID ? viewport?.transitionImage : nil) ?? cell.transitionImage {
                cell.seedZoomThumbnail(image)
                let detail = viewport.flatMap { view in
                    view.window === window && view.photoID == photoID
                        ? view.contentView.convert(view.contentView.bounds, to: window) : nil
                }
                match = Match(image: image, tile: cell.convert(cell.bounds, to: window), detail: detail)
            }
        }
        if match == nil { source.restoreThumbnail() }
        phase = .closing
        let finish = {
            self.source.restoreThumbnail()
            self.source.currentPhotoID = nil
            completion()
        }
        if let match, source.canvas?.move(match, opening: false, completion: finish) == true {
            withAnimation(.easeInOut(duration: PhotoTransitionCanvas.duration)) { expanded = false }
        } else {
            source.canvas?.clear()
            withAnimation(.easeOut(duration: 0.16), completionCriteria: .logicallyComplete) {
                expanded = false
            } completion: { finish() }
        }
    }
}

/// Keep one transparent surface above the grid and viewer. A tap can start moving the
/// existing thumbnail immediately, before SwiftUI lays out the detail controls.
struct GalleryTransitionLayer: UIViewRepresentable {
    let source: PhotoGridTransitionSource

    func makeUIView(context: Context) -> PhotoTransitionCanvas {
        let view = PhotoTransitionCanvas()
        source.canvas = view
        return view
    }

    func updateUIView(_ view: PhotoTransitionCanvas, context: Context) {}
}

final class PhotoTransitionCanvas: UIView {
    static let duration = 0.34
    private let crop = UIView()
    private let imageView = UIImageView()
    private var animator: UIViewPropertyAnimator?
    private var cancelCommitObservation: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        crop.clipsToBounds = true
        crop.layer.cornerCurve = .continuous
        crop.accessibilityIdentifier = "gallery.movingPhoto"
        crop.isHidden = true
        addSubview(crop)
        crop.addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Commit the thumbnail to the render server before building the viewer and its toolbars.
    func afterOpeningCommit(_ action: @escaping () -> Void) {
        guard #available(iOS 18.0, *), let scene = window?.windowScene else {
            action()
            return
        }
        let link = UIUpdateLink(windowScene: scene)
        cancelCommitObservation = { link.isEnabled = false }
        link.addAction(to: .afterCATransactionCommit) { [weak self] link, _ in
            link.isEnabled = false
            self?.cancelCommitObservation = nil
            action()
        }
        link.requiresContinuousUpdates = true
        link.isEnabled = true
    }

    func move(_ match: GalleryPhotoExpansion.Match, opening: Bool, completion: @escaping () -> Void) -> Bool {
        guard let window, !bounds.isEmpty else { return false }
        let image = match.image.size
        guard image.width > 0, image.height > 0 else { return false }
        let tile = convert(match.tile, from: window)
        let fit = min(bounds.width / image.width, bounds.height / image.height)
        let fitted = CGSize(width: image.width * fit, height: image.height * fit)
        let detail = match.detail.map { convert($0, from: window) } ?? CGRect(
            x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
        let fill = max(tile.width / image.width, tile.height / image.height)
        let cropped = CGSize(width: image.width * fill, height: image.height * fill)
        let radius = PhotoGridThumbnailView.cornerRadius(for: tile.width)

        // Reversing an unfinished opening starts at the actual on-screen crop.
        let interrupted = animator != nil && !opening && imageView.image === match.image
        let currentCrop = interrupted ? crop.layer.presentation() : nil
        let start = currentCrop?.frame ?? (opening ? tile : detail)
        let startRadius = currentCrop?.cornerRadius ?? (opening ? radius : 0)
        let startSize = (interrupted ? imageView.layer.presentation()?.bounds.size : nil) ?? (opening ? cropped : detail.size)
        clear()
        imageView.image = match.image
        crop.isHidden = false
        place(frame: start, imageSize: startSize, radius: startRadius)

        let animation = UIViewPropertyAnimator(duration: Self.duration, curve: .easeInOut) {
            self.place(frame: opening ? detail : tile, imageSize: opening ? detail.size : cropped,
                radius: opening ? 0 : radius)
        }
        animator = animation
        animation.addCompletion { [weak self] _ in
            self?.clear()
            completion()
        }
        animation.startAnimation()
        return true
    }

    private func place(frame: CGRect, imageSize: CGSize, radius: CGFloat) {
        crop.frame = frame
        crop.layer.cornerRadius = radius
        imageView.bounds = CGRect(origin: .zero, size: imageSize)
        imageView.center = CGPoint(x: frame.width / 2, y: frame.height / 2)
    }

    func clear() {
        if animator?.state == .active { animator?.stopAnimation(true) }
        animator = nil
        crop.isHidden = true
        imageView.image = nil
    }
}

/// The viewer covers the tab container, including its bars. Those bars keep the same
/// items, layout and selection while the photograph opens, tracks the finger and closes.
@MainActor @Observable
final class GalleryViewer {
    let source = PhotoGridTransitionSource()
    var selection: GalleryPhotoExpansion?
}

extension View {
    func galleryViewerHost() -> some View { modifier(GalleryViewerHost()) }
}

private struct GalleryViewerHost: ViewModifier {
    @State private var viewer = GalleryViewer()

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(viewer.selection == nil)
            .accessibilityHidden(viewer.selection != nil)
            .overlay {
                if let detail = viewer.selection {
                    PhotoDetailView(photoID: detail.startID, catalog: detail.catalog, initialImage: detail.initialImage,
                        galleryExpansion: detail, onSelectionChanged: { viewer.source.currentPhotoID = $0 },
                        onClose: { viewer.selection = nil })
                        .id(detail.id)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                }
            }
            .overlay {
                GalleryTransitionLayer(source: viewer.source)
                    .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
            }
            .environment(viewer)
    }
}
