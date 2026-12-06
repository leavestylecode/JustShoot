import SwiftUI

struct FilmCardDetailView: View {
    private static let pageInset: CGFloat = 20

    let preset: FilmPreset
    @ObservedObject private var settings: FilmPageSettings
    @State private var pendingVisibility: PendingFilmVisibility?
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(preset: FilmPreset, settings: FilmPageSettings? = nil) {
        self.preset = preset
        self.settings = settings ?? .shared
    }

    var body: some View {
        let packaging = preset.coverDetails
        let coverColor = packaging.color
        let scheme = packaging.contentScheme
        let shade: Color = scheme == .dark ? .black : .white
        let page = GeometryReader { geometry in
            let wide = PageLayout.usesLandscapeColumns(in: geometry.size, isRegular: sizeClass == .regular)
            let pageWidth = wide ? PageLayout.browseWidth
                : min(PageLayout.readingWidth, max(PageLayout.detailCoverWidth, geometry.size.height))
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 32))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
            ScrollView {
                VStack(spacing: 64) {
                    layout {
                        cover
                            .frame(maxWidth: wide ? PageLayout.detailCoverWidth : .infinity)
                        VStack(alignment: .leading, spacing: 30) {
                            filmInfo(packaging)
                            FilmSceneGallery(preset: preset)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    FilmDetailShootingButton(
                        source: .preset(preset),
                        identifier: "filmLibrary.use.\(preset.id)"
                    )
                }
                .padding(.top, 12)
                .padding(.bottom, 44)
                .padding(.horizontal, Self.pageInset)
                .frame(maxWidth: pageWidth)
                .frame(maxWidth: .infinity)
            }
        }
        .background {
            coverColor.overlay {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.25),
                    .init(color: shade.opacity(0.16), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea()
        }
        .navigationTitle(Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(scheme, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                membership
            }
        }
        .matchingNavigationBackButton()
        .modifier(FilmVisibilityConfirmation(pending: $pendingVisibility) { change in
            withAnimation(.smooth(duration: 0.22)) {
                settings.setVisible(preset, change.makeVisible)
            }
        })
        .environment(\.colorScheme, scheme)

        if #available(iOS 26.0, *) {
            page.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            page
                .toolbarBackground(coverColor, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
    }

    private var cover: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Group {
            if let filename = preset.libraryCardImage {
                VaultImage(filename: filename, maxPixel: 1024, isHero: true)
            } else {
                Rectangle().fill(.quaternary).overlay { Image(systemName: "film") }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.2), lineWidth: 1) }
        .accessibilityLabel(Text(verbatim: preset.displayName))
    }

    private func filmInfo(_ packaging: FilmCoverDetails) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: packaging.brand.uppercased())
                    .font(.caption.weight(.bold))
                    .tracking(1.8)
                Text(verbatim: preset.coverTitle)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if preset.rawSimulation == nil {
                let specs = [packaging.format, packaging.process].compactMap { $0 }
                if !specs.isEmpty {
                    Text(verbatim: specs.joined(separator: " · "))
                        .font(.caption.monospaced().weight(.medium))
                }
            }

            Text(preset.introduction)
                .font(.body)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var membership: some View {
        let shown = settings.preferences.isVisible(.preset(preset))
        return Button {
            pendingVisibility = PendingFilmVisibility(item: .official(preset), makeVisible: !shown)
        } label: {
            Image(systemName: shown ? "eye.slash" : "plus")
                .toolbarControlSurface()
                .contentTransition(.symbolEffect(.replace))
        }
        .sensoryFeedback(.selection, trigger: shown)
        .accessibilityLabel(
            shown ? Text("Hide \(preset.displayName) from Films") : Text("Add \(preset.displayName) to Films")
        )
        .accessibilityIdentifier(shown ? "filmLibrary.hide.\(preset.id)" : "filmLibrary.add.\(preset.id)")
    }
}

struct CustomLUTDetailView: View {
    private static let pageInset: CGFloat = 20

    let lut: HomeCustomFilter
    @ObservedObject private var settings: FilmPageSettings
    let onDelete: (UUID) throws -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var pendingVisibility: PendingFilmVisibility?
    @State private var pendingDelete: FilmSource?

