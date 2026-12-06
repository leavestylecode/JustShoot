import SwiftUI

// MARK: - Grid tiles

/// Cover-art tile for a built-in film preset. The image is sourced from the
/// bundled film-card library via `FilmPreset.libraryCardImage`.
struct FilmPresetTile: View {
    let preset: FilmPreset
    let style: FilmTileStyle
    private let zoomNamespace: Namespace.ID?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .caption) private var captionScale = 1.0

    init(preset: FilmPreset, style: FilmTileStyle = .init(), zoomNamespace: Namespace.ID? = nil) {
        self.preset = preset
        self.style = style
        self.zoomNamespace = zoomNamespace
    }

    var body: some View {
        let subtitles = preset.sceneSubtitles(locale: locale)

        return VStack(alignment: .leading, spacing: 8) {
            coverArt
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: style.cornerRadius))
                .filmCoverZoomSource(id: preset.id, in: zoomNamespace, cornerRadius: style.cornerRadius)

            if style.showsText {
                VStack(alignment: .leading, spacing: 3) {
                    if style.showsTitle {
                        Text(preset.tileTitle)
                            .font(.system(size: (sizeClass == .regular ? 15 : 13) * captionScale, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(style.size == .small ? 2 : 1)
                            .minimumScaleFactor(sizeClass == .regular ? 13.0 / 15.0 : 11.0 / 13.0)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if style.showsSubtitle {
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: subtitles.full).fixedSize()
                            Text(verbatim: subtitles.compact)
                        }
                        .font(.system(size: (sizeClass == .regular ? 12 : 11) * captionScale))
                        .foregroundStyle(.secondary)
                        .lineLimit(style.size == .small ? nil : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(preset.rawSimulation != nil ? Text(verbatim: preset.displayName) : Text("\(preset.displayName), ISO \(Int(preset.iso))"))
        .accessibilityValue(Text(verbatim: subtitles.full))
        .accessibilityHint("Start shooting with this film")
    }

    @ViewBuilder private var coverArt: some View {
        if let filename = preset.libraryCardImage {
            VaultImage(filename: filename, maxPixel: FilmPresetCoverPreparation.homePixel(displayScale: displayScale, size: style.size),
                placeholderSystemImage: "film")
                .font(.title3)
        } else {
            Rectangle().fill(.primary.opacity(0.05)).overlay {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

enum FilmTileLayout {
    /// Allow room for complete scene names in English at the grid's caption size.
    static func minimumWidth(locale: Locale, style: FilmTileStyle = .init()) -> CGFloat {
        if style.showsSubtitle, locale.language.languageCode?.identifier != "zh" { return 160 }
        // Keep CLASSIC CHROME complete at the minimum 11 pt title size.
        return style.showsTitle ? 106 : 100
    }

    static func rowSpacing(showsText: Bool) -> CGFloat {
        showsText ? 18 : 14
    }
}

/// Custom tables share a color-swatch cover wherever a film is shown.
struct CustomLUTTile: View {
    let lut: HomeCustomFilter
    let style: FilmTileStyle
    private let zoomNamespace: Namespace.ID?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .caption) private var captionScale = 1.0

    init(lut: HomeCustomFilter, style: FilmTileStyle = .init(), zoomNamespace: Namespace.ID? = nil) {
        self.lut = lut
        self.style = style
        self.zoomNamespace = zoomNamespace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CustomLUTCover()
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: style.cornerRadius))
                .filmCoverZoomSource(id: lut.id.uuidString, in: zoomNamespace, cornerRadius: style.cornerRadius)

            if style.showsTitle {
                Text(lut.displayName)
                    .font(.system(size: (sizeClass == .regular ? 15 : 13) * captionScale, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(style.size == .small ? 2 : 1)
                    .minimumScaleFactor(sizeClass == .regular ? 13.0 / 15.0 : 11.0 / 13.0)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Custom filter \(lut.displayName), ISO \(Int(lut.iso))"))
        .accessibilityHint("Start shooting with this filter")
    }
}

private extension View {
    @ViewBuilder
    func filmCoverZoomSource(id: String, in namespace: Namespace.ID?, cornerRadius: CGFloat) -> some View {
        if #available(iOS 18.0, *), let namespace {
            matchedTransitionSource(id: id, in: namespace) { $0.clipShape(.rect(cornerRadius: cornerRadius)) }
        } else {
            self
        }
    }
}

struct CustomLUTCover: View {
    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            VStack(spacing: side * 0.04) {
                Image(systemName: "swatchpalette.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color(red: 1.00, green: 0.57, blue: 0.44),
                                     Color(red: 1.00, green: 0.81, blue: 0.45),
                                     Color(red: 0.42, green: 0.84, blue: 0.78))
                    .font(.system(size: side * 0.46, weight: .medium))
                Text("LUT")
                    .font(.system(size: side * 0.16, weight: .bold, design: .monospaced))
                    .tracking(side * 0.02)
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.23, blue: 0.26),
                                            Color(red: 0.08, green: 0.12, blue: 0.15)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .accessibilityHidden(true)
    }
}
