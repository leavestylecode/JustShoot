import SwiftUI
import SwiftData
import UIKit

struct RecentPhotoThumbnail {
    let id: UUID
    let image: UIImage?
    var captureDate: Date = .distantPast
    var captureID: UUID?
}

/// A presentation uses one committed snapshot, rather than reading a changing @Query in a sheet.
struct RecentPhotoPresentation: Identifiable {
    let id = UUID()
    let startPhoto: Photo
    let photos: [Photo]

    @MainActor
    static func load(in context: ModelContext, startingAt photoID: UUID? = nil) throws -> Self? {
        // A pending preview probes only its own row until it commits. Do not fetch
        // the entire library on each unrelated capture-completion notification.
        if let photoID {
            var match = FetchDescriptor<Photo>(predicate: #Predicate { $0.id == photoID })
            match.fetchLimit = 1
            guard try context.fetch(match).contains(where: { !$0.isDeleted }) else { return nil }
        }
        let descriptor = FetchDescriptor<Photo>(
            sortBy: [SortDescriptor(\Photo.timestamp)])
        let photos = try context.fetch(descriptor).filter { !$0.isDeleted }
        let selection: Photo?
        if let photoID { selection = photos.first { $0.id == photoID } }
        else { selection = photos.last }
        guard let selected = selection else { return nil }
        return Self(startPhoto: selected, photos: photos)
    }

    @MainActor
    static func latest(in context: ModelContext) throws -> Photo? {
        try context.fetch(latestDescriptor()).first
    }

    static func latestDescriptor() -> FetchDescriptor<Photo> {
        var descriptor = FetchDescriptor<Photo>(
            sortBy: [SortDescriptor(\Photo.timestamp, order: .reverse)])
        descriptor.fetchLimit = 1
        return descriptor
    }
}

// MARK: - 左下角最近照片 badge
/// 拍摄页只观察全部拍摄记录中最新一张的索引，切换胶片不会清空或重载缩略图。
///
/// Hint carries the committed photo ID as well as its thumbnail. @Query drives refreshes;
/// tapping fetches a committed snapshot so a just-finished capture opens before @Query catches up.
struct RecentPhotosBadge: View {
    static let cornerRadius: CGFloat = 8
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Binding var lastThumbnailHint: RecentPhotoThumbnail?
    let pendingPreview: CapturePreview?
    let isShutterBusy: Bool
    let isProcessing: Bool
    let controlRotationAngle: Angle
    let orientation: UIDeviceOrientation
    let reduceMotion: Bool
    var onPresentationChanged: (Bool) -> Void = { _ in }

    @Query private var photos: [Photo]
    @Environment(\.modelContext) private var modelContext
    @State private var selectedReview: RecentPhotoReview?
    @State private var thumbnailRevision = 0
    @State private var openError: String?

    private struct ThumbnailRequest: Hashable {
        let revision: Int
        let photoID: UUID?
    }

    private var currentHint: RecentPhotoThumbnail? {
        guard let hint = lastThumbnailHint,
              photos.first.map({ hint.captureDate >= $0.timestamp }) ?? true else { return nil }
        return hint
    }

    private static let thumbnailMaxPixel = CapturePreviewRenderer.badgePixel
    private var badgeSize: CGFloat { sizeClass == .regular ? 56 : 46 }

    init(
        lastThumbnailHint: Binding<RecentPhotoThumbnail?>,
        pendingPreview: CapturePreview? = nil,
        isShutterBusy: Bool,
        isProcessing: Bool,
        controlRotationAngle: Angle,
        orientation: UIDeviceOrientation,
        reduceMotion: Bool = false,
        onPresentationChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self._lastThumbnailHint = lastThumbnailHint
        self.pendingPreview = pendingPreview
        self.isShutterBusy = isShutterBusy
        self.isProcessing = isProcessing
        self.controlRotationAngle = controlRotationAngle
        self.orientation = orientation
        self.reduceMotion = reduceMotion
        self.onPresentationChanged = onPresentationChanged
        _photos = Query(RecentPhotoPresentation.latestDescriptor())
    }