    init(
        lut: HomeCustomFilter,
        settings: FilmPageSettings? = nil,
        onDelete: @escaping (UUID) throws -> Void
    ) {
        self.lut = lut
        self.settings = settings ?? .shared
        self.onDelete = onDelete
    }

    var body: some View {
        let palette = VaultCustomLUTPalette.forID(lut.id)
        let shown = settings.preferences.isVisible(lut.source)
        let page = GeometryReader { geometry in
            let wide = PageLayout.usesLandscapeColumns(in: geometry.size, isRegular: sizeClass == .regular)
            let pageWidth = wide ? PageLayout.browseWidth
                : min(PageLayout.readingWidth, max(PageLayout.detailCoverWidth, geometry.size.height))
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 32))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))

            ScrollView {
                VStack(spacing: 64) {
                    layout {
                        cover
                            .frame(maxWidth: wide ? PageLayout.detailCoverWidth : .infinity)
                        info
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    FilmDetailShootingButton(
                        source: lut.source,
                        identifier: "filmLibrary.use.\(lut.id.uuidString)"
                    )
                }
                .padding(.top, 12)
                .padding(.bottom, 44)
                .padding(.horizontal, Self.pageInset)
                .frame(maxWidth: pageWidth)
                .frame(maxWidth: .infinity)
            }
        }
        .background {
            LinearGradient(
                colors: [palette.top, palette.bottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .overlay {
                RadialGradient(
                    colors: [palette.glow.opacity(0.22), .clear],
                    center: UnitPoint(x: 0.72, y: 0.18),
                    startRadius: 20,
                    endRadius: 360
                )
            }
            .ignoresSafeArea()
        }
        .navigationTitle(Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    pendingVisibility = PendingFilmVisibility(item: .custom(lut), makeVisible: !shown)
                } label: {
                    Image(systemName: shown ? "eye.slash" : "plus")
                        .toolbarControlSurface()
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(
                    shown ? Text("Hide \(lut.displayName) from Films") : Text("Add \(lut.displayName) to Films")
                )
                .accessibilityIdentifier(
                    shown ? "filmLibrary.hide.\(lut.id.uuidString)" : "filmLibrary.add.\(lut.id.uuidString)"
                )
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        pendingDelete = lut.source
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .toolbarControlSurface()
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("filmLibrary.more.\(lut.id.uuidString)")
            }
        }
        .matchingNavigationBackButton()
        .modifier(FilmVisibilityConfirmation(pending: $pendingVisibility) { change in
            withAnimation(.smooth(duration: 0.22)) {
                settings.setCustomVisible(lut.id, change.makeVisible)
            }
        })
        .modifier(FilmDeletionConfirmation(pending: $pendingDelete) { id in
            try onDelete(id)
            dismiss()
        })
        .sensoryFeedback(.selection, trigger: shown)
        .environment(\.colorScheme, .dark)

        if #available(iOS 26.0, *) {
            page.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            page
                .toolbarBackground(palette.top, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
    }

    private var cover: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VaultCustomLUTCover(lut: lut)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.18), lineWidth: 1) }
            .accessibilityLabel(Text(verbatim: lut.displayName))
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: lut.displayName)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            let spec = lut.dimension.flatMap { $0 > 0 ? "\($0)³ LUT" : nil } ?? "3D LUT"
            Text(verbatim: spec)
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.secondary)
        }
    }
}

struct PendingFilmVisibility: Equatable {
    let item: VaultFilmItem
    let makeVisible: Bool
}

/// Shared confirmation prompt for both adding and hiding films across the library and detail views.
struct FilmVisibilityConfirmation: ViewModifier {
    @Binding var pending: PendingFilmVisibility?
    let onConfirm: (PendingFilmVisibility) -> Void

    func body(content: Content) -> some View {
        content.alert(
            alertTitle,
            isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { pending = nil } }
            ),
            presenting: pending
        ) { change in
            Button("Cancel", role: .cancel) {}
            Button(change.makeVisible ? "Add" : "Hide") {
                onConfirm(change)
                pending = nil
            }
        }
    }

    private var alertTitle: Text {
        guard let pending else { return Text(verbatim: "") }
        return pending.makeVisible
            ? Text("Add “\(pending.item.displayName)” to your films?")
            : Text("Hide “\(pending.item.displayName)” from your films?")
    }
}

