import SwiftUI

struct FilmVaultView: View {
    private enum Destination: Hashable {
        case films, curves, newCurve
    }

    struct ShowcaseTrio: Equatable, Sendable {
        let leading: FilmPreset
        let center: FilmPreset
        let trailing: FilmPreset
    }

    nonisolated static let fallbackPresets: [FilmPreset] = [
        .kodakPortra400, .fujiRawVelvia, .fujiRawACROS
    ]
    private nonisolated static let maxContentWidth: CGFloat = 820
    private nonisolated static let gridSpacing: CGFloat = 16

    nonisolated static func columnCount(for width: CGFloat, isRegular: Bool) -> Int {
        let inset: CGFloat = isRegular ? 24 : 16
        let available = min(width, maxContentWidth) - 2 * inset
        return PageLayout.gridColumns(width: available, minimum: 300, spacing: gridSpacing, maximum: 2)
    }

    /// Uses the first three visible official films in the user's home order, putting #1
    /// front-and-center, and backfills from curated defaults when fewer than three are shown.
    nonisolated static func showcasedPresets(for preferences: FilmPagePreferences) -> ShowcaseTrio {
        let sources = FilmPagePreferences.catalogPresets.map(FilmSource.preset)
        var picked: [FilmPreset] = []
        picked.reserveCapacity(3)

        for source in preferences.ordered(sources) where preferences.isVisible(source) {
            if case .preset(let preset) = source {
                picked.append(preset)
                if picked.count == 3 { break }
            }
        }
        for preset in fallbackPresets where picked.count < 3 && !picked.contains(preset) {
            picked.append(preset)
        }
        return ShowcaseTrio(leading: picked[1], center: picked[0], trailing: picked[2])
    }

    @StateObject private var filmSettings: FilmPageSettings
    @EnvironmentObject private var curveLibrary: FilmCurveLibrary
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var quickDestination: Destination?

    init(filmSettings: FilmPageSettings? = nil) {
        _filmSettings = StateObject(wrappedValue: filmSettings ?? .shared)
    }

    var body: some View {
        let regular = sizeClass == .regular
        let inset: CGFloat = regular ? 24 : 16
        let filmTrio = Self.showcasedPresets(for: filmSettings.preferences)
        let filmSubtitle = filmStatusText
        let curveSubtitle = curveStatusText

        GeometryReader { geometry in
            let division = geometry.displayDivision.flatMap { split in
                split.first.width >= 260 && split.second.width >= 260 && split.first.maxX < split.second.minX ? split : nil
            }

            ScrollView {
                if let division {
                    let gap = division.second.minX - division.first.maxX
                    HStack(alignment: .top, spacing: gap) {
                        filmEntry(trio: filmTrio, subtitle: filmSubtitle)
                            .padding(.horizontal, inset)
                            .frame(width: division.first.width)
                        curveEntry(subtitle: curveSubtitle)
                            .padding(.horizontal, inset)
                            .frame(width: division.second.width)
                    }
                    .padding(.top, 20)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity)
                } else {
                    let count = Self.columnCount(for: geometry.size.width, isRegular: regular)
                    let columns = Array(repeating: GridItem(.flexible(), spacing: Self.gridSpacing, alignment: .top), count: count)

                    LazyVGrid(columns: columns, spacing: Self.gridSpacing) {
                        filmEntry(trio: filmTrio, subtitle: filmSubtitle)
                        curveEntry(subtitle: curveSubtitle)
                    }
                    .padding(.horizontal, inset)
                    .padding(.top, regular ? 20 : 12)
                    .padding(.bottom, 28)
                    .pageContentWidth(Self.maxContentWidth)
                }
            }
        }
        .appPageBackground()
        .navigationTitle("Film Vault")
        .navigationBarTitleDisplayMode(.inline)
        .softScrollEdges()
        .mainTabRoot(.library)
        .navigationDestination(for: Destination.self, destination: destinationView)
        .navigationDestination(item: $quickDestination, destination: destinationView)
    }

    @ViewBuilder
    private func destinationView(for destination: Destination) -> some View {
        switch destination {
        case .films: FilmCardLibraryView(settings: filmSettings)
        case .curves: FilmCurveLibraryView()
        case .newCurve: FilmCurveEditorView(curve: nil)
        }
    }

    private func filmEntry(trio: ShowcaseTrio, subtitle: LocalizedStringResource) -> some View {
        entry(title: "Film Stocks", subtitle: subtitle, destination: .films, identifier: "filmVault.films") {
            VaultFilmShowcase(trio: trio)
        }
    }

    private func curveEntry(subtitle: LocalizedStringResource) -> some View {
        entry(title: "Film Curves", subtitle: subtitle, destination: .curves, identifier: "filmVault.curves") {
            VaultSilkCurveShowcase()
        }
        .contextMenu {
            if curveLibrary.canEdit {
                Button {
                    quickDestination = .newCurve
                } label: {
                    Label("Add Curve", systemImage: "plus")
                }
            }
        }
    }

    private var filmStatusText: LocalizedStringResource {
        let added = filmSettings.preferences.addedPresets.count
        let total = FilmPagePreferences.catalogPresets.count
        return "\(added) / \(total) added"
    }

    private var curveStatusText: LocalizedStringResource {
        let shown = curveLibrary.visibleEntries.count
        let custom = curveLibrary.customCurves.count
        if custom > 0 {
            return "\(shown) shown · \(custom) custom"
        }
        return "\(shown) shown"
    }

    private func entry<Showcase: View>(
        title: LocalizedStringResource,
        subtitle: LocalizedStringResource,
        destination: Destination,
        identifier: String,
        @ViewBuilder showcase: () -> Showcase
    ) -> some View {
        let content = showcase()
        return NavigationLink(value: destination) {
            VaultEntryCard(title: title, subtitle: subtitle, showcase: content)
        }
        .buttonStyle(VaultCardButtonStyle())
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(subtitle))
        .accessibilityIdentifier(identifier)
    }
}