    var body: some View {
        let hint = currentHint
        let thumbnail = pendingPreview?.image ?? hint?.image
        let thumbnailID = pendingPreview?.id ?? hint?.captureID ?? hint?.id
        let isDeveloping = pendingPreview != nil && isProcessing
        return Button { openRecentPhotos() } label: {
            ZStack {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: badgeSize, height: badgeSize)
                        .clipped()
                        .contentTransition(.opacity)
                        .saturation(isDeveloping ? 0.82 : 1)
                        .contrast(isDeveloping ? 0.92 : 1)
                        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: pendingPreview?.id)
                        .id(thumbnailID)
                        .transition(.opacity)
                } else {
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .fill(AppSurfaceMaterial.ultraThin)
                        .frame(width: badgeSize, height: badgeSize)
                        .overlay {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: thumbnailID)
            .rotationEffect(controlRotationAngle)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30), value: orientation)
            .frame(width: badgeSize, height: badgeSize)
            .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.recentPhoto: $0] }
        }
        .buttonStyle(ThumbnailButtonStyle())
        .onChange(of: pendingPreview?.id) { _, id in
            if let id { DiagnosticTrace(id: id.uuidString).event("capture_badge_displayed") }
        }
        .accessibilityLabel("Most recent photo")
        .accessibilityValue(isProcessing ? Text("Saving…") : Text(""))
        .accessibilityHint(pendingPreview != nil ? Text("Preview while saving")
            : photos.isEmpty && currentHint == nil ? Text("No photos yet") : Text("Open larger view"))
        // 仅在快门 race 窗口禁用，让详情页可以在后处理进行中正常打开历史照片。
        .disabled((photos.isEmpty && currentHint == nil && pendingPreview == nil) || isShutterBusy)
        .task(id: ThumbnailRequest(revision: thumbnailRevision, photoID: photos.first?.id)) {
            await loadFromQuery()
        }
        .fullScreenCover(item: $selectedReview, onDismiss: {
            onPresentationChanged(false)
            thumbnailRevision += 1
        }) { review in
            PhotoReviewNavigation(onClose: { selectedReview = nil }) {
                switch review {
                case let .saved(payload, image):
                    PhotoDetailView(photo: payload.startPhoto, allPhotos: payload.photos,
                        initialImage: image, onClose: { selectedReview = nil })
                case let .pending(preview):
                    CapturePreviewReview(preview: preview, onClose: { selectedReview = nil })
                }
            }
        }
        .alert("Unable to open photos", isPresented: Binding(
            get: { openError != nil }, set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) { openError = nil }
        } message: { Text(openError ?? "") }
    }

    @MainActor
    private func openRecentPhotos() {
        guard selectedReview == nil else { return }
        if let preview = pendingPreview {
            // The pending path opens instantly; without this event the cover is invisible in logs.
            DiagnosticTrace(id: preview.id.uuidString).event("recent_photos_open_requested",
                "pending=true has_indexed_photo=\(!photos.isEmpty)")
            onPresentationChanged(true)
            selectedReview = .pending(preview)
            return
        }
        let trace = DiagnosticTrace(id: currentHint?.id.uuidString ?? "recent-photos")
        trace.event("recent_photos_open_requested", "has_indexed_photo=\(!photos.isEmpty) has_hint=\(currentHint != nil)")
        do {
            // CaptureCompletion is emitted after the index commit, before @Query necessarily
            // observes it. Fetch on tap so the newly displayed thumbnail opens the new photo.
            guard let payload = try RecentPhotoPresentation.load(in: modelContext) else {
                lastThumbnailHint = nil
                trace.event("recent_photos_open_failed", "reason=no_indexed_photos")
                openError = String(localized: "No saved photos are available yet. Please try again.")
                return
            }
            let image = currentHint?.id == payload.startPhoto.id ? currentHint?.image : nil
            onPresentationChanged(true)
            selectedReview = .saved(payload, image)
            trace.event("recent_photos_open_ready", "count=\(payload.photos.count) selected=\(payload.startPhoto.id)")
        } catch {
            trace.event("recent_photos_open_failed", Diagnostics.errorFields(error))
            openError = String(localized: "Photos could not be loaded. Please try again.")
        }
    }

    @MainActor
    private func loadFromQuery() async {
        let previousHintID = lastThumbnailHint?.id
        do {
            guard let photo = try RecentPhotoPresentation.latest(in: modelContext) else {
                lastThumbnailHint = nil
                return
            }
            if currentHint?.id == photo.id, currentHint?.image != nil { return }
            let thumb = await PhotoImage.thumbnail(for: photo, maxPixel: Self.thumbnailMaxPixel)
            guard !Task.isCancelled, !photo.isDeleted, lastThumbnailHint?.id == previousHintID else { return }
            lastThumbnailHint = RecentPhotoThumbnail(id: photo.id, image: thumb, captureDate: photo.timestamp)
        } catch {
            Diagnostics.emit("recent_thumbnail_failed", fields: Diagnostics.errorFields(error))
        }
    }
}