private struct FilmDetailShootingButton: View {
    let source: FilmSource
    let identifier: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let label = Label("Start Shooting", systemImage: "camera.fill")
            .font(.headline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 18)

        Group {
            if #available(iOS 26.0, *), !reduceTransparency {
                NavigationLink(value: source) { label }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            } else {
                NavigationLink(value: source) {
                    label
                        .padding(.horizontal, 20)
                        .frame(minHeight: 50)
                        .cameraControlSurface(interactive: true)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityIdentifier(identifier)
    }
}

private struct FilmSceneGallery: View {
    let preset: FilmPreset
    @ScaledMetric(relativeTo: .subheadline) private var comparisonWidth: CGFloat = 168
    @State private var selectedTag: FilmSceneTag?
    @State private var showsOriginal = false

    var body: some View {
        let recommendations = preset.recommendations
        return VStack(alignment: .leading, spacing: 12) {
            if let selection = recommendations.first(where: { $0.tag == selectedTag }) ?? recommendations.first {
                FilmSceneTagLayout {
                    sceneButtons(recommendations, selected: selection.tag)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Recommended scenes")

                let scene = selection.scene
                VaultImage(filename: scene.filename, maxPixel: 1024, gradedWith: showsOriginal ? nil : preset, isHero: true)
                    .id(scene)
                    .id(showsOriginal)
                    .aspectRatio(1.5, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 12))
                    .accessibilityLabel(Text(scene.title))

                comparison
                    .frame(maxWidth: comparisonWidth)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func sceneButtons(_ recommendations: [FilmRecommendation], selected: FilmSceneTag) -> some View {
        ForEach(recommendations) { item in
            let active = item.tag == selected
            Button { selectedTag = item.tag } label: {
                Text(item.tag.title)
                    .font(.subheadline.weight(active ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.primary)
                    .padding(.vertical, 6)
                    .overlay(alignment: .bottom) {
                        if active {
                            Capsule().fill(.primary).frame(height: 2)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("filmLibrary.scene.\(item.tag.rawValue)")
        }
    }

    private var comparison: some View {
        AppSegmentedPicker(title: "Sample appearance", selection: $showsOriginal, options: [true, false]) { original in
            original ? Text("Unfiltered") : Text("Film look")
        }
        .accessibilityIdentifier("filmLibrary.compare")
    }
}

/// Spread one row across the sample. Wrapped rows keep their natural widths and reading order.
struct FilmSceneTagLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        let spacing: CGFloat = 6
        let sizes = subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified)
            return ideal.width > width
                ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) : ideal
        }
        func rowWidth(_ row: ArraySlice<CGSize>) -> CGFloat {
            row.reduce(CGFloat(max(0, row.count - 1)) * spacing) { $0 + $1.width }
        }
        let naturalWidth = rowWidth(sizes[...])
        let fitsOneRow = width.isFinite && naturalWidth <= width && !sizes.isEmpty
        let extraWidth = fitsOneRow ? (width - naturalWidth) / CGFloat(sizes.count) : 0
        let middle = (sizes.count + 1) / 2
        let balancesTwoRows = naturalWidth > width
            && rowWidth(sizes[..<middle]) <= width && rowWidth(sizes[middle...]) <= width
        var origin = CGPoint.zero
        var rowBottom: CGFloat = 0
        return sizes.enumerated().map { index, size in
            let startsNextRow = (balancesTwoRows && index == middle) || origin.x + size.width > width
            if !fitsOneRow, origin.x > 0, startsNextRow {
                origin = CGPoint(x: 0, y: rowBottom + 2)
            }
            let frame = CGRect(origin: origin, size: CGSize(width: size.width + extraWidth, height: size.height))
            rowBottom = max(rowBottom, frame.maxY)
            origin.x = frame.maxX + spacing
            return frame
        }
    }
}