private extension EnvironmentValues {
    @Entry var vaultCardPressed = false
}

/// Restrained card press feedback that propagates to showcase accents without jitter.
private struct VaultCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.vaultCardPressed, configuration.isPressed && !reduceMotion)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.smooth(duration: 0.18), value: configuration.isPressed)
    }
}

private enum VaultCardMetrics {
    static let outerRadius: CGFloat = 24
    static let innerPadding: CGFloat = 10
    static let stageRadius: CGFloat = outerRadius - innerPadding
    static let champagneGold = Color(red: 0.92, green: 0.79, blue: 0.60)
    static let antiqueBronze = Color(red: 0.68, green: 0.48, blue: 0.24)
    static let deepBronze = Color(red: 0.42, green: 0.28, blue: 0.13)
}

private struct VaultEntryCard<Showcase: View>: View {
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
    let showcase: Showcase
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VaultCardMetrics.outerRadius, style: .continuous)
        let isLight = colorScheme == .light

        VStack(spacing: 0) {
            showcase
                .aspectRatio(1.88, contentMode: .fit)
                .clipShape(.rect(cornerRadius: VaultCardMetrics.stageRadius, style: .continuous))
                .accessibilityHidden(true)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(isLight ? 0.56 : 0.66))
                        .lineLimit(1)
                }
                .multilineTextAlignment(.leading)

                Spacer(minLength: 0)

                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(isLight ? 0.54 : 0.66))
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(isLight ? 0.06 : 0.11), in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.top, 13)
            .padding(.bottom, 6)
            .frame(minHeight: 54)
        }
        .padding(VaultCardMetrics.innerPadding)
        .settingsGlassCard(cornerRadius: VaultCardMetrics.outerRadius)
        .overlay {
            if isLight {
                shape.strokeBorder(AppBrand.ink.opacity(0.085), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: isLight ? AppBrand.ink.opacity(0.06) : .clear, radius: 14, y: 6)
        .contentShape(shape)
    }
}

