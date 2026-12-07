import UIKit

@MainActor
final class PhotoGridZoom: NSObject, UIGestureRecognizerDelegate {
    private struct Pose {
        let side: CGFloat
        var anchor: SquareGridLayout.Anchor
    }

    private struct Pinch {
        let startSide: CGFloat
        let startScale: CGFloat
        let fingerOffsetY: CGFloat
        let returnColumns: Int
    }

    private struct Settle {
        let from: Pose
        let to: Pose
        let target: PhotoGridGeometry
        let motion: Motion
        var start: CFTimeInterval?

        var tapTarget: PhotoGridGeometry? {
            motion == .tap && to.side > from.side ? target : nil
        }
    }

    private enum Motion {
        case pinchRelease
        case tap

        var duration: CFTimeInterval {
            switch self {
            case .pinchRelease: 0.26
            case .tap: 0.38
            }
        }
    }

    private weak var collectionView: UICollectionView?
    private weak var layout: SquareGridLayout?
    private lazy var recognizer = UIPinchGestureRecognizer(target: self, action: #selector(pinchChanged))
    private var pinch: Pinch?
    private var pose: Pose?
    private var settle: Settle?
    private var displayLink: CADisplayLink?
    private var overlay: PhotoGridZoomOverlay?
    private var settledBackdrop: UIView?
    private var settledBackdropTask: Task<Void, Never>?
    private var leadingSlots: [Int: Int] = [:]
    private var feedbackGenerator: UISelectionFeedbackGenerator?
    private var lastDetentColumns: Int?

    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    var onChooseColumns: ((Int) -> Void)?
    var photoAt: ((Int) -> PhotoGridZoomOverlay.PhotoContent?)?
    var fastLookup: (() -> PhotoGridZoomOverlay.FastLookup?)?
    var thumbnailPixels: (() -> Int)?
    var exportOverviewBands: (() -> (transfer: PhotoGridBandTransfer, backdrop: UIImage?)?)?
    var importOverviewBands: ((Int, PhotoGridBandTransfer?) -> Void)?
    var setOverviewCovered: ((Bool) -> Void)?
    var hasMissingOverviewThumbnails: (() -> Bool)?
    var isZooming: Bool { pinch != nil || settle != nil }
    var isPresentingOverlay: Bool { overlay != nil }
    var presentedSide: CGFloat? { pose?.side }

    func install(in cv: UICollectionView, layout: SquareGridLayout) {
        collectionView = cv
        self.layout = layout
        recognizer.delegate = self
        cv.addGestureRecognizer(recognizer)
    }

    func setActive(_ active: Bool) {
        if !active { completeImmediately() }
        recognizer.isEnabled = active
    }

    func uninstall() {
        stopSettle()
        endPinch()
        removeOverlay()
        removeSettledBackdrop()
        pose = nil
        collectionView?.removeGestureRecognizer(recognizer)
    }

    func syncPreferredColumns(_ columns: Int) {
        guard !isZooming, let cv = collectionView, let layout, layout.columns != columns else { return }
        removeSettledBackdrop()
        let anchor = layout.anchor(at: CGPoint(x: cv.bounds.width / 2, y: cv.bounds.height / 2))
        layout.update(columns: columns, around: anchor)
        onEnd?()
    }

    func adjust(in cell: UICollectionViewCell, by delta: Int) -> Bool {
        guard let cv = collectionView, let indexPath = cv.indexPath(for: cell) else { return false }
        return adjust(around: indexPath, by: delta)
    }

    func adjust(around indexPath: IndexPath, by delta: Int) -> Bool {
        guard let layout else { return false }
        let stops = SquareGridLayout.zoomStops
        let columns = delta > 0 ? stops.first { $0 > layout.columns } : stops.last { $0 < layout.columns }
        guard let columns else { return false }
        return zoom(to: columns, around: indexPath)
    }

    func zoom(to columns: Int, around cell: UICollectionViewCell) -> Bool {
        guard let cv = collectionView, let indexPath = cv.indexPath(for: cell) else { return false }
        return zoom(to: columns, around: indexPath)
    }

    func zoom(to columns: Int, around indexPath: IndexPath) -> Bool {
        guard !isZooming, let cv = collectionView, let layout, columns != layout.columns,
              SquareGridLayout.zoomStops.contains(columns),
              let frame = layout.layoutAttributesForItem(at: indexPath)?.frame else { return false }
        let visible = frame.intersection(cv.bounds)
        guard !visible.isEmpty else { return false }
        let anchor = SquareGridLayout.Anchor(indexPath: indexPath, tilePoint: CGPoint(
            x: (visible.midX - frame.minX) / frame.width, y: (visible.midY - frame.minY) / frame.height),
            viewportPoint: CGPoint(x: visible.midX - cv.bounds.minX, y: visible.midY - cv.bounds.minY))
        cv.setContentOffset(cv.contentOffset, animated: false)
        pose = Pose(side: layout.tileSide, anchor: anchor)
        leadingSlots = layout.zoomLeadingSlots(for: anchor)
        onBegin?()
        snap(to: columns, motion: .tap)
        onChooseColumns?(columns)
        return true
    }

    // Commit a legal layout before scrolling, resizing or applying a new catalog snapshot.
    func completeImmediately() {
        removeSettledBackdrop()
        guard let columns = settle?.target.columns ?? pinch?.returnColumns else { return }
        finish(columns: columns, around: pose?.anchor)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let cv = collectionView, let layout else { return false }
        return pose != nil || layout.anchor(at: viewportPoint(of: gestureRecognizer, in: cv)) != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer === collectionView?.panGestureRecognizer
    }

    @objc func pinchChanged(_ gesture: UIPinchGestureRecognizer) {
        guard let cv = collectionView, let layout else { return }
        switch gesture.state {
        case .began:
            let point = viewportPoint(of: gesture, in: cv)
            // An interrupted animation already has a visible anchor and scale.
            if pose == nil, let anchor = layout.anchor(at: point) {
                pose = Pose(side: layout.tileSide, anchor: anchor)
                leadingSlots = layout.zoomLeadingSlots(for: anchor)
            }
            guard let pose else { return }
            let columns = settle?.target.columns ?? layout.columns
            stopSettle()
            pinch = Pinch(startSide: pose.side, startScale: max(0.001, gesture.scale),
                fingerOffsetY: pose.anchor.viewportPoint.y - point.y, returnColumns: columns)
            lastDetentColumns = columns
            let generator = UISelectionFeedbackGenerator()
            generator.prepare()
            feedbackGenerator = generator
            cv.panGestureRecognizer.isEnabled = false
            cv.setContentOffset(cv.contentOffset, animated: false)
            onBegin?()
            // Mount the overlay with the current resting arrangement (avoiding any blank frame
            // before the first `.changed`) and start rasterizing adjacent overview bands off-thread.
            let wasPresenting = overlay != nil
            let prepared = ensureOverlay(in: cv, layout: layout)
            if !wasPresenting {
                prepared.show(side: pose.side, anchor: pose.anchor, leadingSlots: leadingSlots)
            }
            prepared.prewarmAdjacentOverview(around: columns, anchor: pose.anchor, leadingSlots: leadingSlots)
        case .changed:
            guard let pinch, let pose, gesture.numberOfTouches == 2, gesture.scale.isFinite, gesture.scale > 0 else { return }
            var anchor = pose.anchor
            anchor.viewportPoint.y = viewportPoint(of: gesture, in: cv).y + pinch.fingerOffsetY
            let range = SquareGridLayout.columnRange
            let maxSide = layout.geometry(for: range.lowerBound).side
            let minSide = layout.geometry(for: range.upperBound).side
            let rawSide = pinch.startSide * gesture.scale / pinch.startScale
            let side = Self.rubberBandedSide(rawSide, minSide: minSide, maxSide: maxSide)
            let detent = targetColumns(for: side, velocity: 0, in: layout)
            if detent != lastDetentColumns {
                lastDetentColumns = detent
                feedbackGenerator?.selectionChanged()
                feedbackGenerator?.prepare()
            }
            show(Pose(side: side, anchor: anchor))
        case .ended, .cancelled, .failed:
            guard let pinch, let pose else { return }
            let ended = gesture.state == .ended
            let velocity = gesture.velocity.isFinite ? gesture.velocity : 0
            let columns = ended ? targetColumns(for: pose.side, velocity: velocity, in: layout) : pinch.returnColumns
            endPinch()
            snap(to: columns, motion: .pinchRelease)
            if ended { onChooseColumns?(columns) }
        default:
            break
        }
    }

    /// Exact 1:1 tracking inside `[minSide, maxSide]`, with smooth asymptotic resistance past either extreme.
    static func rubberBandedSide(_ rawSide: CGFloat, minSide: CGFloat, maxSide: CGFloat) -> CGFloat {
        guard rawSide.isFinite, rawSide > 0, minSide > 0, maxSide >= minSide else {
            return min(maxSide, max(minSide, rawSide))
        }
        if rawSide > maxSide {
            let excess = rawSide / maxSide - 1
            let damped = 1 + 0.18 * (1 - 1 / (1 + excess * 1.8))
            return maxSide * damped
        }
        if rawSide < minSide {
            let excess = minSide / rawSide - 1
            let damped = 1 + 0.16 * (1 - 1 / (1 + excess * 1.8))
            return minSide / damped
        }
        return rawSide
    }

    /// Log-space (perceptually symmetric) nearest stop with gentle velocity projection for flick pinches.
    private func targetColumns(for side: CGFloat, velocity: CGFloat, in layout: SquareGridLayout) -> Int {
        let clampedSide = max(0.01, side)
        let projectedSide: CGFloat
        if abs(velocity) >= 0.8 {
            let boost = min(0.35, max(-0.35, velocity * 0.08))
            projectedSide = clampedSide * exp(boost)
        } else {
            projectedSide = clampedSide
        }
        let targetLog = log(max(0.01, projectedSide))
        return SquareGridLayout.zoomStops.min {
            abs(log(max(0.01, layout.geometry(for: $0).side)) - targetLog)
                < abs(log(max(0.01, layout.geometry(for: $1).side)) - targetLog)
        } ?? layout.columns
    }

    private func viewportPoint(of gesture: UIGestureRecognizer, in cv: UICollectionView) -> CGPoint {
        let point = gesture.location(in: cv)
        return CGPoint(x: point.x - cv.bounds.minX, y: point.y - cv.bounds.minY)
    }

    @discardableResult
    private func ensureOverlay(in cv: UICollectionView, layout: SquareGridLayout) -> PhotoGridZoomOverlay {
        if let overlay { return overlay }
        var images: [Int: UIImage] = [:]
        var initialBands: [Int: PhotoGridBandTransfer] = [:]
        var initialBackdrop: UIImage?

        if layout.usesOverviewBands && SquareGridLayout.coversHeader(columns: layout.columns),
           let exported = exportOverviewBands?() {
            initialBands[layout.columns] = exported.transfer
            initialBackdrop = exported.backdrop
            setOverviewCovered?(true)
        } else {
            for case let cell as PhotoCell in cv.visibleCells {
                if let path = cv.indexPath(for: cell), let image = cell.transitionImage { images[path.item] = image }
                cell.setZoomCovered(true)
            }
        }

        let overlay = PhotoGridZoomOverlay(
            frame: cv.bounds,
            grid: layout.geometry,
            editing: cv.isEditing,
            insets: layout.insets(for: SquareGridLayout.largestBrowsingDensity),
            basePixels: thumbnailPixels?() ?? 256,
            baseImages: images,
            initialBands: initialBands,
            initialBackdrop: initialBackdrop,
            fastLookup: fastLookup?(),
            source: photoAt ?? { _ in nil }
        )
        removeSettledBackdrop()
        // The hidden cells leave room for the preview below UIKit's scroll edge effects.
        cv.insertSubview(overlay, at: 0)
        self.overlay = overlay
        return overlay
    }

    private func show(_ pose: Pose, tapTarget: PhotoGridGeometry? = nil, time: CGFloat = 0) {
        guard let cv = collectionView, let layout else { return }
        self.pose = pose
        let overlay = ensureOverlay(in: cv, layout: layout)
        if let tapTarget {
            overlay.showTap(side: pose.side, anchor: pose.anchor, target: tapTarget, time: time)
        } else {
            overlay.show(side: pose.side, anchor: pose.anchor, leadingSlots: leadingSlots)
        }
    }

    private func endPinch() {
        guard pinch != nil else { return }
        pinch = nil
        feedbackGenerator = nil
        lastDetentColumns = nil
        collectionView?.panGestureRecognizer.isEnabled = true
    }

    private func snap(to columns: Int, motion: Motion) {
        guard let layout, let pose else { return }
        var aligned = pose.anchor
        aligned.viewportPoint.y = layout.alignedViewportY(for: pose.anchor, columns: columns,
            leadingSlots: leadingSlots[columns, default: 0])
        let geometry = layout.geometry(for: columns, leadingSlots: leadingSlots[columns, default: 0])
        if motion == .tap, let cv = collectionView {
            aligned.viewportPoint.x = aligned.point(in: geometry.frame(for: aligned.indexPath.item)).x - cv.bounds.minX
        }
        let target = Pose(side: geometry.side, anchor: aligned)
        if target.side == pose.side && aligned.viewportPoint.y == pose.anchor.viewportPoint.y {
            finish(columns: columns, around: aligned, animatedHandoff: true)
            return
        }
        let animation = Settle(from: pose, to: target, target: geometry, motion: motion, start: nil)
        settle = animation
        // Begin a tap with the same grid that is already on screen. Preparing
        // its overlay before starting the clock keeps the first zoom frames visible.
        if motion == .tap { show(pose, tapTarget: animation.tapTarget) }
        let link = CADisplayLink(target: self, selector: #selector(advanceSettle))
        if let screen = collectionView?.window?.windowScene?.screen {
            let rate = Float(screen.maximumFramesPerSecond)
            link.preferredFrameRateRange = .init(minimum: min(60, rate), maximum: rate, preferred: rate)
        }
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceSettle(_ link: CADisplayLink) {
        guard var settle, collectionView != nil else {
            stopSettle()
            return
        }
        guard let start = settle.start else {
            settle.start = link.targetTimestamp
            self.settle = settle
            return
        }
        let time = CGFloat(min(1, max(0, (link.targetTimestamp - start) / settle.motion.duration)))
        if time == 1 {
            finish(columns: settle.target.columns, around: settle.to.anchor, animatedHandoff: true)
            return
        }
        let progress: CGFloat
        switch settle.motion {
        case .pinchRelease:
            let remaining = 1 - time
            progress = 1 - remaining * remaining * remaining
        case .tap:
            progress = PhotoGridZoomTiming.tapMovement(at: time)
        }
        // Exponential scale interpolation feels perceptually uniform across wide ratios (e.g. 5 ↔ 15).
        let side = settle.from.side * pow(settle.to.side / settle.from.side, progress)
        let from = settle.from.anchor.viewportPoint.y
        let to = settle.to.anchor.viewportPoint.y
        var anchor = settle.from.anchor
        anchor.viewportPoint.y = from + (to - from) * progress
        if settle.tapTarget != nil {
            anchor.viewportPoint.x += (settle.to.anchor.viewportPoint.x - anchor.viewportPoint.x) * progress
        }
        show(Pose(side: side, anchor: anchor), tapTarget: settle.tapTarget, time: time)
    }

    private func finish(columns: Int, around anchor: SquareGridLayout.Anchor?, animatedHandoff: Bool = false) {
        endPinch()
        stopSettle()
        UIView.performWithoutAnimation {
            let transfer = overlay?.exportBandTransfer(for: columns)
            layout?.update(columns: columns, leadingSlots: leadingSlots[columns, default: 0], around: anchor)
            importOverviewBands?(columns, transfer)
            removeOverlay(keepingBackdrop: animatedHandoff)
        }
        pose = nil
        leadingSlots.removeAll()
        onEnd?()
    }

    private func removeOverlay(keepingBackdrop: Bool = false) {
        guard let overlay else { return }
        if let cv = collectionView {
            let usesBands = (layout?.usesOverviewBands ?? false)
                && layout.map { SquareGridLayout.coversHeader(columns: $0.columns) } == true
            if usesBands {
                setOverviewCovered?(false)
            } else {
                setOverviewCovered?(false)
                for case let cell as PhotoCell in cv.visibleCells {
                    if let path = cv.indexPath(for: cell) { cell.seedZoomThumbnail(overlay.thumbnail(at: path.item)) }
                    cell.setZoomCovered(false)
                }
            }
            let missing = usesBands ? (hasMissingOverviewThumbnails?() ?? false) : Self.hasMissingThumbnails(in: cv)
            if keepingBackdrop, missing, let layout,
               let backdrop = overlay.detachBackdrop(in: cv.bounds, geometry: layout.geometry,
                                                     insets: cv.adjustedContentInset) {
                keepSettledBackdrop(backdrop, in: cv)
            }
        }
        overlay.cancelRequests()
        overlay.removeFromSuperview()
        self.overlay = nil
    }

    private static func hasMissingThumbnails(in cv: UICollectionView) -> Bool {
        cv.visibleCells.contains { cell in
            guard let cell = cell as? PhotoCell else { return false }
            return cell.frame.intersects(cv.bounds) && cell.transitionImage == nil
        }
    }

    private func keepSettledBackdrop(_ backdrop: UIView, in cv: UICollectionView) {
        backdrop.isUserInteractionEnabled = false
        backdrop.accessibilityElementsHidden = true
        cv.insertSubview(backdrop, at: 0)
        settledBackdrop = backdrop
        settledBackdropTask = Task { @MainActor [weak self, weak cv, weak backdrop] in
            let deadline = ContinuousClock.now + .milliseconds(450)
            while let self, let cv, ContinuousClock.now < deadline {
                let usesBands = (layout?.usesOverviewBands ?? false)
                    && layout.map { SquareGridLayout.coversHeader(columns: $0.columns) } == true
                let missing = usesBands ? (hasMissingOverviewThumbnails?() ?? false) : Self.hasMissingThumbnails(in: cv)
                if !missing { break }
                guard (try? await Task.sleep(for: .milliseconds(40))) != nil else { return }
            }
            guard let self, let backdrop, settledBackdrop === backdrop else { return }
            settledBackdropTask = nil
            UIView.animate(withDuration: 0.12) { backdrop.alpha = 0 } completion: { _ in
                backdrop.removeFromSuperview()
                if self.settledBackdrop === backdrop { self.settledBackdrop = nil }
            }
        }
    }

    private func removeSettledBackdrop() {
        settledBackdropTask?.cancel()
        settledBackdropTask = nil
        settledBackdrop?.removeFromSuperview()
        settledBackdrop = nil
    }

    private func stopSettle() {
        displayLink?.invalidate()
        displayLink = nil
        settle = nil
    }
}
