import SwiftUI
import UIKit

struct PhotoScrubber: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let motion: PhotoBrowserMotion
    let catalog: PhotoGalleryCatalog
    @Binding var currentPhotoID: UUID?
    let onThumbnailTap: (UUID, Int, UIImage) -> Void

    var body: some View {
        let height: CGFloat = sizeClass == .regular ? 38 : 30
        PhotoBrowserTrack(style: .thumbnails(height), motion: motion, catalog: catalog, selection: $currentPhotoID, onThumbnailTap: onThumbnailTap) {
            (cell: PhotoStripCell, item, selected) in
            cell.show(item, selected: selected)
        }
        .frame(height: max(44, height + 8))
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.035),
                                   .init(color: .black, location: 0.965), .init(color: .clear, location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .pageContentWidth(PageLayout.cameraControlsWidth)
    }
}

final class PhotoStripCell: UICollectionViewCell {
    private let thumbnail = UIImageView()
    private var request: Task<Void, Never>?
    private(set) var photoID: UUID?
    private(set) var revision = 0
    var displayedImage: UIImage? { thumbnail.image }
    private var assetID: String?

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

    func show(_ item: PhotoGalleryCatalog.Item, selected: Bool) {
        accessibilityTraits = selected ? [.button, .selected] : .button

        let photo = item.photo
        guard !photo.isDeleted else { endDisplay(); return }
        let edit = PhotoEditChanges.shared[photo]
        let asset = photo.assetLocalIdentifier
        guard item.id != photoID || revision != edit || asset != assetID else { return }
        endDisplay()
        photoID = item.id
        revision = edit
        assetID = asset
        accessibilityIdentifier = "gallery.thumbnail.\(item.id.uuidString)"
        accessibilityLabel = photo.timestamp.formatted(date: .abbreviated, time: .shortened)
        let pixels = PhotoDetailImagePolicy.thumbnailMaxPixel
        if let asset {
            thumbnail.image = AssetImageLoader.shared.cachedThumbnail(id: asset, maxPixel: pixels)
        } else {
            thumbnail.image = ImageLoader.shared.cachedThumbnail(for: item.id, maxPixel: pixels)
        }
        guard thumbnail.image == nil else { return }
        request = Task { [weak self] in
            let result = await PhotoImage.thumbnail(for: photo, maxPixel: pixels)
            guard !Task.isCancelled else { return }
            self?.thumbnail.image = result
        }
    }

    func endDisplay() {
        request?.cancel()
        request = nil
        photoID = nil
        thumbnail.image = nil
    }
}