private struct VaultShowcaseStage<Content: View>: View {
    let glowColor: Color
    var glowCenter = UnitPoint(x: 0.5, y: 0.58)
    var glowRadius: CGFloat = 122
    var lightGlowOpacity = 0.11
    var darkGlowOpacity = 0.22
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VaultCardMetrics.stageRadius, style: .continuous)
        let isDark = colorScheme == .dark

        ZStack {
            if isDark {
                RadialGradient(
                    colors: [Color.white.opacity(0.07), Color.black.opacity(0.45)],
                    center: UnitPoint(x: 0.5, y: 0.42),
                    startRadius: 12,
                    endRadius: 230
                )
            } else {
                RadialGradient(
                    colors: [
                        Color.white.opacity(0.75),
                        Color(red: 0.905, green: 0.889, blue: 0.860).opacity(0.86)
                    ],
                    center: UnitPoint(x: 0.5, y: 0.38),
                    startRadius: 12,
                    endRadius: 230
                )
            }

            RadialGradient(
                colors: [glowColor.opacity(isDark ? darkGlowOpacity : lightGlowOpacity), .clear],
                center: glowCenter,
                startRadius: 8,
                endRadius: glowRadius
            )

            content()
        }
        .overlay {
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.09) : AppBrand.ink.opacity(0.065),
                lineWidth: 0.5
            )
            .allowsHitTesting(false)
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

private struct VaultFilmShowcase: View {
    let trio: FilmVaultView.ShowcaseTrio
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.vaultCardPressed) private var isPressed

    var body: some View {
        VaultShowcaseStage(glowColor: trio.center.coverDetails.color) {
            GeometryReader { geometry in
                let side = min(geometry.size.height * 0.64, geometry.size.width * 0.31)
                let radius = side * 0.12
                let spread = side * (isPressed ? 0.79 : 0.74)
                let angle = isPressed ? 9.5 : 8.0
                let sideDrop = side * (isPressed ? 0.065 : 0.085)

                ZStack {
                    framed(trio.leading, side: side, radius: radius, isHero: false)
                        .scaleEffect(isPressed ? 0.875 : 0.86)
                        .rotationEffect(.degrees(-angle))
                        .offset(x: -spread, y: sideDrop)

                    framed(trio.trailing, side: side, radius: radius, isHero: false)
                        .scaleEffect(isPressed ? 0.875 : 0.86)
                        .rotationEffect(.degrees(angle))
                        .offset(x: spread, y: sideDrop)

                    framed(trio.center, side: side, radius: radius, isHero: true)
                        .offset(y: -side * (isPressed ? 0.04 : 0.02))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.smooth(duration: 0.22), value: isPressed)
            }
        }
    }

    private func framed(_ preset: FilmPreset, side: CGFloat, radius: CGFloat, isHero: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let shadowOpacity = colorScheme == .dark ? (isHero ? 0.52 : 0.38) : (isHero ? 0.23 : 0.15)

        return Rectangle()
            .fill(preset.coverDetails.color)
            .overlay {
                if let filename = preset.libraryCardImage {
                    VaultImage(filename: filename, maxPixel: 384, placeholderSystemImage: "film")
                        .id(filename)
                }
            }
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    Color.white.opacity(isHero ? 0.30 : 0.18),
                    lineWidth: isHero ? 0.75 : 0.5
                )
            }
            .shadow(color: .black.opacity(shadowOpacity), radius: isHero ? 14 : 9, y: isHero ? 7 : 4)
    }
}

