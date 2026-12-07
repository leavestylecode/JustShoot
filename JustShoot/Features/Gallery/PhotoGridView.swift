import SwiftUI
import UIKit

struct PhotoGridItemRevision: Equatable {
    let assetID: String?
    let isLive: Bool
    var editRevision: Int = 0

    static func changedIDs(from previous: [UUID: Self], to current: [UUID: Self]) -> [UUID] {
        current.keys.filter { previous[$0] != nil && previous[$0] != current[$0] }
    }
}

struct PhotoGridView: UIViewRepresentable {
    static let thumbnailSizes = [48, 96, 160, 256, 320, 384, 512, 768, 1024, 1536, 2048]

    static func thumbnailPixels(for side: CGFloat, displayScale: CGFloat) -> Int {
        let pixels = side * (displayScale > 0 ? displayScale : 2)
        // Keep cache keys stable across minor size and orientation changes.
        return thumbnailSizes.first { CGFloat($0) >= pixels } ?? 2048
    }

    let catalog: PhotoGalleryCatalog
    var defaultColumns = 3
    @Binding var zoomColumns: Int
    @Binding var isSelecting: Bool
    @Binding var selectedPhotos: Set<UUID>
    let onOpen: (Photo) -> Void
    var isActive = true
    var isBackgrounded = false
    var transitionSource: PhotoGridTransitionSource?

    private var loadsThumbnails: Bool { isActive && !isBackgrounded }

