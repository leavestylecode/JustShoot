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
    @Environment(\.displayScale) private var displayScale
    @Binding var lastThumbnailHint: RecentPhotoThumbnail?
    let pendingPreview: CapturePreview?
    let heldThumbnail: RecentPhotoThumbnail?
    let isShutterBusy: Bool
    let isProcessing: Bool
    let controlRotationAngle: Angle
    let orientation: UIDeviceOrientation
    let reduceMotion: Bool
    private let pageSize: CGSize?
    var onPresentationChanged: (Bool) -> Void = { _ in }

    @Query private var photos: [Photo]
    @Environment(\.modelContext) private var modelContext
    @State private var selectedReview: RecentPhotoReview?
    @State private var thumbnailRevision = 0
    @State private var openError: String?
    @State private var pagePreview: (id: UUID, image: UIImage)?

    private struct ThumbnailRequest: Hashable {
        let revision: Int
        let photoID: UUID?
        let pagePixels: Int?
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
        heldThumbnail: RecentPhotoThumbnail? = nil,
        isShutterBusy: Bool,
        isProcessing: Bool,
        controlRotationAngle: Angle,
        orientation: UIDeviceOrientation,
        reduceMotion: Bool = false,
        pageSize: CGSize? = nil,
        onPresentationChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self._lastThumbnailHint = lastThumbnailHint
        self.pendingPreview = pendingPreview
        self.heldThumbnail = heldThumbnail
        self.isShutterBusy = isShutterBusy
        self.isProcessing = isProcessing
        self.controlRotationAngle = controlRotationAngle
        self.orientation = orientation
        self.reduceMotion = reduceMotion
        self.pageSize = pageSize
        self.onPresentationChanged = onPresentationChanged
        _photos = Query(RecentPhotoPresentation.latestDescriptor())
    }

    var body: some View {
        let hint = currentHint
        let visiblePendingID = heldThumbnail == nil ? pendingPreview?.id : nil
        let thumbnail = heldThumbnail == nil ? pendingPreview?.image ?? hint?.image : heldThumbnail?.image
        let thumbnailID = heldThumbnail.map { $0.captureID ?? $0.id } ?? pendingPreview?.id ?? hint?.captureID ?? hint?.id
        let isDeveloping = visiblePendingID != nil && isProcessing
        let pagePixels = pageSize.map { min(1600, max(1, Int(max($0.width, $0.height) * displayScale))) }
        return Button { openRecentPhotos() } label: {
            if let pageSize {
                let savedPreview = pagePreview.flatMap { $0.id == photos.first?.id ? $0.image : nil }
                photoPage(size: pageSize, image: pendingPreview?.image ?? savedPreview ?? hint?.image)
            } else {
                badge(thumbnail: thumbnail, thumbnailID: thumbnailID, isDeveloping: isDeveloping)
            }
        }
        .buttonStyle(ThumbnailButtonStyle())
        .onChange(of: visiblePendingID) { _, id in
            if let id { DiagnosticTrace(id: id.uuidString).event("capture_badge_displayed") }
        }
        .accessibilityIdentifier(pageSize == nil ? "camera.recent_photo" : "camera.recent_page")
        .accessibilityLabel("Most recent photo")
        .accessibilityValue(isProcessing ? Text("Saving…") : Text(""))
        .accessibilityHint(pendingPreview != nil ? Text("Preview while saving")
            : photos.isEmpty && currentHint == nil ? Text("No photos yet") : Text("Open larger view"))
        // Keep the older thumbnail visible during flight without making it open the new photo.
        .disabled((photos.isEmpty && currentHint == nil && pendingPreview == nil) || isShutterBusy || heldThumbnail != nil)
        .task(id: ThumbnailRequest(revision: thumbnailRevision, photoID: photos.first?.id, pagePixels: pagePixels)) {
            if let pagePixels { await loadPagePreview(maxPixel: pagePixels) }
            else { await loadFromQuery() }
        }
        .fullScreenCover(item: $selectedReview, onDismiss: {
            onPresentationChanged(false)
            thumbnailRevision += 1
        }) { review in
            PhotoReviewNavigation {
                switch review {
                case let .saved(payload, image):
                    PhotoDetailView(photo: payload.startPhoto, allPhotos: payload.photos,
                        initialImage: image, onClose: { selectedReview = nil })
                case let .pending(preview, catalog):
                    CapturePreviewReview(preview: preview, catalog: catalog, onClose: { selectedReview = nil })
                }
            }
        }
        .alert("Unable to open photos", isPresented: Binding(
            get: { openError != nil }, set: { if !$0 { openError = nil } }
        )) {
            Button("OK", role: .cancel) { openError = nil }
        } message: { Text(openError ?? "") }
    }

    private func photoPage(size: CGSize, image: UIImage?) -> some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: Self.cornerRadius))
            } else if photos.isEmpty && currentHint == nil {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.system(size: 30, weight: .light))
                    Text("No photos yet").font(.subheadline)
                }
                .foregroundStyle(.secondary)
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
    }

    private func badge(thumbnail: UIImage?, thumbnailID: UUID?, isDeveloping: Bool) -> some View {
        ZStack {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: badgeSize, height: badgeSize)
                    .clipped()
                    .contentTransition(.opacity)
                    .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: isDeveloping)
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
        .overlay(alignment: .bottomTrailing) {
            if isDeveloping {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                    .padding(3)
                    .background(.black.opacity(0.65), in: .circle)
                    .padding(3)
                    .accessibilityHidden(true)
            }
        }
        .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.recentPhoto: $0] }
    }

    private func loadPagePreview(maxPixel: Int) async {
        guard let photo = photos.first else {
            pagePreview = nil
            return
        }
        guard let image = await PhotoImage.preview(for: photo, maxPixel: maxPixel), !Task.isCancelled,
              photos.first?.id == photo.id else { return }
        pagePreview = (photo.id, image)
    }

    @MainActor
    private func openRecentPhotos() {
        guard selectedReview == nil else { return }
        let trace = DiagnosticTrace(id: (pendingPreview?.id ?? currentHint?.id)?.uuidString ?? "recent-photos")
        trace.event("recent_photos_open_requested", "pending=\(pendingPreview != nil) has_indexed_photo=\(!photos.isEmpty)")
        do {
            if let preview = pendingPreview {
                let history = try RecentPhotoPresentation.load(in: modelContext)?.photos ?? []
                onPresentationChanged(true)
                selectedReview = .pending(preview, PhotoGalleryCatalog(history, pending: preview))
                return
            }
            // CaptureCompletion is emitted after the index commit, before @Query necessarily
            // observes it. Fetch on tap so the newly displayed thumbnail opens the new photo.
            guard let payload = try RecentPhotoPresentation.load(in: modelContext) else {
                lastThumbnailHint = nil
                trace.event("recent_photos_open_failed", "reason=no_indexed_photos")
                openError = String(localized: "No saved photos are available yet. Please try again.")
                return
            }
            let image = pagePreview?.id == payload.startPhoto.id ? pagePreview?.image
                : currentHint?.id == payload.startPhoto.id ? currentHint?.image : nil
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
    case pending(CapturePreview, PhotoGalleryCatalog)

    var id: UUID {
        switch self {
        case let .saved(presentation, _): presentation.id
        case let .pending(preview, _): preview.id
        }
    }
}

/// Keep the same detail viewer mounted while the durable capture acquires its library row.
struct CapturePreviewReview: View {
    let preview: CapturePreview
    let onClose: () -> Void
    @ObservedObject private var pipeline: CapturePipeline
    @Environment(\.modelContext) private var modelContext
    private let initialCatalog: PhotoGalleryCatalog
    @State private var committed: Photo?
    @State private var reviewImage: UIImage?
    @State private var isRetrying = false
    @State private var openError: String?

    init(preview: CapturePreview, catalog: PhotoGalleryCatalog, pipeline: CapturePipeline = .shared,
         onClose: @escaping () -> Void) {
        self.preview = preview
        self.onClose = onClose
        self.pipeline = pipeline
        self.initialCatalog = catalog
        _committed = State(initialValue: catalog[preview.id])
    }

    private var retryAction: (() -> Void)? {
        guard committed == nil, !pipeline.isProcessing(preview.id), !isRetrying else { return nil }
        return { retry() }
    }

    var body: some View {
        PhotoDetailView(photoID: preview.id, catalog: initialCatalog, initialImage: reviewImage ?? preview.image,
            galleryExpansion: nil, resolvedCapture: committed, retryCapture: retryAction,
            onSelectionChanged: { _ in }, onClose: onClose)
            .task(id: committed == nil) { await loadReviewImage() }
            .onReceive(pipeline.$lastCompletion, perform: loadCommittedPhoto)
            .alert("Unable to open photos", isPresented: Binding(
                get: { openError != nil }, set: { if !$0 { openError = nil } }
            )) {
                Button("OK", role: .cancel) { openError = nil }
            } message: { Text(openError ?? "") }
    }

    private func loadReviewImage() async {
        guard committed == nil,
              max(preview.image.size.width, preview.image.size.height) <= CGFloat(CapturePreviewRenderer.badgePixel),
              let image = await pipeline.reviewImage(for: preview.id), !Task.isCancelled else { return }
        reviewImage = image
    }

    private func retry() {
        isRetrying = true
        Task {
            defer { isRetrying = false }
            loadCommittedPhoto(pipeline.lastCompletion)
            if committed == nil { await pipeline.retryPending() }
        }
    }

    private func loadCommittedPhoto(_ completion: CaptureCompletion?) {
        guard committed == nil else { return }
        // A later capture may already be the publisher's current value when the cover appears.
        let id = completion.flatMap { $0.captureID == preview.id ? $0.id : nil } ?? preview.id
        var match = FetchDescriptor<Photo>(predicate: #Predicate { $0.id == id })
        match.fetchLimit = 1
        do {
            committed = try modelContext.fetch(match).first { !$0.isDeleted }
            if committed == nil, completion?.captureID == preview.id {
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
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack { content }
        .tint(.primary)
        // The camera controls can be disabled while Photos dismisses its confirmation
        // and the covered viewfinder waits for a frame. The review owns its controls.
        .environment(\.isEnabled, true)
        .environment(\.colorScheme, appearance.scheme ?? appScheme ?? inheritedScheme)
    }
}
