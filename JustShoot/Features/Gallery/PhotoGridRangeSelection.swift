import UIKit

/// In selection mode a horizontal drag extends a contiguous range. Reversing
/// the gesture restores the selection each photo had when the finger went down.
@MainActor final class PhotoGridRangeSelection: NSObject, UIGestureRecognizerDelegate {
    private weak var grid: UICollectionView?
    private let pan = UIPanGestureRecognizer()
    private var anchor: Int?
    private var last: Int?
    private var link: CADisplayLink?
    private var original: Set<UUID> = []
    private var selects = true
    var ids: [UUID] = []
    var selection: (() -> Set<UUID>)?
    var onChange: ((Set<UUID>) -> Void)?

    func install(in grid: UICollectionView) {
        self.grid = grid
        pan.maximumNumberOfTouches = 1
        pan.isEnabled = false
        pan.delegate = self
        pan.addTarget(self, action: #selector(handlePan))
        grid.addGestureRecognizer(pan)
        grid.panGestureRecognizer.require(toFail: pan)
    }

    func setEnabled(_ enabled: Bool) {
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
        if !enabled { finish() }
    }

    func finish() {
        link?.invalidate()
        link = nil
        anchor = nil
        last = nil
        original = []
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let grid, grid.isEditing else { return false }
        let velocity = pan.velocity(in: grid)
        return abs(velocity.x) > abs(velocity.y) && grid.indexPathForItem(at: startPoint(in: grid)) != nil
    }

    private func startPoint(in grid: UICollectionView) -> CGPoint {
        let point = pan.location(in: grid)
        let translation = pan.translation(in: grid)
        return CGPoint(x: point.x - translation.x, y: point.y - translation.y)
    }

    @objc private func handlePan() {
        guard let grid else { return }
        switch pan.state {
        case .began:
            guard let index = grid.indexPathForItem(at: startPoint(in: grid))?.item, ids.indices.contains(index) else { return }
            anchor = index
            original = selection?() ?? []
            selects = !original.contains(ids[index])
            update(to: index)
            updateAtTouch(in: grid)
        case .changed:
            updateAtTouch(in: grid)
        case .ended:
            updateAtTouch(in: grid)
            finish()
        case .cancelled, .failed: finish()
        default: break
        }
    }

    private func update(to index: Int) {
        guard let anchor, last != index, ids.indices.contains(index) else { return }
        var selected = selection?() ?? []
        let range = min(anchor, index)...max(anchor, index)
        let previous = last.map { min(anchor, $0)...max(anchor, $0) }
        for i in min(last ?? anchor, index)...max(last ?? anchor, index) {
            if previous?.contains(i) == range.contains(i) { continue }
            let id = ids[i]
            if range.contains(i) ? selects : original.contains(id) { selected.insert(id) }
            else { selected.remove(id) }
        }
        last = index
        onChange?(selected)
    }

    private func updateAtTouch(in grid: UICollectionView) {
        guard anchor != nil else { return }
        let point = pan.location(in: grid)
        let visible = grid.bounds.inset(by: grid.adjustedContentInset)
        let clamped = CGPoint(x: min(visible.maxX - 1, max(visible.minX, point.x)),
                              y: min(visible.maxY - 1, max(visible.minY, point.y)))
        if let index = grid.indexPathForItem(at: clamped)?.item { update(to: index) }
        let edge: CGFloat = 44
        if point.y > visible.minY + edge && point.y < visible.maxY - edge {
            link?.invalidate()
            link = nil
        } else if link == nil {
            let display = CADisplayLink(target: self, selector: #selector(scrollEdge(_:)))
            link = display
            display.add(to: .main, forMode: .common)
        }
    }

    @objc private func scrollEdge(_ display: CADisplayLink) {
        guard let grid, anchor != nil else { finish(); return }
        let visible = grid.bounds.inset(by: grid.adjustedContentInset)
        let y = pan.location(in: grid).y
        let distance = min(0, y - visible.minY - 44) + max(0, y - visible.maxY + 44)
        let top = -grid.adjustedContentInset.top
        let bottom = max(top, grid.contentSize.height + grid.adjustedContentInset.bottom - grid.bounds.height)
        let dy = max(-1, min(1, distance / 44)) * 600 * (display.targetTimestamp - display.timestamp)
        let next = min(bottom, max(top, grid.contentOffset.y + dy))
        if next != grid.contentOffset.y {
            grid.contentOffset.y = next
            updateAtTouch(in: grid)
        }
    }
}