    private var preferredColumns: Int {
        SquareGridLayout.nearestStop(to: zoomColumns > 0 ? zoomColumns : defaultColumns)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = SquareGridLayout(columns: preferredColumns)
        let cv = PhotoGridCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.accessibilityIdentifier = "gallery.grid"
        cv.backgroundColor = .clear
        cv.showsVerticalScrollIndicator = false
        cv.showsHorizontalScrollIndicator = false
        cv.alwaysBounceVertical = true
        cv.allowsSelection = true
        cv.allowsSelectionDuringEditing = true
        cv.allowsMultipleSelectionDuringEditing = true
        cv.delegate = context.coordinator
        cv.prefetchDataSource = context.coordinator
        cv.contentInsetAdjustmentBehavior = .automatic
        cv.contentInset.bottom = SquareGridLayout.bottomPadding
        if #available(iOS 26.0, *) {
            cv.topEdgeEffect.style = .soft
            cv.bottomEdgeEffect.style = .soft
        }
        transitionSource?.collectionView = cv
        cv.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        context.coordinator.installZoom(in: cv, layout: layout)
        context.coordinator.makeDataSource(for: cv)
        context.coordinator.apply(catalog, animating: false)
        return cv
    }

    func updateUIView(_ cv: UICollectionView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        transitionSource?.collectionView = cv
        coord.apply(catalog, animating: true)
        let covered = transitionSource?.currentPhotoID != nil
        if !covered { transitionSource?.releaseLegacyInsets() }
        cv.accessibilityElementsHidden = covered
        cv.isUserInteractionEnabled = !covered
        coord.setActive(loadsThumbnails, in: cv)
        coord.syncPreferredColumns(preferredColumns)
        // 同步编辑模式（isSelecting）→ 刷新可见 cell 的角标 + 选中暗化
        if cv.isEditing != isSelecting {
            coord.zoom.completeImmediately()
            cv.isEditing = isSelecting
            coord.refreshEditingVisual(cv)
        }
        // 同步选中集合（Select All / 退出清空等外部变更 → 驱动 cv 选中态）
        coord.rangeSelection.setEnabled(isSelecting && loadsThumbnails && !covered)
        coord.syncSelection(cv, to: selectedPhotos)
    }

    static func dismantleUIView(_ cv: UICollectionView, coordinator: Coordinator) {
        coordinator.finishPendingUpdates()
        coordinator.rangeSelection.setEnabled(false)
        coordinator.zoom.uninstall()
        coordinator.tearDownOverview(in: cv)
        coordinator.cancelPrefetches()
        for case let cell as PhotoCell in cv.visibleCells { cell.suspendLoading() }
        cv.prefetchDataSource = nil
        cv.delegate = nil
    }

    // MARK: - Coordinator
    final class Coordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching,
                             UIGestureRecognizerDelegate {
        var parent: PhotoGridView
        let zoom = PhotoGridZoom()
        let rangeSelection = PhotoGridRangeSelection()
        private weak var collectionView: UICollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>!
        private var catalog: PhotoGalleryCatalog?
        private var overviewTap: UITapGestureRecognizer?
        private var overviewCovered = false
        private var lastOverviewAccessibilityCount = -1
        private var memoryWarningObserver: (any NSObjectProtocol)?
        private var prefetches: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
        private enum PreheatBatch {
            case starting(Task<Void, Never>)
            case caching(AssetImageLoader.Preheat?)

            func stop() {
                switch self {
                case let .starting(task): task.cancel()
                case let .caching(preheat): preheat?.stop()
                }
            }
        }
        private var nearbyBatches: [Int: PreheatBatch] = [:]
        private var plannedBatches: Set<Int> = []
        private var preheatPixels: Int?
        private var landingY: CGFloat?
        private var isActive: Bool
        private var defersSharpThumbnails = false
        private var pendingColumns: Int?
        private var idleUpdate: Task<Void, Never>?
        private var overviewWarmup: Task<Void, Never>?
        private var lastWarmedSignature: (catalogID: ObjectIdentifier, range: Range<Int>)?

        init(_ parent: PhotoGridView) {
            self.parent = parent
            isActive = parent.loadsThumbnails
        }

        func installZoom(in cv: PhotoGridCollectionView, layout: SquareGridLayout) {
            collectionView = cv
            layout.usesOverviewBands = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleOverviewTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            cv.addGestureRecognizer(tap)
            overviewTap = tap

            if memoryWarningObserver == nil {
                memoryWarningObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
                ) { [weak cv] _ in
                    MainActor.assumeIsolated {
                        cv?.overviewCanvas.purgeOffscreenCache()
                    }
                }
            }

            rangeSelection.install(in: cv)
            rangeSelection.selection = { [weak self] in self?.parent.selectedPhotos ?? [] }
            rangeSelection.onChange = { [weak self] in self?.parent.selectedPhotos = $0 }
            zoom.install(in: cv, layout: layout)
            zoom.setActive(isActive)
            zoom.onBegin = { [weak self, weak cv] in
                self?.deferSharpThumbnails()
                // Keep PHCachingImageManager preheat warm across back-and-forth pinches.
                self?.cancelIndividualPrefetches()
                cv?.overviewCanvas.setFetchingEnabled(false, retainCachedBands: true)
            }
            zoom.onEnd = { [weak self, weak cv] in
                guard let self, let cv else { return }
                syncOverviewCanvas(in: cv)
                refreshThumbnailSizes(in: cv)
                updatePreheat(in: cv)
                scheduleIdleUpdate(in: cv)
            }
            zoom.onChooseColumns = { [weak self, weak cv] columns in
                guard let self, let cv else { return }
                pendingColumns = columns
                scheduleIdleUpdate(in: cv)
            }
            zoom.photoAt = { [weak self, weak cv] index in
                guard let self, let cv, let catalog, catalog.items.indices.contains(index),
                      let photo = catalog.items[index].photo else { return nil }
                return PhotoGridZoomOverlay.PhotoContent(photo: photo,
                    isSelected: cv.isEditing && parent.selectedPhotos.contains(catalog.ids[index]))
            }
            zoom.fastLookup = { [weak self, weak cv] in
                guard let self, let cv, let catalog else { return nil }
                let selected = cv.isEditing ? parent.selectedPhotos : []
                return PhotoGridZoomOverlay.FastLookup(
                    assetIDAt: { index in catalog.assetIDs.indices.contains(index) ? catalog.assetIDs[index] : nil },
                    photoIDAt: { index in catalog.ids.indices.contains(index) ? catalog.ids[index] : nil },
                    isSelectedAt: { index in
                        guard !selected.isEmpty, catalog.ids.indices.contains(index) else { return false }
                        return selected.contains(catalog.ids[index])
                    },
                    hasSelection: !selected.isEmpty
                )
            }
            zoom.thumbnailPixels = { [weak self, weak cv] in
                guard let self, let cv else { return 256 }
                return self.thumbnailPixels(for: cv)
            }
            zoom.exportOverviewBands = { [weak cv] in
                guard let cv, let transfer = cv.overviewCanvas.exportTransfer() else { return nil }
                return (transfer, cv.overviewCanvas.makeBackdropImage(in: cv.bounds))
            }
            zoom.importOverviewBands = { [weak self, weak cv] columns, transfer in
                guard let self, let cv else { return }
                if SquareGridLayout.coversHeader(columns: columns) {
                    syncOverviewCanvas(in: cv, transfer: transfer)
                } else {
                    cv.overviewCanvas.isHidden = true
                    cv.overviewCanvas.setFetchingEnabled(false, retainCachedBands: false)
                }
            }
            zoom.setOverviewCovered = { [weak self, weak cv] covered in
                guard let self, let cv else { return }
                overviewCovered = covered
                let rendersBands = (cv.collectionViewLayout as? SquareGridLayout)?.isRenderingOverviewBands == true
                cv.overviewCanvas.isHidden = covered || !rendersBands
            }
            zoom.hasMissingOverviewThumbnails = { [weak cv] in
                cv?.overviewCanvas.hasMissingVisibleThumbnails() ?? false
            }
            cv.onLayoutSubviews = { [weak self, weak cv] in
                guard let self, let cv else { return }
                syncOverviewCanvas(in: cv)
            }
            cv.onViewportWidthChange = { [weak self, weak cv] in
                guard let self, let cv else { return }
                if zoom.isZooming { zoom.completeImmediately() }
                else {
                    syncOverviewCanvas(in: cv)
                    refreshThumbnailSizes(in: cv)
                }
                updatePreheat(in: cv)
            }
        }

        func tearDownOverview(in cv: UICollectionView) {
            if let observer = memoryWarningObserver {
                NotificationCenter.default.removeObserver(observer)
                memoryWarningObserver = nil
            }
            if let tap = overviewTap {
                cv.removeGestureRecognizer(tap)
                overviewTap = nil
            }
            overviewWarmup?.cancel()
            overviewWarmup = nil
            (cv as? PhotoGridCollectionView)?.overviewCanvas.cancelWork()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === overviewTap,
                  let cv = collectionView,
                  let layout = cv.collectionViewLayout as? SquareGridLayout else { return true }
            return layout.isRenderingOverviewBands && !zoom.isZooming
        }

        @objc private func handleOverviewTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, !zoom.isZooming,
                  let cv = collectionView as? PhotoGridCollectionView,
                  let layout = cv.collectionViewLayout as? SquareGridLayout,
                  layout.isRenderingOverviewBands else { return }
            let point = gesture.location(in: cv)
            guard let indexPath = layout.indexPath(at: point),
                  let catalog, catalog.ids.indices.contains(indexPath.item) else { return }
            let id = catalog.ids[indexPath.item]
            if cv.isEditing {
                if parent.selectedPhotos.contains(id) {
                    parent.selectedPhotos.remove(id)
                    cv.deselectItem(at: indexPath, animated: false)
                } else {
                    parent.selectedPhotos.insert(id)
                    cv.selectItem(at: indexPath, animated: false, scrollPosition: [])
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                cv.overviewCanvas.updateSource(makeOverviewSource(in: cv), invalidateSelectionOnly: true)
            } else if let columns = layout.tapZoomColumns() {
                _ = zoom.zoom(to: columns, around: indexPath)
            }
        }

        private func makeOverviewSource(in cv: UICollectionView) -> PhotoGridBandSource {
            let catalog = self.catalog
            let editing = cv.isEditing
            let selected = editing ? parent.selectedPhotos : []
            return PhotoGridBandSource(
                assetIDAt: { index in
                    guard let catalog, catalog.assetIDs.indices.contains(index) else { return nil }
                    return catalog.assetIDs[index]
                },
                photoIDAt: { index in
                    guard let catalog, catalog.ids.indices.contains(index) else { return nil }
                    return catalog.ids[index]
                },
                photoAt: { index in
                    guard let catalog, catalog.items.indices.contains(index) else { return nil }
                    return catalog.items[index].photo
                },
                isSelectedAt: { index in
                    guard editing, !selected.isEmpty, let catalog, catalog.ids.indices.contains(index) else { return false }
                    return selected.contains(catalog.ids[index])
                },
                overrideImageAt: { _ in nil },
                isEditing: editing,
                hasSelection: !selected.isEmpty
            )
        }

        func syncOverviewCanvas(in cv: PhotoGridCollectionView, transfer: PhotoGridBandTransfer? = nil,
                                forceReload: Bool = false) {
            guard let layout = cv.collectionViewLayout as? SquareGridLayout else { return }
            let overview = cv.overviewCanvas
            guard layout.isRenderingOverviewBands, catalog != nil else {
                if !overview.isHidden { overview.isHidden = true }
                if overview.mountedBandCount > 0 {
                    overview.setFetchingEnabled(false, retainCachedBands: false)
                }
                return
            }
            let geometry = layout.geometry
            if overview.superview is PhotoGridOverviewHostView {
                let targetBounds = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height)
                if overview.frame != targetBounds { overview.frame = targetBounds }
            }
            overview.isHidden = overviewCovered || zoom.isPresentingOverlay
            if lastOverviewAccessibilityCount != geometry.count {
                lastOverviewAccessibilityCount = geometry.count
                overview.isAccessibilityElement = true
                overview.accessibilityLabel = String(localized: "\(geometry.count) photos")
            }
            if overview.accessibilityCustomActions == nil {
                overview.accessibilityCustomActions = [
                    UIAccessibilityCustomAction(name: String(localized: "Zoom In")) { [weak self, weak cv] _ in
                        guard let self, let cv, let layout = cv.collectionViewLayout as? SquareGridLayout,
                              let anchor = layout.anchor(at: CGPoint(x: cv.bounds.width / 2, y: cv.bounds.height / 2)) else { return false }
                        return zoom.adjust(around: anchor.indexPath, by: -1)
                    },
                    UIAccessibilityCustomAction(name: String(localized: "Zoom Out")) { [weak self, weak cv] _ in
                        guard let self, let cv, let layout = cv.collectionViewLayout as? SquareGridLayout,
                              let anchor = layout.anchor(at: CGPoint(x: cv.bounds.width / 2, y: cv.bounds.height / 2)) else { return false }
                        return zoom.adjust(around: anchor.indexPath, by: 1)
                    }
                ]
            }
            let metricsChanged = overview.metrics != PhotoGridBandMetrics(geometry: geometry)
            if metricsChanged || forceReload || transfer != nil {
                overview.configure(geometry: geometry, source: makeOverviewSource(in: cv),
                                   transfer: transfer, forceReload: forceReload)
            }
            if cv.needsShortOverviewBackdrop {
                if let image = overview.anyLoadedImage() {
                    cv.seedShortOverviewBackdrop(with: image)
                    overview.onFirstImageLoaded = nil
                } else {
                    overview.onFirstImageLoaded = { [weak cv] image in cv?.seedShortOverviewBackdrop(with: image) }
                }
            } else {
                overview.onFirstImageLoaded = nil
            }
            let shouldFetch = isActive && !zoom.isPresentingOverlay
            overview.setFetchingEnabled(shouldFetch, retainCachedBands: true)
            overview.updateLayout(viewport: cv.bounds, scale: 1, origin: .zero,
                                  overscanBands: 2, repositionLayers: metricsChanged || forceReload)
        }

        func makeDataSource(for cv: UICollectionView) {
            cv.register(PhotoGridOverviewHostView.self,
                        forSupplementaryViewOfKind: SquareGridLayout.overviewElementKind,
                        withReuseIdentifier: PhotoGridOverviewHostView.reuseID)
            dataSource = UICollectionViewDiffableDataSource<Int, UUID>(collectionView: cv) {
                [weak self] cv, indexPath, id in
                let cell = cv.dequeueReusableCell(withReuseIdentifier: PhotoCell.reuseID, for: indexPath) as! PhotoCell
                guard let self, let photo = self.catalog?[id] else { return cell }
                cell.configure(photo: photo, editing: cv.isEditing,
                               maxPixel: self.thumbnailPixels(for: cv),
                               isActive: self.isActive && !self.zoom.isPresentingOverlay,
                               retainingImage: self.retainsVisibleThumbnails)
                cell.onZoom = { [weak self] cell, delta in
                    self?.zoom.adjust(in: cell, by: delta) ?? false
                }
                return cell
            }
            dataSource.supplementaryViewProvider = { cv, kind, indexPath in
                let host = cv.dequeueReusableSupplementaryView(
                    ofKind: kind, withReuseIdentifier: PhotoGridOverviewHostView.reuseID, for: indexPath
                ) as! PhotoGridOverviewHostView
                if let grid = cv as? PhotoGridCollectionView {
                    host.attach(grid.overviewCanvas)
                }
                return host
            }
        }

        func apply(_ updated: PhotoGalleryCatalog, animating: Bool) {
            guard catalog !== updated else { return }
            let previous = catalog
            catalog = updated
            let changedIDs = previous.map { PhotoGridItemRevision.changedIDs(from: $0.revisions, to: updated.revisions) } ?? []
            guard previous?.ids != updated.ids || !changedIDs.isEmpty else { return }
            if previous?.ids != updated.ids {
                rangeSelection.finish()
                rangeSelection.ids = updated.ids
            }
            cancelPrefetches()
            var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
            snapshot.appendSections([0])
            snapshot.appendItems(updated.ids)
            snapshot.reconfigureItems(changedIDs)
            let wasZooming = zoom.isZooming
            zoom.completeImmediately()
            if let grid = parent.transitionSource?.collectionView as? PhotoGridCollectionView,
               let previous, previous.ids.last != updated.ids.last, updated.ids.starts(with: previous.ids),
               !previous.ids.isEmpty, grid.isAtNewestEdge, grid.isUserInteractionEnabled,
               !grid.isDragging, !grid.isDecelerating, !grid.isEditing {
                grid.revealNewestOnLayout = true
            }
            let refreshPreheat: () -> Void = { [weak self] in
                guard let self, let cv = collectionView else { return }
                if let grid = cv as? PhotoGridCollectionView {
                    syncOverviewCanvas(in: grid, forceReload: true)
                }
                updatePreheat(in: cv)
            }
            if previous == nil {
                dataSource.applySnapshotUsingReloadData(snapshot, completion: refreshPreheat)
            } else {
                dataSource.apply(snapshot, animatingDifferences: animating && !wasZooming, completion: refreshPreheat)
            }
        }

        /// 把 cv 的选中态调整到与 binding 一致（外部变更驱动）。didSelect/didDeselect 反向已即时更新
        /// binding，此处对那条路径是 no-op，不会循环。
        func syncSelection(_ cv: UICollectionView, to selected: Set<UUID>) {
            let selectedPaths = cv.indexPathsForSelectedItems ?? []
            if !cv.isEditing && selected.isEmpty && selectedPaths.isEmpty {
                return
            }
            let current = Set(selectedPaths.compactMap { dataSource.itemIdentifier(for: $0) })
            for id in current.subtracting(selected) {
                if let ip = dataSource.indexPath(for: id) { cv.deselectItem(at: ip, animated: false) }
            }
            for id in selected.subtracting(current) {
                if let ip = dataSource.indexPath(for: id) { cv.selectItem(at: ip, animated: false, scrollPosition: []) }
            }
            // cv 不会对“通过代码 select/deselect”回调 cell 的 isSelected didSet 之外的刷新，这里兜底刷新可见 cell
            refreshEditingVisual(cv)
        }

        /// 编辑模式切换时刷新所有可见 cell 的 isEditingMode（角标显隐）。
        func refreshEditingVisual(_ cv: UICollectionView) {
            if let grid = cv as? PhotoGridCollectionView,
               (cv.collectionViewLayout as? SquareGridLayout)?.isRenderingOverviewBands == true {
                grid.overviewCanvas.updateSource(makeOverviewSource(in: cv), invalidateSelectionOnly: true)
                return
            }
            for case let cell as PhotoCell in cv.visibleCells {
                cell.isEditingMode = cv.isEditing
            }
        }

        func syncPreferredColumns(_ columns: Int) {
            if pendingColumns == nil { zoom.syncPreferredColumns(columns) }
        }

        private func deferSharpThumbnails() {
            idleUpdate?.cancel()
            overviewWarmup?.cancel()
            overviewWarmup = nil
            defersSharpThumbnails = true
        }

        private func scheduleIdleUpdate(in cv: UICollectionView) {
            guard isActive else { return }
            if defersSharpThumbnails || pendingColumns != nil {
                idleUpdate?.cancel()
                idleUpdate = Task { @MainActor [weak self, weak cv] in
                    // Avoid resizing visible images and invalidating SwiftUI while the next flick starts.
                    guard (try? await Task.sleep(for: .milliseconds(180))) != nil,
                          let self, let cv, !zoom.isZooming, !cv.isDragging, !cv.isDecelerating else { return }
                    idleUpdate = nil
                    defersSharpThumbnails = false
                    cancelIndividualPrefetches()
                    refreshThumbnailSizes(in: cv)
                    if let columns = pendingColumns {
                        pendingColumns = nil
                        if parent.zoomColumns != columns { parent.zoomColumns = columns }
                    }
                    scheduleOverviewWarmup(in: cv)
                }
            } else {
                scheduleOverviewWarmup(in: cv)
            }
        }

        /// Bounded low-priority background warmup of 48 px overview micro-thumbnails around the
        /// viewport so the first cold pinch-out to 15/30 columns populates quickly.
        private func scheduleOverviewWarmup(in cv: UICollectionView) {
            overviewWarmup?.cancel()
            overviewWarmup = nil
            guard isActive, !zoom.isZooming, !cv.isDragging, !cv.isDecelerating,
                  cv.window != nil, !cv.bounds.isEmpty,
                  let catalog, !catalog.assetIDs.isEmpty,
                  let layout = cv.collectionViewLayout as? SquareGridLayout,
                  !layout.isRenderingOverviewBands else { return }
            let visible = layout.geometry.items(intersecting: cv.bounds)
            let center = visible.isEmpty ? max(0, catalog.assetIDs.count - 1) : (visible.lowerBound + visible.upperBound) / 2
            let radius = 90
            let lower = max(0, center - radius)
            let upper = min(catalog.assetIDs.count, center + radius)
            guard lower < upper else { return }
            let range = lower..<upper
            let catalogID = ObjectIdentifier(catalog)
            if let last = lastWarmedSignature, last.catalogID == catalogID, last.range == range { return }
            let assetIDs = catalog.assetIDs[range].compactMap { $0 }
            guard !assetIDs.isEmpty else { return }
            lastWarmedSignature = (catalogID, range)
            overviewWarmup = Task(priority: .background) { [weak self, weak cv] in
                guard (try? await Task.sleep(for: .milliseconds(500))) != nil, !Task.isCancelled else { return }
                let canProceed = await MainActor.run { [weak self, weak cv] () -> Bool in
                    guard let self, let cv else { return false }
                    return isActive && !zoom.isZooming && !cv.isDragging && !cv.isDecelerating
                }
                guard canProceed else { return }
                let loader = AssetImageLoader.shared
                let uncached = assetIDs.filter {
                    loader.cachedOverviewThumbnail(id: $0, preferredPixel: 48) == nil
                }
                guard !uncached.isEmpty, !Task.isCancelled else { return }
                await loader.resolveAssets(ids: uncached, skippingOverviewBucket: 48)
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    var iterator = uncached.makeIterator()
                    for _ in 0..<4 {
                        guard let id = iterator.next() else { break }
                        group.addTask(priority: .background) {
                            _ = await loader.overviewThumbnail(id: id, maxPixel: 48)
                        }
                    }
                    while await group.next() != nil {
                        guard !Task.isCancelled else {
                            group.cancelAll()
                            return
                        }
                        if let id = iterator.next() {
                            group.addTask(priority: .background) {
                                _ = await loader.overviewThumbnail(id: id, maxPixel: 48)
                            }
                        }
                    }
                }
            }
        }

        func finishPendingUpdates() {
            idleUpdate?.cancel()
            idleUpdate = nil
            overviewWarmup?.cancel()
            overviewWarmup = nil
            defersSharpThumbnails = false
            guard let columns = pendingColumns else { return }
            let density = parent.$zoomColumns
            // SwiftUI may call this during a representable update or dismantle.
            DispatchQueue.main.async { [weak self] in
                if let self {
                    guard pendingColumns == columns else { return }
                    pendingColumns = nil
                }
                if density.wrappedValue != columns { density.wrappedValue = columns }
            }
        }

        private func refreshThumbnailSizes(in cv: UICollectionView) {
            guard isActive, !zoom.isZooming else { return }
            let pixels = thumbnailPixels(for: cv)
            for case let cell as PhotoCell in cv.visibleCells {
                cell.setThumbnailSize(pixels)
                cell.resumeLoading()
            }
        }

        private func thumbnailPixels(for cv: UICollectionView) -> Int {
            let side = (cv.collectionViewLayout as? SquareGridLayout)?.tileSide ?? 96
            let bucket = PhotoGridView.thumbnailPixels(for: side, displayScale: cv.traitCollection.displayScale)
            return defersSharpThumbnails ? min(bucket, 320) : bucket
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            landingY = nil
            deferSharpThumbnails()
            if scrollView.panGestureRecognizer.numberOfTouches == 1 { zoom.completeImmediately() }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if let cv = scrollView as? UICollectionView { updatePreheat(in: cv) }
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            landingY = targetContentOffset.pointee.y
            if let cv = scrollView as? UICollectionView { updatePreheat(in: cv) }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishScrolling(scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishScrolling(scrollView)
        }

        private func finishScrolling(_ scrollView: UIScrollView) {
            landingY = nil
            if let cv = scrollView as? UICollectionView {
                updatePreheat(in: cv)
                scheduleIdleUpdate(in: cv)
            }
        }

        func setActive(_ active: Bool, in cv: UICollectionView) {
            guard isActive != active else { return }
            isActive = active
            zoom.setActive(active)
            if !active {
                cancelPrefetches()
                finishPendingUpdates()
            }
            if let grid = cv as? PhotoGridCollectionView,
               (cv.collectionViewLayout as? SquareGridLayout)?.isRenderingOverviewBands == true {
                grid.overviewCanvas.setFetchingEnabled(active && !zoom.isPresentingOverlay,
                                                       retainCachedBands: active || retainsVisibleThumbnails)
                if active { syncOverviewCanvas(in: grid) }
            } else {
                for case let cell as PhotoCell in cv.visibleCells {
                    if active {
                        cell.setThumbnailSize(thumbnailPixels(for: cv))
                        cell.resumeLoading()
                    } else {
                        cell.suspendLoading(retainingImage: retainsVisibleThumbnails)
                    }
                }
            }
            if active {
                updatePreheat(in: cv)
                scheduleOverviewWarmup(in: cv)
            }
        }

        func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard let cell = cell as? PhotoCell else { return }
            if let grid = cv as? PhotoGridCollectionView, grid.needsShortOverviewBackdrop {
                if let image = cell.transitionImage { grid.seedShortOverviewBackdrop(with: image) }
                cell.onThumbnailLoaded = { [weak grid] image in grid?.seedShortOverviewBackdrop(with: image) }
            }
            cell.setZoomCovered(zoom.isPresentingOverlay)
            if isActive && !zoom.isPresentingOverlay {
                cell.setThumbnailSize(thumbnailPixels(for: cv))
                cell.resumeLoading()
            } else {
                cell.suspendLoading(retainingImage: zoom.isPresentingOverlay || retainsVisibleThumbnails)
            }
        }

        private var retainsVisibleThumbnails: Bool {
            (parent.isActive && parent.isBackgrounded) || parent.transitionSource?.currentPhotoID != nil
        }

        func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard let cell = cell as? PhotoCell else { return }
            cell.onThumbnailLoaded = nil
            cell.suspendLoading()
        }

        // MARK: Tap / selection
        func collectionView(_ cv: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
            !zoom.isZooming
        }

        func collectionView(_ cv: UICollectionView, shouldDeselectItemAt indexPath: IndexPath) -> Bool {
            !zoom.isZooming
        }

        func collectionView(_ cv: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard !zoom.isZooming, let id = dataSource.itemIdentifier(for: indexPath) else { return }
            if cv.isEditing {
                parent.selectedPhotos.insert(id)
                UISelectionFeedbackGenerator().selectionChanged()
            } else {
                cv.deselectItem(at: indexPath, animated: false)
                if let layout = cv.collectionViewLayout as? SquareGridLayout,
                   let columns = layout.tapZoomColumns() {
                    _ = zoom.zoom(to: columns, around: indexPath)
                    return
                }
                if let photo = catalog?[id] { parent.onOpen(photo) }
            }
        }

        func collectionView(_ cv: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
            guard cv.isEditing, let id = dataSource.itemIdentifier(for: indexPath) else { return }
            parent.selectedPhotos.remove(id)
        }

        // Let UIKit extend a selection across rows and auto-scroll at the edge.
        func collectionView(_ cv: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
            parent.isSelecting && cv.isEditing && isActive && !zoom.isZooming
        }

        // MARK: Prefetch
        private func updatePreheat(in cv: UICollectionView) {
            guard isActive, !zoom.isZooming, cv.window != nil, !cv.bounds.isEmpty,
                  let layout = cv.collectionViewLayout as? SquareGridLayout,
                  let catalog, layout.geometry.count == catalog.ids.count else { return }
            let pixels = thumbnailPixels(for: cv)
            if preheatPixels != pixels { stopPreheating() }
            guard pixels <= AssetImageLoader.fastGridMaxPixel else { return }
            preheatPixels = pixels
            let batches = PhotoGridPreheatWindow.batches(in: layout.geometry, viewport: cv.bounds, landingY: landingY)
            guard batches != plannedBatches else { return }
            for batch in plannedBatches.subtracting(batches) {
                nearbyBatches.removeValue(forKey: batch)?.stop()
            }
            let additions = batches.subtracting(plannedBatches)
            plannedBatches = batches
            for batch in additions.sorted() {
                let start = batch * PhotoGridPreheatWindow.batchSize
                let end = min(start + PhotoGridPreheatWindow.batchSize, catalog.ids.count)
                let assets = catalog.ids[start..<end].compactMap { catalog.revisions[$0]?.assetID }
                guard !assets.isEmpty else {
                    nearbyBatches[batch] = .caching(nil)
                    continue
                }
                let useAspectFill = layout.isRenderingOverviewBands
                nearbyBatches[batch] = .starting(Task(priority: .utility) { @MainActor [weak self] in
                    let preheat = await AssetImageLoader.shared.startCaching(
                        ids: assets, maxPixel: pixels, fastGrid: true, aspectFill: useAspectFill
                    )
                    guard let self, !Task.isCancelled else {
                        preheat?.stop()
                        return
                    }
                    nearbyBatches[batch] = .caching(preheat)
                })
            }
        }

        func collectionView(_ cv: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard isActive, !zoom.isZooming else { return }
            let px = min(thumbnailPixels(for: cv), 320)
            // Bound speculative requests. Visible cells keep their own independent demand.
            for ip in indexPaths {
                guard prefetches.count < 8 else { break }
                guard let id = dataSource.itemIdentifier(for: ip), let photo = catalog?[id] else { continue }
                if px <= AssetImageLoader.fastGridMaxPixel, photo.assetLocalIdentifier != nil { continue }
                guard prefetches[id] == nil else { continue }
                let token = UUID()
                let task = Task(priority: .utility) { @MainActor [weak self] in
                    _ = await PhotoImage.thumbnail(for: photo, maxPixel: px)
                    guard self?.prefetches[id]?.token == token else { return }
                    self?.prefetches[id] = nil
                }
                prefetches[id] = (token, task)
            }
        }

        func collectionView(_ cv: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            for ip in indexPaths {
                guard let id = dataSource.itemIdentifier(for: ip) else { continue }
                prefetches.removeValue(forKey: id)?.task.cancel()
            }
        }

        func cancelPrefetches() {
            landingY = nil
            overviewWarmup?.cancel()
            overviewWarmup = nil
            stopPreheating()
            cancelIndividualPrefetches()
        }

        private func stopPreheating() {
            for batch in nearbyBatches.values { batch.stop() }
            nearbyBatches.removeAll()
            plannedBatches.removeAll()
            preheatPixels = nil
        }

        private func cancelIndividualPrefetches() {
            for request in prefetches.values { request.task.cancel() }
            prefetches.removeAll()
        }
    }
}

