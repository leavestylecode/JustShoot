import SwiftUI
import SwiftData
import UIKit
import os
import Photos
import CoreLocation
import ImageIO

// MARK: - 相册视图（SwiftUI 外壳 + UIKit 网格）
//
// SwiftUI 管理导航、批量操作和详情呈现，UIKit 网格管理滚动、缩放和缩略图复用。
struct GalleryView: View {
    var isRevealed = true

    @Query(sort: \Photo.timestamp) private var photos: [Photo]

    var body: some View {
        GalleryContent(isRevealed: isRevealed, catalog: PhotoGalleryCatalog(photos))
    }
}

private struct GalleryContent: View {
    let isRevealed: Bool
    let catalog: PhotoGalleryCatalog
    private var photos: [Photo] { catalog.photos }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @Environment(\.usesAdaptivePhoneToolbar) private var usesSystemToolbar
    @Environment(\.capsuleTabSelection) private var capsuleTabSelection
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    @Environment(GalleryViewer.self) private var viewer
    private var transitionSource: PhotoGridTransitionSource { viewer.source }
    @State private var isSelecting = false
    @State private var selectedPhotos: Set<UUID> = []
    @State private var isPreparingShare = false
    @State private var isVisible = false
    @State private var isBackgrounded = false

    @AppStorage("gallery.density") private var zoomColumns = 0

    var body: some View {
        gridPage
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onChange(of: scenePhase) { _, phase in
                if phase != .inactive { isBackgrounded = phase == .background }
            }
    }