/// Decorative luminous S-curve echoing MembershipCard's warm champagne-gold palette,
/// adapting to antique bronze on warm ivory in Light Mode with zero image-cache overhead.
private struct VaultSilkCurveShowcase: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.vaultCardPressed) private var isPressed

    var body: some View {
        let isDark = colorScheme == .dark
        let gold = VaultCardMetrics.champagneGold
        let bronze = VaultCardMetrics.antiqueBronze
        let deepBronze = VaultCardMetrics.deepBronze

        VaultShowcaseStage(
            glowColor: gold,
            glowCenter: UnitPoint(x: 0.67, y: 0.35),
            glowRadius: 185,
            lightGlowOpacity: isPressed ? 0.40 : 0.32,
            darkGlowOpacity: isPressed ? 0.32 : 0.24
        ) {
            Canvas { context, size in
                let w = size.width
                let h = size.height

                // Subtle precision dot matrix
                let cols = 16
                let rows = 7
                let dotColor = (isDark ? gold : deepBronze).opacity(isDark ? 0.15 : 0.13)
                for col in 1..<cols {
                    for row in 1..<rows {
                        let x = w * CGFloat(col) / CGFloat(cols)
                        let y = h * CGFloat(row) / CGFloat(rows)
                        context.fill(
                            Path(ellipseIn: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)),
                            with: .color(dotColor)
                        )
                    }
                }

                func sCurve(lift: CGFloat, drop: CGFloat, tension: CGFloat) -> Path {
                    Path { path in
                        path.move(to: CGPoint(x: -6, y: h * (0.85 - lift)))
                        path.addCurve(
                            to: CGPoint(x: w + 6, y: h * (0.15 + drop)),
                            control1: CGPoint(x: w * tension, y: h * (0.88 - lift * 0.4)),
                            control2: CGPoint(x: w * (1 - tension), y: h * (0.12 + drop * 0.4))
                        )
                    }
                }

                // Soft under-curve luminance wash
                var area = sCurve(lift: 0, drop: 0, tension: 0.48)
                area.addLine(to: CGPoint(x: w + 6, y: h + 4))
                area.addLine(to: CGPoint(x: -6, y: h + 4))
                area.closeSubpath()
                context.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: isDark
                            ? [gold.opacity(0.28), Color(red: 0.72, green: 0.45, blue: 0.24).opacity(0.10), .clear]
                            : [bronze.opacity(0.24), gold.opacity(0.11), .clear]),
                        startPoint: CGPoint(x: w * 0.65, y: h * 0.14),
                        endPoint: CGPoint(x: w * 0.5, y: h)
                    )
                )

                // Fanning silk echo ribbons
                for index in [-3, -2, -1, 1, 2, 3] {
                    let offset = CGFloat(index)
                    let echo = sCurve(
                        lift: offset * 0.045,
                        drop: offset * 0.032,
                        tension: 0.48 + offset * 0.038
                    )
                    let alpha = max(0.09, (isDark ? 0.30 : 0.28) - abs(offset) * 0.065)
                    context.stroke(
                        echo,
                        with: .color((isDark ? gold : bronze).opacity(alpha)),
                        style: StrokeStyle(lineWidth: 0.9, lineCap: .round)
                    )
                }

                // Hero luminous S-curve + bloom strokes
                let hero = sCurve(lift: 0, drop: 0, tension: 0.48)
                let glowBase = isDark ? gold : bronze
                context.stroke(hero, with: .color(glowBase.opacity(0.18)), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                context.stroke(hero, with: .color(glowBase.opacity(0.38)), style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                context.stroke(
                    hero,
                    with: .linearGradient(
                        Gradient(colors: isDark
                            ? [gold.opacity(0.78), AppBrand.paper, gold]
                            : [bronze, deepBronze, bronze]),
                        startPoint: CGPoint(x: 0, y: h),
                        endPoint: CGPoint(x: w, y: 0)
                    ),
                    style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
                )

                // Toe, midpoint, and shoulder control nodes
                let nodes: [(CGPoint, CGFloat)] = [
                    (CGPoint(x: w * 0.25, y: h * 0.755), 3.4),
                    (CGPoint(x: w * 0.50, y: h * 0.50), 4.6),
                    (CGPoint(x: w * 0.75, y: h * 0.245), 3.4)
                ]
                for (point, radius) in nodes {
                    let halo = radius + 3.5
                    context.fill(
                        Path(ellipseIn: CGRect(x: point.x - halo, y: point.y - halo, width: halo * 2, height: halo * 2)),
                        with: .color(glowBase.opacity(0.24))
                    )
                    let ring = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
                    context.fill(ring, with: .color(isDark ? Color(red: 0.12, green: 0.10, blue: 0.09) : AppBrand.paper))
                    context.stroke(ring, with: .color(isDark ? AppBrand.paper : deepBronze), lineWidth: 1.6)
                }
            }
            .animation(.smooth(duration: 0.22), value: isPressed)
        }
    }
}
