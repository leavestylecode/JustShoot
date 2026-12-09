import SwiftData
import SwiftUI

/// Unified catalog item covering bundled official stocks and user-imported custom LUTs.
enum VaultFilmItem: Identifiable, Hashable, Sendable {
    case official(FilmPreset)
    case custom(HomeCustomFilter)

    var id: String {
        switch self {
        case .official(let preset): return preset.id
        case .custom(let lut): return lut.id.uuidString
        }
    }

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    var source: FilmSource {
        switch self {
        case .official(let preset): return .preset(preset)
        case .custom(let lut): return lut.source
        }
    }

    var tileTitle: String {
        switch self {
        case .official(let preset): return preset.tileTitle
        case .custom(let lut): return lut.displayName
        }
    }

    var displayName: String {
        switch self {
        case .official(let preset): return preset.displayName
        case .custom(let lut): return lut.displayName
        }
    }
}

struct FilmLibrarySections: Equatable, Sendable {
    let shown: [VaultFilmItem]
    let hidden: [VaultFilmItem]

    var totalCount: Int { shown.count + hidden.count }
}

struct FilmCardLibraryView: View {
    nonisolated static func sections(
        presets: [FilmPreset],
        customLUTs: [HomeCustomFilter],
        preferences: FilmPagePreferences
    ) -> FilmLibrarySections {
        let visibleOfficial = presets.filter { preferences.isVisible(.preset($0)) }
        let visibleCustom = customLUTs.filter { preferences.isVisible($0.source) }
        let customByID = Dictionary(uniqueKeysWithValues: customLUTs.map { ($0.id.uuidString, $0) })

        let orderedShown: [VaultFilmItem] = preferences
            .ordered(visibleOfficial.map(FilmSource.preset) + visibleCustom.map(\.source))
            .compactMap { source in
                switch source {
                case .preset(let preset): return .official(preset)
                case .custom(let id, _, _, _): return customByID[id.uuidString].map(VaultFilmItem.custom)
                }
            }

        let hiddenCustom = customLUTs
            .filter { !preferences.isVisible($0.source) }
            .map(VaultFilmItem.custom)
        let hiddenOfficial = presets
            .filter { !preferences.isVisible(.preset($0)) }
            .map(VaultFilmItem.official)

        return FilmLibrarySections(
            shown: orderedShown,
            hidden: hiddenCustom + hiddenOfficial
        )
    }

    nonisolated static func columnCount(for width: CGFloat, isRegular: Bool, scale: CGFloat = 1) -> Int {
        let inset = isRegular ? LibraryGridMetrics.regularInset : LibraryGridMetrics.compactInset
        let spacing = isRegular ? LibraryGridMetrics.regularSpacing : LibraryGridMetrics.compactSpacing
        let available = min(width, PageLayout.browseWidth) - 2 * inset
        let minimum = (isRegular ? 140 : 104) * scale
        return PageLayout.gridColumns(width: available, minimum: minimum, spacing: spacing, maximum: 6)
    }

    private let settings: FilmPageSettings
    private let library: FilmCardLibrary
    private let injectedCustomLUTs: [HomeCustomFilter]?
    private let onImportLUT: (() -> Void)?

    init(
        settings: FilmPageSettings? = nil,
        library: FilmCardLibrary = .shared,
        customLUTs: [HomeCustomFilter]? = nil,
        onImportLUT: (() -> Void)? = nil
    ) {
        self.settings = settings ?? .shared
        self.library = library
        self.injectedCustomLUTs = customLUTs
        self.onImportLUT = onImportLUT
    }

    var body: some View {
        // Register these observation dependencies before SwiftUI evaluates child views.
        let loadState = library.loadState
        let presets = library.presets
        FilmCardLibraryContent(
            settings: settings,
            library: library,
            loadState: loadState,
            presets: presets,
            injectedCustomLUTs: injectedCustomLUTs,
            onImportLUT: onImportLUT
        )
    }
}

private enum LibraryGridMetrics {
    static let coverRadius: CGFloat = 12
    static let compactInset: CGFloat = 14
    static let regularInset: CGFloat = 24
    static let compactSpacing: CGFloat = 12
    static let regularSpacing: CGFloat = 14
    static let rowSpacing: CGFloat = 18
}

private struct FilmCardLibraryContent: View {
    @ObservedObject var settings: FilmPageSettings
    let library: FilmCardLibrary
    let loadState: FilmCardLibrary.LoadState
    let presets: [FilmPreset]
    let injectedCustomLUTs: [HomeCustomFilter]?
    let onImportLUT: (() -> Void)?

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @ScaledMetric(relativeTo: .body) private var gridScale = 1.0