    private var gridPage: some View {
        ZStack {
            AppPageBackground(lightBase: photos.isEmpty ? AppBrand.paper : Color(uiColor: .systemBackground))
            if photos.isEmpty {
                GalleryEmptyState()
            } else {
                GeometryReader { geometry in
                    PhotoGridView(
                        catalog: catalog,
                        defaultColumns: SquareGridLayout.defaultColumns(forWidth: geometry.size.width,
                            isRegular: sizeClass == .regular),
                        zoomColumns: $zoomColumns,
                        isSelecting: $isSelecting,
                        selectedPhotos: $selectedPhotos,
                        onOpen: { photo in
                            guard viewer.selection == nil, transitionSource.currentPhotoID == nil else { return }
                            let detail = GalleryPhotoExpansion(photo: photo, catalog: catalog, source: transitionSource)
                            detail.open(reduceMotion: reduceMotion) { viewer.selection = detail }
                        },
                        isActive: isVisible && (viewer.selection?.showsGridDuringReturn ?? true),
                        isBackgrounded: isBackgrounded,
                        transitionSource: transitionSource
                    )
                    // UIKit adjusts for system bars, but only SwiftUI knows the capsule's inset.
                    .ignoresSafeArea(edges: capsuleTabSelection != nil && !isSelecting ? .top : .vertical)
                }
                .pageContentWidth(PageLayout.browseWidth)
            }
        }
        .navigationTitle(isSelecting ? Text("\(selectedPhotos.count) selected") : Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
        .softScrollEdges()
        // 选择模式隐藏底部 tab 栏，让位给 Download / Delete 操作栏（Photos.app 一致）。
        .mainTabRoot(.photos, isHidden: isSelecting)
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: usesSystemToolbar ? .automatic : .topBarLeading) {
                    Button(action: toggleSelectAll) {
                        Label("Select All", systemImage: selectedPhotos.count == photos.count ? "checkmark.circle.fill" : "checkmark.circle")
                            .toolbarControlSurface()
                    }
                    .accessibilityValue(Text("\(selectedPhotos.count) selected"))
                }
            } else {
                ToolbarItem(placement: usesSystemToolbar ? .principal : .topBarLeading) {
                    GalleryGridHeading(count: photos.count)
                }
                .sharedBackgroundVisibilityIfAvailable(hidden: true)
            }
            if !isSelecting && !photos.isEmpty {
                ToolbarItem(placement: .automatic) {
                    Menu {
                        Button { changeDensity(by: -1) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                            .disabled(zoomColumns > 0 && SquareGridLayout.nearestStop(to: zoomColumns) == 1)
                        Button { changeDensity(by: 1) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                            .disabled(zoomColumns > 0 && SquareGridLayout.nearestStop(to: zoomColumns)
                                == SquareGridLayout.columnRange.upperBound)
                    } label: {
                        Label("View Options", systemImage: "line.3.horizontal.decrease")
                            .toolbarControlSurface()
                    }
                    .accessibilityLabel("View Options")
                }
            }
            if #available(iOS 26.0, *), !usesSystemToolbar, !isSelecting, !photos.isEmpty {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            if isSelecting {
                ToolbarItem(placement: .confirmationAction) {
                    Button { exitSelection() } label: {
                        Label("Done selecting", systemImage: "xmark")
                            .toolbarControlSurface()
                    }
                    .accessibilityLabel("Done selecting")
                    .accessibilityIdentifier("gallery.selection.done")
                }
            } else if !photos.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) { isSelecting = true }
                    } label: {
                        if usesSystemToolbar {
                            Label("Select", systemImage: "checkmark.circle")
                        } else {
                            Text("Select").toolbarControlSurface(text: true)
                        }
                    }
                    .accessibilityLabel("Select")
                    .accessibilityIdentifier("gallery.select")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                GallerySaveIndicator()
            }
        }
        .toolbar(isSelecting ? .visible : .hidden, for: .bottomBar)
        .floatingBottomToolbar()
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                if isSelecting {
                    // 一键分享选中照片到其他 app：导出全分辨率原图临时文件 → 系统分享面板。
                    // 导出期间显示 spinner 并禁用，防连点。
                    Button(action: shareSelectedPhotos) {
                        Label { Text("Share") } icon: {
                            if isPreparingShare {
                                ProgressView()
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 18))
                                    .foregroundStyle(selectedPhotos.isEmpty ? Color.gray : .primary)
                            }
                        }
                        .toolbarControlSurface()
                    }
                    .disabled(selectedPhotos.isEmpty || isPreparingShare)
                    .accessibilityLabel("Share")

                    if !usesSystemToolbar { Spacer() }

                    // 照片真相源已在系统相册（JustShoot 相簿），无需再「导出」。删除走 PhotoKit，
                    // 系统会弹原生删除确认，可在「最近删除」恢复。
                    Button(role: .destructive, action: deleteSelectedPhotos) {
                        Label("Delete", systemImage: "trash")
                            .toolbarControlSurface()
                    }
                    .disabled(selectedPhotos.isEmpty)
                    .accessibilityLabel("Delete")
                }
            }
        }
        // 冷同步：进画廊时与系统相册对账——剪掉「app 关闭期间在系统相册被删」的索引行 +
        // 回填相簿里有资产但索引缺行的孤儿（索引写入失败 / 另一台设备 iCloud 同入的照片）。
        // app 前台时的实时同步由 PhotoLibrarySync 观察者负责（见 MainTabView）。
        .task(id: isRevealed, priority: .utility) {
            guard isRevealed else { return }
            await CapturePipeline.shared.retryPending()
            await PhotoLibrarySync.shared.reconcile(container: modelContext.container)
        }
    }

    // MARK: - Actions

    private func changeDensity(by delta: Int) {
        guard let grid = transitionSource.collectionView, let layout = grid.collectionViewLayout as? SquareGridLayout,
              let coordinator = grid.delegate as? PhotoGridView.Coordinator,
              let anchor = layout.anchor(at: CGPoint(x: grid.bounds.width / 2, y: grid.bounds.height / 2)) else { return }
        _ = coordinator.zoom.adjust(around: anchor.indexPath, by: delta)
    }

    /// 全选 / 取消全选：已全选则清空，否则选中全部。
    private func toggleSelectAll() {
        let allPhotoIds = Set(photos.map { $0.id })
        if selectedPhotos.count == allPhotoIds.count {
            selectedPhotos.removeAll()
        } else {
            selectedPhotos = allPhotoIds
        }
    }

    /// 退出选择模式（右上 xmark）：清空选中、恢复 tab 栏。isSelecting 切换包在 withAnimation 里——
    /// 驱动 tab 栏 ↔ 底部操作栏的过渡平滑。
    private func exitSelection() {
        withAnimation(.easeInOut(duration: 0.25)) {
            isSelecting = false
        }
        selectedPhotos.removeAll()
    }

    /// 分享选中照片到其他 app：按时间正序导出全分辨率原图临时文件，再 present 系统分享面板。
    /// 导出可能涉及 iCloud 回源（异步），期间显示 spinner。导出后保留选择模式（用户可能想继续操作）。
    private func shareSelectedPhotos() {
        let ids = selectedPhotos
        guard !ids.isEmpty, !isPreparingShare else { return }
        // Preserve the chronological order shown in the grid.
        let toShare = photos.filter { ids.contains($0.id) }
        isPreparingShare = true
        Task { @MainActor in
            defer { isPreparingShare = false }
            let urls = await PhotoShareExporter.export(toShare)
            guard !urls.isEmpty else { return }
            SharePresenter.present(urls)
            Log.gallery.info("photos_shared count=\(urls.count)")
        }
    }

    /// 删除选中照片。真相源在系统相册：先 PHAsset 删除（系统弹原生确认，支持「最近删除」恢复），
    /// 确认成功后再删 SwiftData 索引行。用户在系统弹窗取消 → 抛错 → 保留所有行，UI 不变。
    /// 全部为遗留内部照片（无 assetLocalIdentifier，迁移窗口内极少见）时直接删行。
    private func deleteSelectedPhotos() {
        let ids = selectedPhotos
        let toDelete = photos.filter { ids.contains($0.id) }
        guard !toDelete.isEmpty else { return }
        let assetIDs = toDelete.compactMap { $0.assetLocalIdentifier }
        let rowIDs = toDelete.map { $0.id }
        let container = modelContext.container
        let pipeline = CapturePipeline.shared
        Task { @MainActor in
            do {
                guard let _ = try await PhotoDeletionService(container: container, pipeline: pipeline)
                    .delete(rowIDs: rowIDs, assetIDs: assetIDs) else { return }
                selectedPhotos.removeAll()
                withAnimation(.easeInOut(duration: 0.25)) { isSelecting = false }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Log.save.info("photos_deleted count=\(rowIDs.count)")
            } catch {
                // 用户取消系统删除确认 / 删除失败：保留索引行，不改 UI。
                Log.save.info("photos_delete_cancelled_or_failed count=\(rowIDs.count) error=\(error.localizedDescription, privacy: .public)")
                let photosError = error as NSError
                if photosError.domain != PHPhotosErrorDomain || photosError.code != PHPhotosError.Code.userCancelled.rawValue {
                    pipeline.lastError = error.localizedDescription
                }
            }
        }
    }
}

/// Queue updates invalidate only this small status view, rather than rebuilding the grid.
private struct GallerySaveIndicator: View {
    @ObservedObject private var pipeline = CapturePipeline.shared

    var body: some View {
        if pipeline.pendingCount > 0 {
            HStack(spacing: 5) {
                ProgressView().tint(.primary).controlSize(.small)
                    .accessibilityHidden(true)
                Text(pipeline.pendingCount, format: .number)
                    .font(.caption.monospacedDigit())
                    .accessibilityLabel("Saving…")
                    .accessibilityValue(Text(pipeline.pendingCount, format: .number))
            }
            .toolbarControlSurface(text: true)
        }
    }
}

private struct GalleryGridHeading: View {
    let count: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(PhotoLibrary.albumTitle) Album")
                .font(.title2.bold())
            Text("\(count) photos")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("gallery.heading")
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder func sharedBackgroundVisibilityIfAvailable(hidden: Bool) -> some ToolbarContent {
        if #available(iOS 26.0, *) {
            sharedBackgroundVisibility(hidden ? .hidden : .automatic)
        } else { self }
    }
}