enum PhotoGridPreheatWindow {
    static let batchSize = 128

    static func batches(in geometry: PhotoGridGeometry, viewport: CGRect, landingY: CGFloat?) -> Set<Int> {
        let nearby = viewport.insetBy(dx: 0, dy: -viewport.height / 3)
        var result = Set(batchIndices(in: geometry.items(intersecting: nearby), limit: 16))
        if let landingY {
            let landing = viewport.offsetBy(dx: 0, dy: landingY - viewport.minY)
            result.formUnion(batchIndices(in: geometry.items(intersecting: landing), limit: 8))
        }
        return result
    }

    private static func batchIndices(in items: Range<Int>, limit: Int) -> Range<Int> {
        guard let last = items.last else { return 0..<0 }
        let first = items.lowerBound / batchSize
        let end = last / batchSize + 1
        let count = min(end - first, limit)
        let start = first + (end - first - count) / 2
        return start..<(start + count)
    }
}

final class PhotoGridCollectionView: UICollectionView {
    let overviewCanvas = PhotoGridBandCanvas(fillsMissingPlaceholders: true)
    var onLayoutSubviews: (() -> Void)?
    var onViewportWidthChange: (() -> Void)?
    private var viewportWidth: CGFloat = 0
    private var shortOverviewBackdrop: UIImageView?
    private(set) var layoutPassCount = 0
    var revealNewestOnLayout = true
    private var newestOffset: CGFloat { max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom) }
    var isAtNewestEdge: Bool { newestOffset - contentOffset.y < 2 }

    override func indexPathForItem(at point: CGPoint) -> IndexPath? {
        if let layout = collectionViewLayout as? SquareGridLayout, layout.isRenderingOverviewBands {
            return layout.indexPath(at: point)
        }
        return super.indexPathForItem(at: point)
    }

    func galleryInsets(for columns: Int) -> UIEdgeInsets {
        var insets = adjustedContentInset
        if contentInsetAdjustmentBehavior == .automatic,
           let layout = collectionViewLayout as? SquareGridLayout {
            insets.top = layout.geometry(for: columns).topInset(for: automaticTopInset)
        }
        return insets
    }

    private var automaticTopInset: CGFloat { max(0, adjustedContentInset.top - contentInset.top) }

    func updateGalleryTopInset() {
        guard contentInsetAdjustmentBehavior == .automatic,
              let layout = collectionViewLayout as? SquareGridLayout else { return }
        // Cancel just the automatic top inset in overview, leaving bottom and side insets to UIKit.
        let top = galleryInsets(for: layout.columns).top - automaticTopInset
        if abs(contentInset.top - top) >= 0.01 { contentInset.top = top }
    }

    var needsShortOverviewBackdrop: Bool {
        guard let layout = collectionViewLayout as? SquareGridLayout,
              SquareGridLayout.coversHeader(columns: layout.columns) else { return false }
        return layout.geometry.count > 0 && adjustedContentInset.top > 0
    }

    func seedShortOverviewBackdrop(with image: UIImage) {
        guard needsShortOverviewBackdrop, shortOverviewBackdrop == nil else { return }
        let backdrop = UIImageView(image: image)
        backdrop.contentMode = .scaleAspectFill
        backdrop.clipsToBounds = true
        backdrop.accessibilityElementsHidden = true
        let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        material.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.addSubview(material)
        shortOverviewBackdrop = backdrop
        insertSubview(backdrop, at: 0)
        layoutShortOverviewBackdrop()
    }

    private func layoutShortOverviewBackdrop() {
        if needsShortOverviewBackdrop {
            shortOverviewBackdrop?.frame = CGRect(x: bounds.minX, y: -adjustedContentInset.top,
                width: bounds.width, height: adjustedContentInset.top)
            shortOverviewBackdrop?.subviews.first?.frame = shortOverviewBackdrop?.bounds ?? .zero
        } else {
            shortOverviewBackdrop?.removeFromSuperview()
            shortOverviewBackdrop = nil
        }
    }

    override func layoutSubviews() {
        updateGalleryTopInset()
        // Set the first viewport before UIKit asks for cells. Jumping after layout
        // would format and load both ends of a cold library on the same frame.
        if revealNewestOnLayout, window != nil, !bounds.isEmpty, numberOfSections > 0,
           numberOfItems(inSection: 0) > 0, let layout = collectionViewLayout as? SquareGridLayout {
            let height = layout.geometry(for: layout.columns).height
            revealNewestOnLayout = false
            bounds.origin.y = max(-adjustedContentInset.top, height - bounds.height + adjustedContentInset.bottom)
        }
        super.layoutSubviews()
        layoutPassCount += 1
        onLayoutSubviews?()
        layoutShortOverviewBackdrop()
        let width = bounds.width - adjustedContentInset.left - adjustedContentInset.right
        guard viewportWidth != width else { return }
        viewportWidth = width
        onViewportWidthChange?()
    }

    override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        let width = bounds.width - adjustedContentInset.left - adjustedContentInset.right
        if viewportWidth != width { collectionViewLayout.invalidateLayout() }
    }
}