    @State private var queriedCustomLUTs: [HomeCustomFilter] = []
    @State private var deletedCustomIDs: Set<UUID> = []
    @State private var showsManagement = false
    @State private var pendingVisibility: PendingFilmVisibility?
    @State private var pendingDelete: FilmSource?
    @State private var feedbackTick = 0

    private var activeCustomLUTs: [HomeCustomFilter] {
        (injectedCustomLUTs ?? queriedCustomLUTs).filter { !deletedCustomIDs.contains($0.id) }
    }

    var body: some View {
        let customLUTs = activeCustomLUTs
        let grouped = FilmCardLibraryView.sections(
            presets: presets,
            customLUTs: customLUTs,
            preferences: settings.preferences
        )
        let allSources = FilmPagePreferences.catalogPresets.map(FilmSource.preset) + customLUTs.map(\.source)

        GeometryReader { geometry in
            let isRegular = sizeClass == .regular
            let inset = isRegular ? LibraryGridMetrics.regularInset : LibraryGridMetrics.compactInset
            let spacing = isRegular ? LibraryGridMetrics.regularSpacing : LibraryGridMetrics.compactSpacing
            let count = FilmCardLibraryView.columnCount(for: geometry.size.width, isRegular: isRegular, scale: gridScale)
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: count)

            ScrollView {
                if loadState == .ready && grouped.totalCount > 0 {
                    VStack(alignment: .leading, spacing: 28) {
                        if !grouped.shown.isEmpty {
                            section(
                                title: "Shown",
                                isHiddenSection: false,
                                showsReorder: grouped.shown.count > 1,
                                items: grouped.shown,
                                columns: columns,
                                isRegular: isRegular
                            )
                        }

                        if !grouped.hidden.isEmpty {
                            section(
                                title: "Hidden",
                                isHiddenSection: true,
                                showsReorder: false,
                                items: grouped.hidden,
                                columns: columns,
                                isRegular: isRegular
                            )
                        }
                    }
                    .padding(.horizontal, inset)
                    .padding(.top, isRegular ? 14 : 10)
                    .padding(.bottom, 32)
                    .pageContentWidth(PageLayout.browseWidth)
                }
            }
            .overlay {
                switch loadState {
                case .loading:
                    ProgressView().accessibilityLabel("Loading films")
                case .failed:
                    PageNotice(
                        title: "Film Stocks unavailable",
                        systemImage: "shippingbox",
                        action: .init(title: "Retry", icon: "arrow.clockwise") {
                            Task { await library.loadIfNeeded() }
                        }
                    )
                case .ready where grouped.totalCount == 0:
                    PageNotice(title: "No films available", systemImage: "film")
                case .ready:
                    EmptyView()
                }
            }
        }
        .background {
            if injectedCustomLUTs == nil {
                CustomLUTQueryBridge { queriedCustomLUTs = $0 }
            }
        }
        .appPageBackground()
        .navigationTitle("Film Stocks")
        .navigationBarTitleDisplayMode(.inline)
        .matchingNavigationBackButton()
        .softScrollEdges()
        .toolbar {
            if let onImportLUT {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onImportLUT) {
                        Label("Import LUT", systemImage: "plus")
                            .toolbarControlSurface()
                    }
                    .accessibilityLabel("Import LUT")
                    .accessibilityIdentifier("filmLibrary.importLUT")
                }
            }
        }
        .navigationDestination(for: FilmPreset.self) { preset in
            FilmCardDetailView(preset: preset, settings: settings)
        }
        .navigationDestination(for: HomeCustomFilter.self) { lut in
            CustomLUTDetailView(lut: lut, settings: settings, onDelete: deleteCustomLUT)
        }
        .navigationDestination(for: FilmSource.self) { source in
            CameraView(source: source, filmSettings: settings)
        }
        .sheet(isPresented: $showsManagement) {
            FilmManagementView(settings: settings, sources: allSources, onDelete: deleteCustomLUT)
        }
        .modifier(FilmVisibilityConfirmation(pending: $pendingVisibility) { change in
            applyVisibility(change)
        })
        .modifier(FilmDeletionConfirmation(pending: $pendingDelete, onDelete: deleteCustomLUT))
        .sensoryFeedback(.selection, trigger: feedbackTick)
        .task { await library.loadIfNeeded() }
    }

    private func section(
        title: LocalizedStringResource,
        isHiddenSection: Bool,
        showsReorder: Bool,
        items: [VaultFilmItem],
        columns: [GridItem],
        isRegular: Bool
    ) -> some View {
        let isLight = colorScheme == .light

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(isHiddenSection ? Color.primary.opacity(isLight ? 0.56 : 0.62) : .primary)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 0)

                if showsReorder {
                    Button {
                        showsManagement = true
                    } label: {
                        Text("Reorder")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(isLight ? 0.06 : 0.10), in: Capsule())
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("filmLibrary.reorder")
                }
            }
            .frame(minHeight: 30)

            LazyVGrid(columns: columns, alignment: .leading, spacing: LibraryGridMetrics.rowSpacing) {
                ForEach(items) { item in
                    tile(item, isRegular: isRegular)
                }
            }
        }
    }

    private func tile(_ item: VaultFilmItem, isRegular: Bool) -> some View {
        let shown = settings.preferences.isVisible(item.source)

        return tileLink(for: item, shown: shown, isRegular: isRegular)
            .buttonStyle(ThumbnailButtonStyle())
            .accessibilityLabel(Text(verbatim: item.displayName))
            .accessibilityValue(shown ? Text("Shown") : Text("Hidden"))
            .accessibilityIdentifier("filmLibrary.film.\(item.id)")
            .contextMenu {
                NavigationLink(value: item.source) {
                    Label("Start Shooting", systemImage: "camera.fill")
                }
                Button {
                    pendingVisibility = PendingFilmVisibility(item: item, makeVisible: !shown)
                } label: {
                    Label(
                        shown ? "Hide" : "Add to Films",
                        systemImage: shown ? "eye.slash" : "plus.circle"
                    )
                }
                if item.isCustom {
                    Divider()
                    Button(role: .destructive) {
                        pendingDelete = item.source
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
    }

    @ViewBuilder
    private func tileLink(for item: VaultFilmItem, shown: Bool, isRegular: Bool) -> some View {
        switch item {
        case .official(let preset):
            NavigationLink(value: preset) {
                tileBody(item: item, shown: shown, isRegular: isRegular)
            }
        case .custom(let lut):
            NavigationLink(value: lut) {
                tileBody(item: item, shown: shown, isRegular: isRegular)
            }
        }
    }

    private func tileBody(item: VaultFilmItem, shown: Bool, isRegular: Bool) -> some View {
        let isLight = colorScheme == .light
        let shape = RoundedRectangle(cornerRadius: LibraryGridMetrics.coverRadius, style: .continuous)

        return VStack(alignment: .leading, spacing: 7) {
            Group {
                switch item {
                case .official(let preset):
                    if let cover = preset.libraryCardImage {
                        VaultImage(filename: cover, maxPixel: isRegular ? 640 : 384, placeholderSystemImage: "film")
                            .id(cover)
                    } else {
                        Rectangle()
                            .fill(.primary.opacity(0.05))
                            .overlay { Image(systemName: "film").foregroundStyle(.secondary) }
                    }
                case .custom(let lut):
                    VaultCustomLUTCover(lut: lut)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(shape)
            .saturation(shown ? 1 : 0.36)
            .opacity(shown ? 1 : (isLight ? 0.62 : 0.56))
            .overlay {
                shape.strokeBorder(
                    shown
                        ? (isLight ? AppBrand.ink.opacity(0.08) : Color.white.opacity(0.16))
                        : Color.primary.opacity(isLight ? 0.10 : 0.12),
                    lineWidth: 0.6
                )
            }
            .shadow(
                color: shown ? Color.black.opacity(isLight ? 0.11 : 0.30) : .clear,
                radius: shown ? 7 : 0,
                y: shown ? 3 : 0
            )

            Text(verbatim: item.tileTitle)
                .font(.system(size: isRegular ? 14 : 12.5, weight: shown ? .medium : .regular))
                .foregroundStyle(shown ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private func applyVisibility(_ change: PendingFilmVisibility) {
        withAnimation(.smooth(duration: 0.25)) {
            switch change.item {
            case .official(let preset):
                settings.setVisible(preset, change.makeVisible)
            case .custom(let lut):
                settings.setCustomVisible(lut.id, change.makeVisible)
            }
        }
        feedbackTick += 1
    }

    private func deleteCustomLUT(_ id: UUID) throws {
        if injectedCustomLUTs == nil {
            _ = try CustomLUTPersistence.deletePreparedCustomFilter(id: id, queried: [], in: modelContext)
        }
        deletedCustomIDs.insert(id)
        queriedCustomLUTs.removeAll { $0.id == id }
        settings.removeCustomFilm(id: id)
    }
}

// MARK: - Custom LUT Cover & Palette

struct VaultCustomLUTPalette {
    let top: Color
    let bottom: Color
    let glow: Color

    private static let all: [Self] = [
        .init(
            top: Color(red: 0.24, green: 0.20, blue: 0.17),
            bottom: Color(red: 0.11, green: 0.09, blue: 0.08),
            glow: Color(red: 0.86, green: 0.64, blue: 0.40)
        ),
        .init(
            top: Color(red: 0.15, green: 0.23, blue: 0.26),
            bottom: Color(red: 0.07, green: 0.11, blue: 0.13),
            glow: Color(red: 0.42, green: 0.76, blue: 0.72)
        ),
        .init(
            top: Color(red: 0.24, green: 0.17, blue: 0.27),
            bottom: Color(red: 0.11, green: 0.08, blue: 0.14),
            glow: Color(red: 0.80, green: 0.50, blue: 0.60)
        ),
        .init(
            top: Color(red: 0.16, green: 0.23, blue: 0.17),
            bottom: Color(red: 0.08, green: 0.11, blue: 0.09),
            glow: Color(red: 0.60, green: 0.74, blue: 0.46)
        ),
        .init(
            top: Color(red: 0.27, green: 0.17, blue: 0.16),
            bottom: Color(red: 0.12, green: 0.08, blue: 0.08),
            glow: Color(red: 0.88, green: 0.52, blue: 0.36)
        ),
        .init(
            top: Color(red: 0.17, green: 0.20, blue: 0.28),
            bottom: Color(red: 0.08, green: 0.09, blue: 0.14),
            glow: Color(red: 0.56, green: 0.68, blue: 0.88)
        )
    ]

    static func forID(_ id: UUID) -> Self {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        return all[Int(bytes[0] ^ bytes[5] ^ bytes[11]) % all.count]
    }
}

/// Minimal deterministic cover for user-imported custom LUTs.
struct VaultCustomLUTCover: View {
    let lut: HomeCustomFilter

    private var monogram: String {
        let words = lut.displayName
            .split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" })
            .map(String.init)
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return String([first, second]).uppercased()
        }
        let trimmed = lut.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(2)).uppercased()
    }

    var body: some View {
        let palette = VaultCustomLUTPalette.forID(lut.id)
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                LinearGradient(
                    colors: [palette.top, palette.bottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                RadialGradient(
                    colors: [palette.glow.opacity(0.32), .clear],
                    center: UnitPoint(x: 0.72, y: 0.26),
                    startRadius: 2,
                    endRadius: side * 0.85
                )

                Text(verbatim: monogram.isEmpty ? "LT" : monogram)
                    .font(.system(size: side * 0.34, weight: .semibold, design: .serif))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Hosted only in live view hierarchies so standalone body-observation tests do not require a ModelContainer.
private struct CustomLUTQueryBridge: View {
    @Query(sort: \CustomLUT.createdAt, order: .reverse) private var customLUTs: [CustomLUT]
    let onChange: ([HomeCustomFilter]) -> Void

    private var snapshot: [HomeCustomFilter] {
        customLUTs.filter { !$0.isDeleted }.map(HomeCustomFilter.init)
    }

    var body: some View {
        let current = snapshot
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, updated in
                onChange(updated)
            }
    }
}

/// All images use the cancellable, coalescing bundle decoder. Giving each file its
/// own view identity also prevents a previous scene from flashing under a new label.
struct VaultImage: View {
    let filename: String
    let maxPixel: Int
    var gradedWith: FilmPreset?
    var isHero = false
    var placeholderSystemImage = "photo"
    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    private struct Request: Hashable {
        let filename: String
        let maxPixel: Int
        let preset: FilmPreset?
        let attempt: Int
    }

    var body: some View {
        Rectangle().fill(.primary.opacity(0.05))
            .overlay {
                if let image = image ?? FilmCardImageCache.shared.cachedImage(imageName: filename, maxPixel: maxPixel, gradedWith: gradedWith) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if isHero && failed {
                    PageNotice(title: "Preview unavailable", systemImage: "photo",
                        action: .init(title: "Retry", icon: "arrow.clockwise") { attempt += 1 })
                } else if isHero {
                    ProgressView().accessibilityLabel("Loading sample")
                } else {
                    Image(systemName: placeholderSystemImage).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task(id: Request(filename: filename, maxPixel: maxPixel, preset: gradedWith, attempt: attempt)) {
                failed = false
                let result = await FilmCardImageCache.shared.loadImage(imageName: filename, maxPixel: maxPixel, gradedWith: gradedWith)
                guard !Task.isCancelled else { return }
                image = result
                failed = result == nil
            }
    }
}
