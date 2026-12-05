import SwiftUI
import UIKit

struct PhotoScrubber: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var isBackgrounded = false
    let motion: PhotoBrowserMotion
    let catalog: PhotoGalleryCatalog
    @Binding var currentPhotoID: UUID?
    var loadsThumbnails = true
    let onThumbnailTap: (UUID, Int, UIImage) -> Void

    var body: some View {
        let height: CGFloat = sizeClass == .regular ? 38 : 30
        let loadsThumbnails = loadsThumbnails && !isBackgrounded
        PhotoBrowserTrack(style: .thumbnails(height), motion: motion, catalog: catalog, selection: $currentPhotoID,
            loadsThumbnails: loadsThumbnails, onThumbnailTap: onThumbnailTap) {
            (cell: PhotoStripCell, item, selected) in
            cell.show(item, selected: selected, loadsThumbnail: loadsThumbnails)
        }
        .frame(height: max(44, height + 8))
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.035),
                                   .init(color: .black, location: 0.965), .init(color: .clear, location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .pageContentWidth(PageLayout.cameraControlsWidth)
        .onChange(of: scenePhase) { _, phase in
            if phase != .inactive { isBackgrounded = phase == .background }
        }
    }
}

final class PhotoStripCell: UICollectionViewCell {
    private let thumbnail = UIImageView()
    private var request: Task<Void, Never>?
    private(set) var photoID: UUID?
    private(set) var revision = 0
    var displayedImage: UIImage? { thumbnail.image }
    private var hasPendingImage = false
    private var assetID: String?
    private var date: Date?

    override var accessibilityLabel: String? {
        get { date?.formatted(date: .abbreviated, time: .shortened) }
        set { super.accessibilityLabel = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        thumbnail.contentMode = .scaleAspectFill
        thumbnail.clipsToBounds = true
        thumbnail.layer.cornerRadius = 2.5
        thumbnail.layer.cornerCurve = .continuous
        thumbnail.backgroundColor = .quaternaryLabel
        contentView.addSubview(thumbnail)
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        thumbnail.frame = contentView.bounds
    }

    func show(_ item: PhotoGalleryCatalog.Item, selected: Bool, loadsThumbnail: Bool = true) {
        accessibilityTraits = selected ? [.button, .selected] : .button

        if case let .pending(preview) = item {
            if !hasPendingImage || photoID != preview.id {
                endDisplay()
                photoID = preview.id
                date = preview.captureDate
                accessibilityIdentifier = "gallery.thumbnail.\(preview.id.uuidString)"
                thumbnail.image = preview.image
                hasPendingImage = true
            }
            return
        }
        guard let photo = item.photo else { return }
        guard !photo.isDeleted else { endDisplay(); return }
        let edit = PhotoEditChanges.shared[photo]
        let asset = photo.assetLocalIdentifier
        let pixels = PhotoDetailImagePolicy.thumbnailMaxPixel
        if (hasPendingImage && request == nil) || item.id != photoID || revision != edit || asset != assetID {
            let poster = hasPendingImage && item.id == photoID ? thumbnail.image : nil
            endDisplay()
            photoID = item.id
            revision = edit
            assetID = asset
            accessibilityIdentifier = "gallery.thumbnail.\(item.id.uuidString)"
            date = photo.timestamp
            if let asset {
                let loader = AssetImageLoader.shared
                thumbnail.image = PhotoGridView.thumbnailSizes.lazy.filter { $0 >= pixels }
                    .compactMap { loader.cachedThumbnail(id: asset, maxPixel: $0) }.first
            } else {
                thumbnail.image = ImageLoader.shared.cachedThumbnail(for: item.id, maxPixel: pixels)
                    ?? ImageLoader.shared.anyCachedThumbnail(for: item.id)
            }
            if thumbnail.image == nil, let poster {
                thumbnail.image = poster
                hasPendingImage = true
            }
        }
        guard loadsThumbnail else {
            request?.cancel()
            request = nil
            return
        }
        guard thumbnail.image == nil || hasPendingImage, request == nil else { return }
        request = Task { [weak self] in
            let result = await PhotoImage.thumbnail(for: photo, maxPixel: pixels)
            guard !Task.isCancelled, let self else { return }
            self.request = nil
            if let result {
                self.thumbnail.image = result
                self.hasPendingImage = false
            }
        }
    }

    func endDisplay() {
        request?.cancel()
        request = nil
        photoID = nil
        hasPendingImage = false
        date = nil
        thumbnail.image = nil
    }
}
