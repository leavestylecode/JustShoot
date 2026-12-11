import SwiftUI
import SwiftData
import PhotosUI
import UniformTypeIdentifiers
import ImageIO
import UIKit
import CoreLocation
import os

// Photo paging, zooming, scrubber and metadata panels live in Detail/.

// MARK: - 下拉退出控制器
//
// 交互式 drag-to-dismiss（iPhone 相册手感）：fit 比例下向下拖 → 照片跟手下移 + 缩小、背景渐暗、
// chrome 隐藏；过阈值（距离 or 速度）松手即关闭，否则弹回。手势由每页的 ZoomingScrollView 上一个
// 受控 UIPanGestureRecognizer 驱动（只在 fit 比例 + 向下 + 竖向主导时 begin，放大态让位给平移、
// 横滑翻页不受影响），把竖向位移回报给本控制器，PhotoDetailView 据此变换内容并决定关闭。
@MainActor
@Observable final class DragDismissController {
    /// 当前向下位移（pt，>=0）。驱动内容 offset/scale + 背景透明度。
    var translation: CGFloat = 0
    /// 是否正在下拉。驱动 chrome（导航栏/工具栏/scrubber/角标）的隐藏。
    var dragging = false
    private(set) var showingInfo = false
    var informationProgress: CGFloat = 0
    enum InformationPhase { case photo, moving, information }
    var informationPhase = InformationPhase.photo {
        didSet {
            if informationPhase == .information && chromeHidden { chromeHidden = false }
        }
    }
    @ObservationIgnored weak var informationScroll: PhotoInformationScrollView?
    var chromeHidden = false
    var replacingPhoto = false
    /// 触发实际关闭（PhotoDetailView 在 onAppear 注入 `dismiss()`）。
    @ObservationIgnored var onDismiss: (() -> Void)?
    @ObservationIgnored weak var currentViewport: ZoomingScrollView?

    private let dismissDistance: CGFloat = 150   // 位移阈值
    private let dismissVelocity: CGFloat = 900   // 速度阈值（快速向下甩）

    @ObservationIgnored private weak var dragSurface: UIView?

    func begin() {
        var ancestor: UIView? = currentViewport
        while let view = ancestor {
            if let cell = view as? PhotoPageCell {
                dragSurface = cell.surface
                break
            }
            ancestor = view.superview
        }
        dragging = true
    }

    func setInformationVisible(_ visible: Bool) {
        if visible, let viewport = currentViewport, viewport.zoomScale > viewport.minimumZoomScale {
            viewport.setZoomScale(viewport.minimumZoomScale, animated: false)
        }
        informationScroll?.reveal(visible)
    }

    func informationDidScroll(visible: Bool) {
        showingInfo = visible
    }

    func toggleChrome() {
        if showingInfo { return }
        withAnimation(.easeInOut(duration: 0.18)) { chromeHidden.toggle() }
    }

    func update(_ dy: CGFloat) {
        translation = max(0, dy)
        let scale = 1 - min(1, translation / 240) * 0.15
        dragSurface?.transform = CGAffineTransform(translationX: 0, y: translation).scaledBy(x: scale, y: scale)
    }

    func end(translation dy: CGFloat, velocity vy: CGFloat) {
        if dy > dismissDistance || vy > dismissVelocity {
            onDismiss?()
            // Keep the dragged frame until the return animation captures it.
        } else {
            withAnimation(.interactiveSpring(response: 0.3, dampingFraction: 0.85)) {
                translation = 0
            }
            let surface = dragSurface
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]) { surface?.transform = .identity }
            dragSurface = nil
            dragging = false
        }
    }
}

struct PhotoDetailView: View {
    @Environment(\.usesAdaptivePhoneToolbar) private var usesSystemToolbar
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @State private var dismisser = DragDismissController()
    @State private var motion = PhotoBrowserMotion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let galleryExpansion: GalleryPhotoExpansion?
    private let initialPhotoID: UUID
    private let initialImage: UIImage?
    private let resolvedCapture: Photo?
    private let retryCapture: (() -> Void)?
    private let captureID: UUID?
    private let onSelectionChanged: (UUID) -> Void
    private let onClose: (() -> Void)?

    @State private var catalog: PhotoGalleryCatalog
    /// The pager, strip and return tile follow the same identity across deletions.
    @State private var currentPhotoID: UUID?
    /// 屏幕长边（点）× scale = 高分预览解码尺寸。@State + 一次性 init 避免每次 body re-eval 都
    /// `walk(connectedScenes)`（量小但能省就省，且确保 PagerImage 在所有 body 评估里看到稳定值）。
    @State private var previewMaxPixel: Int
    @State private var editor: PhotoEditorState?
    @State private var savedPoster: (id: UUID, image: UIImage)?
    @State private var tappedPoster: (id: UUID, revision: Int, image: UIImage)?
    @State private var preparingEditor = false
    @State private var isPreparingShare = false
    @State private var shareTask: Task<Void, Never>?
    @State private var isDeleting = false
    @State private var localDeletionID: UUID?
    @State private var reconciliationVersion = 0
    @State private var actionError: String?
    @State private var thumbWarmupTask: Task<Void, Never>?
    @State private var assetPreheat: AssetImageLoader.Preheat?
    @State private var isVisible = false
    @State private var limitsPreviewsToCurrent = false