enum RecentPhotoReview: Identifiable {
    case saved(RecentPhotoPresentation, UIImage?)
    case pending(CapturePreview)

    var id: UUID {
        switch self {
        case let .saved(presentation, _): presentation.id
        case let .pending(preview): preview.id
        }
    }
}

/// The provisional image stays out of Photos/SwiftData. Only its own completion
/// can replace it, and browsing saved photos must not be interrupted by later saves.
/// While the durable pipeline works the preview stays fully interactive (pinch zoom,
/// pull-down dismiss); a bottom capsule reports the live stage so the wait reads as
/// motion instead of a stuck spinner.
struct CapturePreviewReview: View {
    let preview: CapturePreview
    var slowThreshold: TimeInterval = 45
    let onClose: () -> Void
    @ObservedObject private var pipeline: CapturePipeline
    @Environment(\.modelContext) private var modelContext
    @Query(RecentPhotoPresentation.latestDescriptor()) private var latestPhotos: [Photo]
    @State private var saved: RecentPhotoPresentation?
    @State private var initialImage: UIImage?
    @State private var reviewImage: UIImage?
    @State private var openError: String?
    @State private var isRetrying = false
    @State private var showsSlowNotice = false
    @State private var dismisser = DragDismissController()

    init(preview: CapturePreview, slowThreshold: TimeInterval = 45,
         pipeline: CapturePipeline = .shared, onClose: @escaping () -> Void) {
        self.preview = preview
        self.slowThreshold = slowThreshold
        self.pipeline = pipeline
        self.onClose = onClose
    }

    var body: some View {
        Group {
            if let saved {
                PhotoDetailView(photo: saved.startPhoto, allPhotos: saved.photos,
                    initialImage: initialImage, onClose: onClose)
            } else {
                ZStack {
                    AppPageBackground(showsGradient: false)
                    ZoomablePhotoView(image: reviewImage ?? preview.image, isCurrent: true, dismisser: dismisser)
                        .accessibilityLabel("Photo preview")
                    savingOverlay
                }
                .onAppear { dismisser.onDismiss = onClose }
                .task(id: preview.id) {
                    if max(preview.image.size.width, preview.image.size.height) <= CGFloat(CapturePreviewRenderer.badgePixel) {
                        reviewImage = await pipeline.reviewImage(for: preview.id)
                    }
                }
                .task(id: preview.id) { await watchSlowSave() }
            }
        }
        .onReceive(pipeline.$lastCompletion, perform: loadCommittedPhoto)
        .alert("Unable to open photos", isPresented: Binding(
            get: { openError != nil }, set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) { openError = nil }
        } message: { Text(openError ?? "") }
    }

