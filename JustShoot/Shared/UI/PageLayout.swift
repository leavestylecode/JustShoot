import SwiftUI

/// Shared limits for browsing in either orientation. All sizes use the available container,
/// so a larger display does not stretch forms or turn covers into tiny icons.
enum PageLayout {
    static let browseWidth: CGFloat = 1120
    static let readingWidth: CGFloat = 680
    static let cameraControlsWidth: CGFloat = 640
    static let detailCoverWidth: CGFloat = 400
    static let curveEditorWidth: CGFloat = 420

    static func homeColumns(width: CGFloat, isRegular: Bool, scale: CGFloat = 1, minimumTileWidth: CGFloat = 100,
                            size: FilmTileSize = .medium) -> Int {
        let contentWidth = width - (isRegular ? 48 : 28)
        let standard = gridColumns(width: contentWidth, minimum: max(isRegular ? 176 : 100, minimumTileWidth) * scale,
            spacing: 14, maximum: isRegular ? 6 : 4)
        switch size {
        case .small:
            // Compact covers can wrap captions. Keep a readable minimum as Dynamic Type grows.
            return gridColumns(width: contentWidth, minimum: (isRegular ? 120 : 72) * scale,
                spacing: 14, maximum: standard + 1)
        case .medium:
            return standard
        case .large:
            return max(1, standard - 1)
        }
    }

    static func usesLandscapeColumns(in size: CGSize, isRegular: Bool) -> Bool {
        isRegular && size.width >= 720 && size.width > size.height
    }

    static func gridColumns(width: CGFloat, minimum: CGFloat, spacing: CGFloat, maximum: Int) -> Int {
        guard width.isFinite, minimum.isFinite, width > 0, minimum > 0 else { return 1 }
        return max(1, min(maximum, Int((width + spacing) / (minimum + spacing))))
    }
}

/// The two usable areas around an active display fold, in the view's coordinates.
struct DisplayDivision: Equatable {
    let first: CGRect
    let second: CGRect

    static func columns(in size: CGSize, trailingWidth: CGFloat, gap: CGFloat) -> Self? {
        Self(size: size, fold: CGRect(x: size.width - trailingWidth - gap, y: 0,
            width: gap, height: size.height))
    }

    init?(size: CGSize, fold: CGRect) {
        let bounds = CGRect(origin: .zero, size: size)
        let fold = bounds.intersection(fold)
        guard !fold.isNull, !fold.isEmpty else { return nil }
        if fold.height > fold.width {
            first = CGRect(x: 0, y: 0, width: fold.minX, height: size.height)
            second = CGRect(x: fold.maxX, y: 0, width: size.width - fold.maxX, height: size.height)
        } else {
            first = CGRect(x: 0, y: 0, width: size.width, height: fold.minY)
            second = CGRect(x: 0, y: fold.maxY, width: size.width, height: size.height - fold.maxY)
        }
        guard !first.isEmpty, !second.isEmpty else { return nil }
    }
}

extension GeometryProxy {
    var displayDivision: DisplayDivision? {
        guard #available(iOS 27.1, *) else { return nil }
        return reservedRegions(kind: .division, layoutDirectionBehavior: .fixed).lazy.compactMap { region in
            let frame = region.frame
            let margins = region.margins
            let fold = CGRect(x: frame.minX - margins.leading, y: frame.minY - margins.top,
                width: frame.width + margins.leading + margins.trailing,
                height: frame.height + margins.top + margins.bottom)
            return DisplayDivision(size: size, fold: fold)
        }.first
    }
}

private struct PageContentWidth: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let regularWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: sizeClass == .regular ? regularWidth : .infinity)
            .frame(maxWidth: .infinity)
    }
}

extension View {
    func pageContentWidth(_ regularWidth: CGFloat = PageLayout.readingWidth) -> some View {
        modifier(PageContentWidth(regularWidth: regularWidth))
    }
}