    /// The thumbnail strip and the pager share one small, display-ready placeholder.
    static let placeholderMaxPixel = PhotoDetailImagePolicy.thumbnailMaxPixel

    /// 翻页/scrubber 触发的预热任务统一 debounce 这么久——快速连翻时只有最后一次落定才真正预热，
    /// 中间所有 cancel 掉的 Task 在 sleep 里就退出，省掉 TaskGroup 重建/调度开销。
    private static let preloadDebounceMs: UInt64 = 70

    /// Warm only the nearby strip, and release PhotoKit's previous preheat window.
    private static let preheatThumbnailRadius = PhotoDetailImagePolicy.thumbnailRadius

    init(photo: Photo, allPhotos: [Photo], initialImage: UIImage? = nil,
         onSelectionChanged: @escaping (UUID) -> Void = { _ in }, onClose: (() -> Void)? = nil) {
        self.init(photoID: photo.id, catalog: PhotoGalleryCatalog(allPhotos), initialImage: initialImage,
            galleryExpansion: nil, onSelectionChanged: onSelectionChanged, onClose: onClose)
    }

    init(photoID: UUID, catalog: PhotoGalleryCatalog, initialImage: UIImage?, galleryExpansion: GalleryPhotoExpansion?,
         resolvedCapture: Photo? = nil, retryCapture: (() -> Void)? = nil,
         onSelectionChanged: @escaping (UUID) -> Void, onClose: (() -> Void)?) {
        self.initialPhotoID = photoID
        self.initialImage = initialImage
        self.resolvedCapture = resolvedCapture
        self.retryCapture = retryCapture
        self.captureID = resolvedCapture.flatMap { $0.isDeleted ? nil : $0.id } ?? catalog.pending?.id
        self.onSelectionChanged = onSelectionChanged
        self.onClose = onClose
        self.galleryExpansion = galleryExpansion
        _catalog = State(initialValue: catalog)
        _currentPhotoID = State(initialValue: photoID)
        // 在 init 里一次性算 preview 解码尺寸——SwiftUI View init 是 @MainActor，可以直接读 screen。
        // 兜底 2556（iPhone 14 Pro 长边 × scale=3）防止 connectedScenes 早期返回空。
        let screen = currentScreen()
        let bounds = screen?.bounds ?? .zero
        let scale = screen?.scale ?? 3.0
        _previewMaxPixel = State(initialValue: PhotoDetailImagePolicy.previewMaxPixel(bounds: bounds, scale: scale))
    }

    private var currentIndex: Int {
        catalog.indexByID[currentPhotoID ?? initialPhotoID] ?? 0
    }

    private var currentPhoto: Photo? {
        currentPhotoID.flatMap { catalog[$0] }
    }

    private var currentPending: CapturePreview? {
        guard let pending = catalog.pending, pending.id == currentPhotoID else { return nil }
        return pending
    }

    private var deletionInProgress: Bool { isDeleting || dismisser.replacingPhoto }

    private var visiblePreviewIDs: Set<UUID> {
        guard isVisible, !motion.scrubbing, galleryExpansion?.phase != .opening, let currentPhotoID else { return [] }
        if limitsPreviewsToCurrent { return [currentPhotoID] }
        let range = PhotoDetailImagePolicy.previewRange(count: catalog.ids.count, currentIndex: currentIndex)
        return Set(catalog.ids[range])
    }