/// Hosts the single `PhotoGridBandCanvas` as a native supplementary view so `UICollectionView`
/// orders it in the exact same slot as cells (between UIKit's iOS 26 scroll edge effect containers).
private final class PhotoGridOverviewHostView: UICollectionReusableView {
    static let reuseID = "PhotoGridOverviewHostView"

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func attach(_ canvas: PhotoGridBandCanvas) {
        if canvas.superview !== self {
            canvas.removeFromSuperview()
            addSubview(canvas)
        }
        if canvas.frame != bounds { canvas.frame = bounds }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

// MARK: - 缩略图 cell
final class PhotoCell: UICollectionViewCell {
    static let reuseID = "PhotoCell"
    private let thumbnail = PhotoGridThumbnailView()
    var transitionImage: UIImage? { thumbnail.image }
    var thumbnailCornerRadius: CGFloat { thumbnail.layer.cornerRadius }
    private(set) var photoID: UUID?
    private var loadToken = UUID()
    private var loadTask: Task<Void, Never>?
    private var configuredPhoto: Photo?
    private var maxPixel = 96
    private var loadedThumbnailPixels = 0
    private var isSuspended = true

    var onZoom: ((PhotoCell, Int) -> Bool)?
    var onThumbnailLoaded: ((UIImage) -> Void)? {
        get { thumbnail.onImageLoaded }
        set { thumbnail.onImageLoaded = newValue }
    }
    var isEditingMode = false {
        didSet {
            if oldValue != isEditingMode { updateSelectionVisual() }
        }
    }
    override var isSelected: Bool {
        didSet {
            if oldValue != isSelected { updateSelectionVisual() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        thumbnail.frame = contentView.bounds
        thumbnail.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(thumbnail)
    }

    override var accessibilityLabel: String? {
        get {
            guard let photo = configuredPhoto, !photo.isDeleted else { return nil }
            return photo.timestamp.formatted(date: .abbreviated, time: .shortened)
        }
        set { super.accessibilityLabel = newValue }
    }

    private func configureAccessibility() {
        guard accessibilityCustomActions == nil else { return }
        isAccessibilityElement = true
        accessibilityTraits.insert(.button)
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Zoom In")) { [weak self] _ in
                guard let self else { return false }
                return onZoom?(self, -1) ?? false
            },
            UIAccessibilityCustomAction(name: String(localized: "Zoom Out")) { [weak self] _ in
                guard let self else { return false }
                return onZoom?(self, 1) ?? false
            }
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        if let attributes = layoutAttributes as? PhotoGridLayoutAttributes {
            thumbnail.layer.cornerRadius = attributes.thumbnailCornerRadius
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoading()
        configuredPhoto = nil
        photoID = nil
        setTransitionCovered(false)
        onZoom = nil
        onThumbnailLoaded = nil
        setZoomCovered(false)
        isSuspended = true
        thumbnail.image = nil
        isEditingMode = false
    }

    func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
        loadToken = UUID()
    }

    func configure(photo: Photo, editing: Bool, maxPixel: Int, isActive: Bool = true,
                   retainingImage: Bool = false) {
        if photoID != photo.id {
            thumbnail.image = nil
            setTransitionCovered(false)
        }
        loadedThumbnailPixels = 0
        configuredPhoto = photo
        photoID = photo.id
        self.maxPixel = maxPixel
        configureAccessibility()
        accessibilityIdentifier = "photo.\(photo.id.uuidString)"
        accessibilityValue = photo.isLivePhoto ? String(localized: "Live Photo") : nil
        isEditingMode = editing
        updateSelectionVisual()
        if isActive {
            isSuspended = false
            loadThumbnail(photo: photo, maxPixel: maxPixel)
        } else {
            suspendLoading(retainingImage: retainingImage)
        }
    }

    func seedZoomThumbnail(_ image: UIImage?) {
        guard thumbnail.image == nil, let image else { return }
        thumbnail.image = image
        if let cg = image.cgImage {
            loadedThumbnailPixels = max(cg.width, cg.height)
        } else {
            loadedThumbnailPixels = Int(max(image.size.width, image.size.height) * image.scale)
        }
    }

    func seedCachedTransitionImage() {
        guard thumbnail.image == nil, let photo = configuredPhoto, !photo.isDeleted else { return }
        if let assetID = photo.assetLocalIdentifier {
            thumbnail.image = AssetImageLoader.shared.cachedThumbnail(id: assetID, maxPixel: maxPixel)
                ?? AssetImageLoader.shared.cachedThumbnail(id: assetID, maxPixel: PhotoDetailView.placeholderMaxPixel)
                ?? AssetImageLoader.shared.cachedGridThumbnail(id: assetID, maxPixel: maxPixel)
        } else {
            thumbnail.image = ImageLoader.shared.anyCachedThumbnail(for: photo.id)
        }
    }

    func setTransitionCovered(_ covered: Bool) {
        thumbnail.isHidden = covered
    }

    func setZoomCovered(_ covered: Bool) {
        contentView.isHidden = covered
    }

    func setThumbnailSize(_ maxPixel: Int) {
        guard self.maxPixel != maxPixel else { return }
        let enlarging = maxPixel > self.maxPixel
        self.maxPixel = maxPixel
        if !isSuspended, let photo = configuredPhoto, enlarging || thumbnail.image == nil {
            loadThumbnail(photo: photo, maxPixel: maxPixel)
        }
    }

    func suspendLoading(retainingImage: Bool = false) {
        isSuspended = true
        cancelLoading()
        if !retainingImage {
            thumbnail.image = nil
            loadedThumbnailPixels = 0
        }
    }

    func resumeLoading() {
        guard isSuspended, let photo = configuredPhoto, !photo.isDeleted else { return }
        isSuspended = false
        guard thumbnail.image == nil || loadedThumbnailPixels < maxPixel else { return }
        loadThumbnail(photo: photo, maxPixel: maxPixel)
    }

    // MARK: 缩略图加载
    private func loadThumbnail(photo: Photo, maxPixel: Int) {
        // reconfigureItems does not call prepareForReuse. Invalidate even on cache hits,
        // otherwise a callback for the previous configuration can overwrite the new image.
        cancelLoading()
        let token = loadToken
        guard !photo.isDeleted else { thumbnail.image = nil; return }
        let id = photo.id

        if let aid = photo.assetLocalIdentifier {
            let loader = AssetImageLoader.shared
            let usesFastGrid = maxPixel <= AssetImageLoader.fastGridMaxPixel
            if let image = loader.cachedThumbnail(id: aid, maxPixel: maxPixel)
                ?? (usesFastGrid ? loader.cachedGridThumbnail(id: aid, maxPixel: maxPixel) : nil) {
                loadedThumbnailPixels = maxPixel
                thumbnail.image = image
                return
            }
            for size in PhotoGridView.thumbnailSizes where size > maxPixel {
                if let image = loader.cachedThumbnail(id: aid, maxPixel: size) {
                    loadedThumbnailPixels = size
                    thumbnail.image = image
                    return
                }
            }
            if thumbnail.image == nil {
                for size in PhotoGridView.thumbnailSizes.reversed() where size < maxPixel {
                    if let image = loader.cachedThumbnail(id: aid, maxPixel: size) {
                        thumbnail.image = image
                        break
                    }
                }
            }
            loadTask = Task { @MainActor [weak self] in
                if usesFastGrid, let image = await loader.gridThumbnail(id: aid, maxPixel: maxPixel) {
                    guard !Task.isCancelled, let self, self.loadToken == token else { return }
                    self.loadedThumbnailPixels = maxPixel
                    self.thumbnail.image = image
                    return
                }
                guard !Task.isCancelled else { return }
                let image = await loader.thumbnail(id: aid, maxPixel: maxPixel, onDegraded: { [weak self] preview in
                    Task { @MainActor in
                        guard let self, self.loadToken == token, self.thumbnail.image == nil else { return }
                        self.thumbnail.image = preview
                    }
                })
                guard !Task.isCancelled, let self, self.loadToken == token, let image else { return }
                self.loadedThumbnailPixels = maxPixel
                self.thumbnail.image = image
            }
            return
        }

        // 遗留内部字节路径（迁移完成前）：缓存→磁盘→fault 原图，逐级降级，token 防错位。
        if let img = ImageLoader.shared.cachedThumbnail(for: id, maxPixel: maxPixel) {
            loadedThumbnailPixels = maxPixel
            thumbnail.image = img
            return
        }
        if thumbnail.image == nil {
            thumbnail.image = ImageLoader.shared.anyCachedThumbnail(for: id)
        }
        loadTask = Task { @MainActor [weak self] in
            let img = await PhotoImage.thumbnail(for: photo, maxPixel: maxPixel)
            guard !Task.isCancelled, let self, self.loadToken == token, let img else { return }
            self.loadedThumbnailPixels = maxPixel
            self.thumbnail.image = img
        }
    }

    // MARK: 选中视觉（Photos.app 一致：仅角标 + 暗化，不画边框/不缩放）
    private func updateSelectionVisual() {
        if isSelected { accessibilityTraits.insert(.selected) }
        else { accessibilityTraits.remove(.selected) }
        thumbnail.setSelection(editing: isEditingMode, selected: isSelected)
    }
}

/// Shared by the resting cells and the zoom preview.
final class PhotoGridThumbnailView: UIView {
    private static let configuration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
    private static let selectedSymbol = UIImage(systemName: "checkmark.circle.fill",
        withConfiguration: configuration.applying(UIImage.SymbolConfiguration(paletteColors: [.white, .systemBlue])))

    private let imageView = UIImageView()
    private var selectionViews: (dim: UIView, badge: UIImageView)?
    var onImageLoaded: ((UIImage) -> Void)?

    var image: UIImage? {
        get { imageView.image }
        set {
            imageView.image = newValue
            if let newValue { onImageLoaded?(newValue) }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        backgroundColor = .secondarySystemFill

        imageView.contentMode = .scaleAspectFill
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = bounds.width
        imageView.frame = bounds
        guard let (dim, badge) = selectionViews, !badge.isHidden else { return }
        dim.frame = bounds
        let size = badge.image?.size ?? .zero
        let scale = min(1, side / 52)
        let width = size.width * scale
        let height = size.height * scale
        let padding: CGFloat = 5
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? padding : bounds.width - width - padding
        badge.frame = CGRect(x: x, y: bounds.height - height - padding, width: width, height: height)
        badge.layer.cornerRadius = min(width, height) / 2
    }

    func setSelection(editing: Bool, selected: Bool) {
        let showsSelection = editing && selected
        if showsSelection, selectionViews == nil {
            let dim = UIView()
            dim.backgroundColor = UIColor.black.withAlphaComponent(0.4)
            let badge = UIImageView(image: Self.selectedSymbol)
            badge.contentMode = .scaleAspectFit
            addSubview(dim)
            addSubview(badge)
            selectionViews = (dim, badge)
        }
        selectionViews?.dim.isHidden = !showsSelection
        selectionViews?.badge.isHidden = !showsSelection
        if showsSelection { setNeedsLayout() }
    }
}
