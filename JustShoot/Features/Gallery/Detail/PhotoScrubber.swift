import SwiftUI
import UIKit

struct PhotoScrubber: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let catalog: PhotoGalleryCatalog
    @Binding var currentPhotoID: UUID?
    let onThumbnailTap: (UUID, Int, UIImage) -> Void

    var body: some View {
        let side: CGFloat = sizeClass == .regular ? 56 : 40
        PhotoBrowserTrack(style: .thumbnails(side), catalog: catalog, selection: $currentPhotoID, onThumbnailTap: onThumbnailTap) {
            (cell: PhotoStripCell, item, selected) in
            cell.show(item, selected: selected, side: side)
        }
        .frame(height: side * 1.25 + 6)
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
        thumbnail.layer.cornerRadius = 4
        thumbnail.layer.cornerCurve = .continuous
        thumbnail.backgroundColor = .quaternaryLabel
        contentView.addSubview(thumbnail)
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        thumbnail.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    func show(_ item: PhotoGalleryCatalog.Item, selected: Bool, side: CGFloat) {
        thumbnail.bounds.size = CGSize(width: side, height: side)
        let update = {
            self.thumbnail.transform = selected ? CGAffineTransform(scaleX: 1.25, y: 1.25) : .identity
            self.thumbnail.alpha = selected ? 1 : 0.5
        }
        if photoID == item.id, selected != accessibilityTraits.contains(.selected), !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: update)
        } else {
            if photoID != item.id { thumbnail.layer.removeAllAnimations() }
            update()
        }
        thumbnail.layer.borderWidth = selected ? 2 : 0
        thumbnail.layer.borderColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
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