    var body: some View {
        presentation
        .allowsHitTesting((galleryExpansion?.phase ?? .viewing) == .viewing)
        .accessibilityHidden((galleryExpansion?.phase ?? .viewing) != .viewing)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) {
            if let editor { editor.cancel { self.editor = nil } } else { escape() }
        }
        .interactiveDismissDisabled(editor != nil)
        .onChange(of: dismisser.dragging) { _, dragging in
            if dragging { galleryExpansion?.prepareReturn(to: currentPhotoID) }
            else { galleryExpansion?.cancelReturn() }
        }
        .onAppear {
            isVisible = true
            Diagnostics.emit("photo_detail_open", id: currentPhotoID?.uuidString ?? "photo-detail",
                fields: "count=\(catalog.ids.count)")
            dismisser.onDismiss = escape
            if galleryExpansion == nil { reconcilePhotos() }
            schedulePreheat()
        }
        .onChange(of: resolvedCapture?.persistentModelID, initial: true) { _, _ in
            guard let pending = catalog.pending, let photo = resolvedCapture, !photo.isDeleted else { return }
            var rows = catalog.photos.filter { !$0.isDeleted && $0.id != photo.id }
            let index = rows.firstIndex { $0.timestamp > photo.timestamp } ?? rows.endIndex
            rows.insert(photo, at: index)
            catalog = PhotoGalleryCatalog(rows)
            if currentPhotoID == pending.id { currentPhotoID = photo.id }
            schedulePreheat()
        }
        .onChange(of: currentPhotoID) { _, _ in
            dismisser.informationScroll?.photoSelectionDidChange(to: currentPhotoID)
            editor = nil
            savedPoster = nil
            if tappedPoster?.id != currentPhotoID { tappedPoster = nil }
            if let currentPhotoID { onSelectionChanged(currentPhotoID) }
            limitsPreviewsToCurrent = false
            Diagnostics.emit("photo_detail_selection", id: currentPhotoID?.uuidString ?? "photo-detail")
            // Debounce strip preheat; page identity changes independently cancel obsolete previews.
            schedulePreheat()
        }
        .onChange(of: motion.scrubbing) { schedulePreheat() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { cancelPreheat() }
            if phase == .active { schedulePreheat() }
        }
        .onChange(of: galleryExpansion?.phase) { _, phase in
            if phase == .viewing { schedulePreheat() }
        }
        .onDisappear {
            isVisible = false
            dismisser.onDismiss = nil
            shareTask?.cancel()
            shareTask = nil
            cancelPreheat()
            ImageLoader.shared.clearPreviewCache()
            AssetImageLoader.shared.clearPreviewCache()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            limitsPreviewsToCurrent = true
            cancelPreheat()
            ImageLoader.shared.clearCache()
            AssetImageLoader.shared.clearCache()
        }
        // 视图存活期间的实时对账：reconcilePhotos 原本只在 onAppear 跑一次，详情页打开期间用户在
        // 「照片」app 删掉当前资产 → PhotoLibrarySync 剪掉索引行 → 快照数组里留下已删 @Model，
        // 渲染读其属性即崩。监听 reconcile 完成通知，把快照与底层数据重新对齐。
        .onReceive(NotificationCenter.default.publisher(for: .photoLibraryDidReconcile)) { _ in
            reconciliationVersion += 1
        }
        .task(id: reconciliationVersion, priority: .utility) {
            guard reconciliationVersion > 0 else { return }
            do {
                let snapshot = catalog
                let indexed = try await Self.indexedPhotos(snapshot.ids, in: modelContext.container)
                if !Task.isCancelled {
                    let removed = snapshot.items.compactMap { item -> UUID? in
                        guard case let .saved(id, _, modelID) = item, !indexed.contains(modelID) else { return nil }
                        return id
                    }
                    reconcilePhotos(removing: Set(removed))
                }
            } catch {
                if !Task.isCancelled { actionError = String(localized: "Photos could not be loaded. Please try again.") }
            }
        }
        .alert("Photo action failed", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: { Text(actionError ?? "") }
        .confirmationDialog("Delete this photo? This cannot be undone.", isPresented: Binding(
            get: { localDeletionID != nil }, set: { if !$0 { localDeletionID = nil } }
        ), titleVisibility: .visible) {
            Button("Delete photo", role: .destructive) {
                if let id = localDeletionID, id == currentPhotoID { deleteCurrentPhoto() }
                localDeletionID = nil
            }
        }
    }

