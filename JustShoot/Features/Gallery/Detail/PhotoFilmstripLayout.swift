import UIKit

/// The scroll offset is measured on an evenly spaced strip. The expanded frame
/// and the breathing room beside it are purely visual, so they never move the
/// selection threshold or change the finger's position during a drag.
final class PhotoFilmstripLayout: UICollectionViewLayout {
    var thumbnailHeight: CGFloat = 30
    private var pitch: CGFloat { thumbnailHeight * 2 / 3 + 3 }
    private var count: Int { collectionView?.numberOfItems(inSection: 0) ?? 0 }
    private var reversed: Bool { collectionView?.effectiveUserInterfaceLayoutDirection == .rightToLeft }

    override var collectionViewContentSize: CGSize {
        guard let view = collectionView else { return .zero }
        return CGSize(width: view.bounds.width + CGFloat(max(0, count - 1)) * pitch, height: view.bounds.height)
    }

    func offset(for index: CGFloat) -> CGFloat {
        let last = CGFloat(max(0, count - 1))
        let bounded = min(last, max(0, index))
        return (reversed ? last - bounded : bounded) * pitch
    }

    func index(at offset: CGFloat) -> CGFloat {
        let last = CGFloat(max(0, count - 1))
        let position = min(last, max(0, offset / pitch))
        return reversed ? last - position : position
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let view = collectionView, count > 0 else { return [] }
        let first = index(at: rect.minX - view.bounds.width / 2)
        let last = index(at: rect.maxX - view.bounds.width / 2)
        let lower = max(0, Int(floor(min(first, last))) - 2)
        let upper = min(count - 1, Int(ceil(max(first, last))) + 2)
        return (lower...upper).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let view = collectionView, indexPath.item < count else { return nil }
        let normal = pitch - 3
        let center = offset(for: CGFloat(indexPath.item))
        let focus = offset(for: index(at: view.contentOffset.x))
        let distance = min(1, max(-1, (center - focus) / pitch))
        let width = normal + (thumbnailHeight - normal) * (1 - abs(distance))
        let gap = (thumbnailHeight - normal) / 2 + 8
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.size = CGSize(width: width, height: thumbnailHeight)
        attributes.center = CGPoint(x: view.bounds.width / 2 + center + gap * distance, y: view.bounds.height / 2)
        return attributes
    }
}

/// Finger-driven page offsets stay in UIKit. SwiftUI only receives photo identity
/// changes and the beginning/end of a scrub, never fractional page positions.
@MainActor @Observable final class PhotoBrowserMotion {
    @ObservationIgnored weak var filmstrip: UICollectionView?
    var scrubbing = false

    func followPage(_ index: CGFloat) {
        guard !scrubbing, let filmstrip, let layout = filmstrip.collectionViewLayout as? PhotoFilmstripLayout else { return }
        filmstrip.setContentOffset(CGPoint(x: layout.offset(for: index), y: 0), animated: false)
    }
}