    @ViewBuilder
    private var savingOverlay: some View {
        VStack(spacing: 12) {
            Spacer()
            if pipeline.isProcessing(preview.id) || isRetrying {
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .accessibilityHidden(true)
                        phaseText.font(.footnote.weight(.medium))
                    }
                    if showsSlowNotice {
                        Text("You can close this preview while saving.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
            } else {
                HStack(spacing: 12) {
                    Text("Saving paused")
                    Button("Retry") {
                        isRetrying = true
                        Task { @MainActor in
                            defer { isRetrying = false }
                            loadCommittedPhoto(pipeline.lastCompletion)
                            if saved == nil { await pipeline.retryPending() }
                            loadCommittedPhoto(pipeline.lastCompletion)
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 6)
                .background(.black.opacity(0.65), in: Capsule())
            }
            if !latestPhotos.isEmpty {
                Button("All Photos", systemImage: "photo.stack") { openSavedPhotos() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(.bottom, 24)
    }

    private var phaseText: Text {
        switch pipeline.phases[preview.id] {
        case .preparing: Text("Preparing…")
        case .rendering: Text("Rendering…")
        case .saving, nil: Text("Saving…")
        }
    }

    /// A save wedged behind a slow Photos transaction should not read as a frozen app.
    private func watchSlowSave() async {
        guard slowThreshold > 0 else { return }
        do { try await Task.sleep(for: .seconds(slowThreshold)) } catch { return }
        guard saved == nil, pipeline.isProcessing(preview.id) else { return }
        showsSlowNotice = true
        Diagnostics.emit("recent_photos_pending_slow", id: preview.id.uuidString,
            fields: "threshold_s=\(Int(slowThreshold))")
    }

    private func openSavedPhotos() {
        do {
            saved = try RecentPhotoPresentation.load(in: modelContext)
            initialImage = nil
            if saved == nil { openError = String(localized: "No saved photos are available yet. Please try again.") }
        } catch {
            openError = String(localized: "Photos could not be loaded. Please try again.")
        }
    }

    private func loadCommittedPhoto(_ completion: CaptureCompletion?) {
        guard saved == nil else { return }
        // The publisher may already hold a later capture when this cover first appears.
        // Try the preview's durable identity as well as its matching completion's row ID.
        let photoID = completion?.captureID == preview.id ? completion?.id : preview.id
        do {
            saved = try RecentPhotoPresentation.load(in: modelContext, startingAt: photoID)
            if saved != nil { initialImage = reviewImage ?? preview.image }
            else if completion?.captureID == preview.id {
                openError = String(localized: "Photos could not be loaded. Please try again.")
            }
        } catch {
            openError = String(localized: "Photos could not be loaded. Please try again.")
        }
    }
}

extension EnvironmentValues {
    @Entry var photoReviewColorScheme: ColorScheme? = nil
}

/// Keep the surrounding app appearance available to photo review inside the camera.
struct CameraColorScheme: ViewModifier {
    @Environment(\.colorScheme) private var appScheme
    let scheme: ColorScheme

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, scheme)
            .environment(\.photoReviewColorScheme, appScheme)
    }
}

/// Photo review is an app page even when it is opened over a separately themed camera.
struct PhotoReviewNavigation<Content: View>: View {
    @Environment(\.photoReviewColorScheme) private var appScheme
    @Environment(\.colorScheme) private var inheritedScheme
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.automatic
    let onClose: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack {
            content.toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onClose) {
                        Image(systemName: "xmark").fontWeight(.semibold).toolbarControlSurface()
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .tint(.primary)
        // The camera controls can be disabled while Photos dismisses its confirmation
        // and the covered viewfinder waits for a frame. The review owns its controls.
        .environment(\.isEnabled, true)
        .environment(\.colorScheme, appearance.scheme ?? appScheme ?? inheritedScheme)
    }
}