    @ViewBuilder private var presentation: some View {
        if usesSystemToolbar, #available(iOS 27.1, *) {
            if galleryExpansion != nil {
                // The gallery stays mounted underneath the transition with its own bars intact.
                NavigationStack { systemViewer.containerBackground(.clear, for: .navigation) }
            } else {
                systemViewer
            }
        } else if galleryExpansion != nil { viewer }
        else {
            viewer.navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar, .bottomBar, .tabBar)
        }
    }

    private var systemViewer: some View {
        let viewing = (galleryExpansion?.phase ?? .viewing) == .viewing
        let showsBars = editor != nil || (viewing && !dismisser.dragging && (!dismisser.chromeHidden || dismisser.showingInfo))
        return viewer
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(showsBars ? .visible : .hidden, for: .navigationBar)
            .toolbar(showsBars && editor == nil ? .visible : .hidden, for: .bottomBar)
            .toolbar {
                if let editor {
                    photoEditorActions(editor).toolbarItems
                } else if viewing {
                    ToolbarItem(placement: .cancellationAction) {
                        let modal = galleryExpansion == nil
                        Button(action: escape) {
                            Label {
                                modal ? Text("Close") : Text("Back")
                            } icon: { Image(systemName: modal ? "xmark" : "chevron.backward") }
                        }
                        .accessibilityIdentifier("gallery.back")
                    }
                    ToolbarItem(placement: .principal) { photoDate }
                    ToolbarItem(placement: .primaryAction) {
                        Menu("More", systemImage: "ellipsis") { moreActions }
                            .accessibilityIdentifier("gallery.more")
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        shareButton
                        photoActions.disabled(dismisser.replacingPhoto)
                        deleteButton
                    }
                }
            }
    }

    private var viewer: some View {
        ZStack(alignment: .bottom) {
            if editor?.tool == .crop {
                Color(uiColor: PhotoCropCanvas.backdrop).ignoresSafeArea()
            } else {
                ZStack {
                    AppPageBackground(showsGradient: false)
                    if editor == nil { PhotoImmersiveBackground(controller: dismisser) }
                }
                    .ignoresSafeArea()
                    .modifier(PhotoDragBackdrop(controller: dismisser, expanded: galleryExpansion?.expanded ?? true))
            }
            PhotoInformationScroll(dismisser: dismisser,
                browsing: editor == nil && currentPhoto != nil && !dismisser.replacingPhoto, page: photoSurface,
                information: informationContent)
                .ignoresSafeArea()
                .opacity(galleryExpansion?.match == nil && (galleryExpansion?.expanded ?? true) ? 1 : 0)
            if let editor {
                editorControls(editor)
                    .id(ObjectIdentifier(editor))
                    .transition(.opacity)
            } else {
                detailControls.transition(.opacity)
            }
        }
        .statusBarHidden(editor?.tool == .crop || (editor == nil && (dismisser.chromeHidden || dismisser.showingInfo)))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: editor != nil)
    }

    @ViewBuilder private var informationContent: some View {
        if editor == nil, galleryExpansion?.phase != .opening, !motion.scrubbing, let photo = currentPhoto {
            PhotoInfoPanel(photo: photo, dismisser: dismisser)
                .id(photo.assetLocalIdentifier)
                .id(photo.id)
                .padding(.bottom, 84)
                .environment(\.modelContext, modelContext)
                .frame(maxHeight: .infinity, alignment: .top)
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    /// The full-screen pager stays fixed. Only its selected image fits the space between the controls.
    private func editorControls(_ editor: PhotoEditorState) -> some View {
        @Bindable var editor = editor
        return GeometryReader { geometry in
            let safeArea = geometry.safeAreaInsets
            let viewport = geometry.size
            let windowWidth = viewport.width + safeArea.leading + safeArea.trailing
            let windowHeight = viewport.height + safeArea.top + safeArea.bottom
            let isLeftToRight = layoutDirection == .leftToRight
            let division = geometry.displayDivision
            let roomy = division != nil || (viewport.width >= 620 && viewport.width > viewport.height)
            let expandedSideTools = UIDevice.current.userInterfaceIdiom == .phone && roomy
            let workspace = PhotoEditorWorkspaceGeometry(size: viewport, fold: division, roomy: roomy,
                expandedSideTools: expandedSideTools)
            PhotoEditorWorkspace(division: division, roomy: roomy, expandedSideTools: expandedSideTools) {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onGeometryChange(for: PhotoEditorState.Insets.self) { proxy in
                        let frame = proxy.frame(in: .named("photoEditorControls"))
                        let leading = isLeftToRight ? frame.minX : viewport.width - frame.maxX
                        let trailing = viewport.width - frame.width - leading
                        return .init(top: safeArea.top + frame.minY, bottom: safeArea.bottom + viewport.height - frame.maxY,
                            leading: safeArea.leading + leading, trailing: safeArea.trailing + trailing)
                    } action: { editor.insets = $0 }
                if usesSystemToolbar {
                    Color.clear.frame(height: 0).accessibilityHidden(true)
                } else {
                    editorActions(editor, compact: roomy || viewport.height < 450)
                        .frame(maxWidth: .infinity, minHeight: roomy ? 68 : nil, alignment: .top)
                }
                PhotoEditorView(editor: editor, onCancel: { self.editor = nil },
                    wallpaperRatio: min(windowWidth, windowHeight) / max(1, windowWidth, windowHeight),
                    roomyWorkspace: roomy, sideTools: workspace.sideTools)
            }
            .coordinateSpace(name: "photoEditorControls")
            .disabled(editor.saving)
        }
        .confirmationDialog("Discard photo edits?", isPresented: $editor.confirmingDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { self.editor = nil }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func photoEditorActions(_ editor: PhotoEditorState) -> PhotoEditorActions {
        PhotoEditorActions(editor: editor, onCancel: { self.editor = nil }) { poster in
            PhotoEditChanges.shared.didSave(assetID: editor.assetID)
            guard self.editor === editor else { return }
            if let currentPhotoID, let poster { savedPoster = (currentPhotoID, poster) }
            self.editor = nil
        }
    }

    private func editorActions(_ editor: PhotoEditorState, compact: Bool) -> some View {
        VStack(spacing: 0) {
            photoEditorActions(editor)
            if editor.tool == .crop {
                Button("Reset crop", action: editor.resetCrop)
                    .textCase(.uppercase)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(uiColor: PhotoAdjustmentSlider.Track.accent))
                    .frame(height: compact ? 24 : 44)
                    .opacity(editor.hasCropEdits ? 1 : 0)
                    .disabled(!editor.hasCropEdits)
                    .accessibilityHidden(!editor.hasCropEdits)
                    .accessibilityIdentifier("editor.crop.reset")
            }
        }
    }

    private var detailControls: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                if !usesSystemToolbar { detailHeader }
                if currentPhoto?.isLivePhoto ?? currentPending?.isLivePhoto ?? false {
                    LiveBadge()
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 16)
            .modifier(PhotoInformationChrome(controller: dismisser, travel: -8))
            Spacer()
            strip.modifier(PhotoInformationChrome(controller: dismisser, travel: 16))
            if !usesSystemToolbar {
                HStack { bottomActions }
                    .labelStyle(.iconOnly)
                    .modifier(GalleryButtonStyle())
                    .frame(minHeight: 44)
                    .padding(.horizontal, 26)
                    .pageContentWidth(PageLayout.cameraControlsWidth)
            }
        }
        .padding(.bottom, usesSystemToolbar ? 0 : -6)
        .background(alignment: .bottom) { controlGradient }
        .modifier(GalleryControlsVisibility(controller: dismisser,
            viewing: (galleryExpansion?.phase ?? .viewing) == .viewing))
    }

    private var detailHeader: some View {
        ZStack {
            if currentPhoto != nil || (currentPending != nil && retryCapture != nil) {
                photoDate.frame(minWidth: 132, minHeight: 36).padding(.horizontal, 10).cameraControlSurface()
            }
            HStack {
                detailBackButton
                Spacer()
                Menu { moreActions } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .cameraControlSurface()
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .menuStyle(.button)
                .accessibilityLabel("More")
                .accessibilityIdentifier("gallery.more")
            }
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
    }

    @ViewBuilder private var moreActions: some View {
        if let retryCapture, currentPending != nil {
            Section("Saving paused") {
                Button("Retry", systemImage: "arrow.clockwise", action: retryCapture)
            }
        }
        Button(action: { shareCurrentPhoto(copying: true) }) { Label("Copy", systemImage: "doc.on.doc") }
            .disabled(isPreparingShare || deletionInProgress || currentPhoto == nil)
        Button(action: { dismisser.setInformationVisible(true) }) { Label("Photo information", systemImage: "info.circle") }
            .disabled(dismisser.replacingPhoto || currentPhoto == nil)
        Button(role: .destructive, action: requestDeletion) { Label("Delete", systemImage: "trash") }
            .disabled(deletionInProgress || currentPhoto == nil)
    }

    private var detailBackButton: some View {
        let isModal = galleryExpansion == nil
        return Button(action: close) {
            let icon = Image(systemName: isModal ? "xmark" : "chevron.backward")
                .font(.system(size: isModal ? 17 : 21, weight: isModal ? .semibold : .medium))
                .frame(width: NavigationBackMetrics.diameter, height: NavigationBackMetrics.diameter)
                .contentShape([.interaction, .accessibility], .rect)
            if #available(iOS 26.0, *) {
                icon.glassEffect(.regular.interactive(), in: .circle)
            } else {
                icon.legacyGlassSurface(Circle(), material: .regular)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isModal ? Text("Close") : Text("Back"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { close() }
        .accessibilityIdentifier("gallery.back")
    }

    private var photoSurface: some View {
        let previewIDs = visiblePreviewIDs
        return ZStack {
            if !catalog.items.isEmpty {
                PhotoBrowserTrack(style: .pages, motion: motion, catalog: catalog, selection: $currentPhotoID,
                    previewIDs: previewIDs, editingID: editor?.assetID, capturePoster: captureID == nil ? nil : initialImage) {
                    (cell: PhotoPageCell, item, selected) in
                    let photo = item.photo
                    let revision = photo.map { PhotoEditChanges.shared[$0] } ?? 0
                    let isCapture = item.id == captureID
                    cell.display(PagerImage(photo: photo, isCurrent: selected,
                        loadsPreview: previewIDs.contains(item.id), previewMaxPixel: previewMaxPixel,
                        dismisser: dismisser, initialImage: poster(for: item.id, revision: revision),
                        editor: selected ? editor : nil, developingID: isCapture ? item.id : nil,
                        pendingLivePhoto: isCapture && catalog.pending?.isLivePhoto == true),
                        id: item.id, revision: revision)
                }
                .ignoresSafeArea()
            }
            if currentPending != nil, retryCapture == nil {
                ProgressView()
                    .tint(.white)
                    .padding(12)
                    .background(.black.opacity(0.65), in: .circle)
                    .accessibilityLabel("Saving…")
                    .allowsHitTesting(false)
            }
        }
    }

    private func poster(for id: UUID, revision: Int) -> UIImage? {
        if let savedPoster, savedPoster.id == id { return savedPoster.image }
        if id == captureID, revision == 0 { return initialImage }
        if let tappedPoster, tappedPoster.id == id, tappedPoster.revision == revision { return tappedPoster.image }
        return id == initialPhotoID && revision == 0 ? initialImage : nil
    }

    private var controlGradient: some View {
        LinearGradient(colors: [.clear, Color(uiColor: .systemBackground).opacity(0.45)],
            startPoint: .top, endPoint: .bottom)
            .frame(height: 150)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
    }

    private var strip: some View {
        PhotoScrubber(motion: motion, catalog: catalog, currentPhotoID: $currentPhotoID,
            loadsThumbnails: galleryExpansion?.phase != .opening) { id, revision, image in
            tappedPoster = (id, revision, image)
        }
            .padding(.horizontal, 18)
            .padding(.bottom, 8)
            .allowsHitTesting(!dismisser.replacingPhoto)
            .accessibilityHidden(dismisser.replacingPhoto)
    }

    private func escape() {
        if dismisser.showingInfo { dismisser.setInformationVisible(false) }
        else { close() }
    }

    private func close() {
        if let galleryExpansion, let onClose {
            galleryExpansion.close(photoID: dismisser.replacingPhoto ? nil : currentPhotoID, viewport: dismisser.currentViewport,
                reduceMotion: reduceMotion, completion: onClose)
        } else if let onClose { onClose() }
        else { dismiss() }
    }

    // MARK: - Loading

    /// Debounce strip preheat so rapid paging cancels work before it reaches a decoder.
    /// 不收 index 入参——sleep 唤醒后总是用最新的 `currentIndex`，避免捕获过期快照。
    private func schedulePreheat() {
        cancelPreheat()
        guard isVisible, galleryExpansion?.phase != .opening, !motion.scrubbing else { return }
        let placeholder = Self.placeholderMaxPixel

        thumbWarmupTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.preloadDebounceMs * 1_000_000)
            if Task.isCancelled { return }
            let ordered = orderedByDistance(from: currentIndex, radius: Self.preheatThumbnailRadius)
            // 资产路径：批量 PHCachingImageManager 预取（idle 后台预解码）；遗留路径：节流解码。
            var assetIDs: [String] = []
            var legacy: [Photo] = []
            for photo in ordered where !photo.isDeleted {
                if let aid = photo.assetLocalIdentifier { assetIDs.append(aid) }
                else { legacy.append(photo) }
            }
            if !assetIDs.isEmpty {
                let window = await AssetImageLoader.shared.startCaching(ids: assetIDs, maxPixel: placeholder)
                if Task.isCancelled { window?.stop(); return }
                assetPreheat = window
            }
            // Read a legacy blob only after its cached thumbnail misses, one neighbour
            // at a time. Keep speculative decoding behind the visible page's requests.
            for photo in legacy {
                if Task.isCancelled { break }
                _ = await PhotoImage.thumbnail(for: photo, maxPixel: placeholder)
            }
        }

        // PagerImage owns the current/adjacent preview demand. A second preloader
        // would duplicate PhotoKit's high-resolution requests for those same pages.
    }

    private func cancelPreheat() {
        thumbWarmupTask?.cancel()
        thumbWarmupTask = nil
        assetPreheat?.stop()
        assetPreheat = nil
    }

    /// 当前页向两侧交替展开的 Photo 列表，最多到 ±radius——预热只关心邻近页，不走整册。
    private func orderedByDistance(from index: Int, radius: Int) -> [Photo] {
        var result: [Photo] = []
        let count = catalog.items.count
        let maxD = min(radius, count)
        result.reserveCapacity(min(2 * radius + 1, count))
        for d in 0...maxD {
            if d == 0 {
                if catalog.items.indices.contains(index), let photo = catalog.items[index].photo { result.append(photo) }
            } else {
                let right = index + d
                let left = index - d
                if catalog.items.indices.contains(right), let photo = catalog.items[right].photo { result.append(photo) }
                if catalog.items.indices.contains(left), let photo = catalog.items[left].photo { result.append(photo) }
            }
        }
        return result
    }

    // MARK: - Toolbars

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    @ViewBuilder private var photoDate: some View {
        if currentPending != nil, retryCapture != nil {
            Text("Saving paused").font(.footnote.weight(.semibold))
        } else if let date = currentPhoto?.timestamp {
            VStack(spacing: 0) {
                Text(verbatim: Self.dateFormatter.string(from: date))
                    .font(.subheadline.weight(.semibold))
                Text(date, style: .time).font(.caption2).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    struct ToolbarActionLabel: View {
        let systemImage: String
        let isWorking: Bool

        var body: some View {
            Image(systemName: systemImage)
                .opacity(isWorking ? 0 : 1)
                .overlay {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    }
                }
        }
    }

    private var shareButton: some View {
        Button(action: { shareCurrentPhoto() }) {
            Label { Text("Share this photo") } icon: {
                ToolbarActionLabel(systemImage: "square.and.arrow.up", isWorking: isPreparingShare)
            }
        }
        .disabled(isPreparingShare || deletionInProgress || currentPhoto == nil)
    }

    @ViewBuilder private var photoActions: some View {
        let id = motion.scrubbing || galleryExpansion?.phase == .opening ? nil : currentPhoto?.assetLocalIdentifier
        PhotoFavoriteButton(assetID: id) { actionError = $0 }
            .id(id)
        Button("Photo information", systemImage: dismisser.showingInfo ? "info.circle.fill" : "info.circle") {
            let visible = dismisser.informationScroll?.revealDestination ?? dismisser.showingInfo
            dismisser.setInformationVisible(!visible)
        }
        .disabled(currentPhoto == nil)
        .accessibilityAddTraits(dismisser.showingInfo ? .isSelected : [])
        Button(action: openEditor) {
            Label { Text("Edit photo") } icon: {
                ToolbarActionLabel(systemImage: "slider.horizontal.3", isWorking: preparingEditor)
            }
        }
        .disabled(isDeleting || preparingEditor || currentPhoto == nil)
    }

    private var deleteButton: some View {
        Button(role: .destructive, action: requestDeletion) {
            Label { Text("Delete this photo") } icon: {
                ToolbarActionLabel(systemImage: "trash", isWorking: deletionInProgress)
            }
        }
        .disabled(deletionInProgress || isPreparingShare || currentPhoto == nil)
    }

    @ViewBuilder private var bottomActions: some View {
        shareButton
        Spacer()
        HStack(spacing: 0) { photoActions }
            .buttonStyle(GalleryGroupedButtonStyle())
            .cameraControlSurface()
            .disabled(dismisser.replacingPhoto)
        Spacer()
        deleteButton
    }

    private func requestDeletion() {
        if let photo = currentPhoto, photo.assetLocalIdentifier == nil { localDeletionID = photo.id }
        else { deleteCurrentPhoto() }
    }

    private func openEditor() {
        guard let photo = currentPhoto else { return }
        if let id = photo.assetLocalIdentifier {
            dismisser.informationScroll?.reveal(false, animated: false)
            editor = PhotoEditorState(assetID: id)
            return
        }
        // Legacy and recovery rows become editable once the existing migration has committed.
        let selectedID = photo.id
        preparingEditor = true
        Task {
            defer { preparingEditor = false }
            do {
                try await PhotoLibrary.ensureAuthorized()
                await PhotoLibrarySync.shared.reconcile(container: modelContext.container)
                guard isVisible, currentPhotoID == selectedID else { return }
                let descriptor = FetchDescriptor<Photo>(predicate: #Predicate { $0.id == selectedID })
                guard let id = try ModelContext(modelContext.container).fetch(descriptor).first?.assetLocalIdentifier
                else { throw PhotoEditError.unavailable }
                dismisser.informationScroll?.reveal(false, animated: false)
                editor = PhotoEditorState(assetID: id)
            } catch {
                if isVisible, currentPhotoID == selectedID { actionError = error.localizedDescription }
            }
        }
    }

    // MARK: - Actions

    @concurrent private static func indexedPhotos(_ ids: [UUID], in container: ModelContainer) async throws -> Set<PersistentIdentifier> {
        let context = ModelContext(container)
        return Set(try context.fetchIdentifiers(FetchDescriptor<Photo>(predicate: #Predicate { ids.contains($0.id) })))
    }

    /// 与底层数据对账：剔除快照里已被删除 / 失效的 Photo（跨视图删除、状态恢复会留下 stale 引用，
    /// 渲染时访问其属性会崩）。保持相邻位置，整册皆空则退出。
    private func reconcilePhotos(removing removedIDs: Set<UUID> = []) {
        guard galleryExpansion?.phase != .closing else { return }
        let live = catalog.items.compactMap { item -> Photo? in
            guard case let .saved(id, photo, _) = item, !removedIDs.contains(id),
                  !photo.isDeleted, photo.modelContext != nil else { return nil }
            return photo
        }
        guard live.count != catalog.photos.count || catalog.items.isEmpty else { return }
        let updated = PhotoGalleryCatalog(live, pending: catalog.pending)
        let selection = PhotoDetailSelectionPolicy.selection(current: currentPhotoID,
            previousIDs: catalog.ids, remainingIDs: updated.ids)
        if let currentPhotoID, selection != currentPhotoID {
            dismisser.informationScroll?.preparePhotoReplacement(removing: currentPhotoID, selecting: selection)
        }
        catalog = updated
        currentPhotoID = selection
        if selection == nil { close() }
        else { schedulePreheat() }
    }

    /// 分享当前照片：异步导出全分辨率原图临时文件后，从最顶层 VC present 系统分享面板。
    private func shareCurrentPhoto(copying: Bool = false) {
        guard !isPreparingShare, let photo = currentPhoto else { return }
        let photoID = photo.id
        isPreparingShare = true
        shareTask = Task { @MainActor in
            defer { isPreparingShare = false }
            guard let url = await PhotoShareExporter.export(photo) else {
                if !Task.isCancelled, isVisible {
                    actionError = String(localized: "This photo could not be shared. Please try again.")
                }
                return
            }
            guard !Task.isCancelled, isVisible else {
                ShareExportDirectory.application.remove(files: [url])
                return
            }
            if copying {
                defer { ShareExportDirectory.application.remove(files: [url]) }
                do {
                    let data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
                    guard !Task.isCancelled, isVisible else { return }
                    UIPasteboard.general.setData(data, forPasteboardType: UTType.jpeg.identifier)
                } catch { actionError = error.localizedDescription }
                return
            }
            SharePresenter.present([url])   // [URL]，包成图片 NSItemProvider 后呈现
            Log.gallery.info("photo_shared id=\(photoID.uuidString, privacy: .public)")
        }
    }

    private func deleteCurrentPhoto() {
        guard !deletionInProgress, let photoToDelete = currentPhoto else { return }
        isDeleting = true
        let deletedId = photoToDelete.id
        let assetID = photoToDelete.assetLocalIdentifier
        let container = modelContext.container
        let pipeline = CapturePipeline.shared

        // 真相源在系统相册：先 PHAsset 删除（系统弹原生确认）。用户确认 → 更新 UI + 删索引行；
        // 取消 → 抛错，照片原样保留（不做乐观移除，避免删失败后照片"复活"闪烁）。
        Task { @MainActor in
            defer { isDeleting = false }
            do {
                guard let removedIDs = try await PhotoDeletionService(container: container, pipeline: pipeline)
                    .delete(rowIDs: [deletedId], assetIDs: assetID.map { [$0] } ?? [], beforeIndexDeletion: {
                        guard isVisible, galleryExpansion?.phase != .closing, currentPhotoID == deletedId else { return }
                        dismisser.informationScroll?.holdPhotoFrame(for: deletedId)
                    }) else {
                    actionError = pipeline.lastError ?? String(localized: "Please wait for these photos to finish saving before deleting them.")
                    return
                }
                if isVisible { reconcilePhotos(removing: removedIDs.union([deletedId])) }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                Log.save.info("photo_deleted id=\(deletedId.uuidString, privacy: .public)")
            } catch {
                dismisser.informationScroll?.cancelPhotoRemoval(for: deletedId)
                Log.save.info("photo_delete_cancelled_or_failed id=\(deletedId.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                let photosError = error as NSError
                if photosError.domain != PHPhotosErrorDomain || photosError.code != PHPhotosError.Code.userCancelled.rawValue {
                    actionError = error.localizedDescription
                }
            }
        }
    }
}

private struct LiveBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "livephoto")
            Text("LIVE")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .legacyGlassSurface(Capsule(), material: .regular)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live Photo")
    }
}

// Read the continuous gesture only where it changes a composited property.
private struct PhotoImmersiveBackground: View {
    let controller: DragDismissController

    var body: some View {
        Color.black.opacity(controller.chromeHidden ? 1 - controller.informationProgress : 0)
    }
}

private struct PhotoDragBackdrop: ViewModifier {
    let controller: DragDismissController
    let expanded: Bool

    func body(content: Content) -> some View {
        content.opacity(expanded ? 1 - min(1, controller.translation / 240) * 0.85 : 0)
    }
}

/// Keep the controls mounted. Changing opacity never changes the image viewport or the tab bar.
private struct GalleryControlsVisibility: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: DragDismissController
    let viewing: Bool

    func body(content: Content) -> some View {
        let visibility = controller.chromeHidden ? controller.informationProgress : 1
        let visible = viewing && visibility > 0
        content
            .opacity(viewing ? visibility * (1 - min(1, controller.translation / 100)) : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: viewing)
            .allowsHitTesting(visible && !controller.dragging)
            .accessibilityHidden(!visible || controller.dragging)
    }
}

private struct PhotoInformationChrome: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: DragDismissController
    let travel: CGFloat

    func body(content: Content) -> some View {
        let progress = controller.informationProgress
        content
            .opacity(controller.chromeHidden ? 0 : 1 - progress)
            .offset(y: reduceMotion ? 0 : travel * progress)
            .allowsHitTesting(!controller.showingInfo)
            .accessibilityHidden(controller.showingInfo)
    }
}

private struct GalleryButtonStyle: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                content.buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
            }
        } else {
            content.buttonStyle(GalleryLegacyButtonStyle())
        }
    }
}

private struct GalleryLegacyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 44, height: 44)
            .legacyGlassSurface(Circle(), material: .regular)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

private struct GalleryGroupedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 21))
            .frame(width: 48, height: 46)
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}
