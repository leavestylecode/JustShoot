import SwiftUI

// MARK: - Grid tiles

/// Cover-art tile for a built-in film preset. The image is sourced from the
/// bundled film-card library via `FilmPreset.libraryCardImage`.
struct FilmPresetTile: View {
    let preset: FilmPreset
    let style: FilmTileStyle
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .caption) private var captionScale = 1.0

    init(preset: FilmPreset, style: FilmTileStyle = .init()) {
        self.preset = preset
        self.style = style
    }

    var body: some View {
        let subtitles = preset.sceneSubtitles(locale: locale)

        return VStack(alignment: .leading, spacing: 8) {
            coverArt
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: style.cornerRadius))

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

/// Custom tables share a color-cube cover wherever a film is shown.
struct CustomLUTTile: View {
    let lut: HomeCustomFilter
    let style: FilmTileStyle
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .caption) private var captionScale = 1.0

    init(lut: HomeCustomFilter, style: FilmTileStyle = .init()) {
        self.lut = lut
        self.style = style
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            coverArt
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)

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

    private var coverArt: some View {
        CustomLUTCover(symbolSize: 26)
            .clipShape(.rect(cornerRadius: style.cornerRadius))
    }
}

struct CustomLUTCover: View {
    var symbolSize: CGFloat = 20

    var body: some View {
        ZStack {
            Color(red: 0.16, green: 0.17, blue: 0.24)
            VStack(spacing: 2) {
                Image(systemName: "cube")
                    .font(.system(size: symbolSize, weight: .semibold))
                    .foregroundStyle(.linearGradient(colors: [.mint, .cyan, .pink],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                Text("LUT")
                    .font(.system(size: symbolSize * 0.48, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            }
        }
        .accessibilityHidden(true)
    }
}
