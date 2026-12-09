import SwiftUI
import SwiftData

struct FilmHomeView: View {
    @State private var path: [FilmSource] = []
    @State private var zoomedFilm: FilmSource?
    @Namespace private var coverZoom
    @StateObject private var settings: FilmPageSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @Environment(\.usesAdaptivePhoneToolbar) private var usesSystemToolbar
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .body) private var gridScale = 1.0
    @Query(sort: \CustomLUT.createdAt, order: .reverse) private var customLUTs: [CustomLUT]
    @State private var initialCustomFilters: [HomeCustomFilter]
    @State private var usesLiveCustomFilters = false
    @State private var showsManagement = false
    @State private var pendingDelete: FilmSource?

    private func gridColumns(availableWidth: CGFloat, style: FilmTileStyle) -> [GridItem] {
        let isRegular = sizeClass == .regular
        let count = PageLayout.homeColumns(width: availableWidth, isRegular: isRegular, scale: gridScale,
            minimumTileWidth: FilmTileLayout.minimumWidth(locale: locale, style: style), size: style.size)
        return Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: count)
    }

    init(customFilters: [HomeCustomFilter], settings: FilmPageSettings? = nil) {
        _settings = StateObject(wrappedValue: settings ?? .shared)
        _initialCustomFilters = State(initialValue: customFilters)
    }

    private var visibleCustomFilters: [HomeCustomFilter] {
        usesLiveCustomFilters ? customLUTs.filter { !$0.isDeleted }.map(HomeCustomFilter.init) : initialCustomFilters
    }

    private var zoomNamespace: Namespace.ID? {
        if #available(iOS 18.0, *), !reduceMotion { return coverZoom }
        return nil
    }

    var body: some View {
        let sources = FilmPagePreferences.catalogPresets.map(FilmSource.preset) + visibleCustomFilters.map(\.source)
        let visibleFilms = settings.preferences.ordered(sources).filter(settings.preferences.isVisible)
        let hasOfficialFilms = visibleFilms.contains { if case .preset = $0 { return true }; return false }
        var style = settings.preferences.tileStyle
        style.showsSubtitle = style.showsSubtitle && hasOfficialFilms

        return NavigationStack(path: $path) {
            GeometryReader { geometry in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) {
                        if visibleFilms.isEmpty {
                            PageNotice(title: "No films shown", systemImage: "camera.filters")
                                .frame(maxWidth: .infinity)
                        } else {
                            LazyVGrid(columns: gridColumns(availableWidth: geometry.size.width, style: style),
                                spacing: FilmTileLayout.rowSpacing(showsText: style.showsText)) {
                                ForEach(visibleFilms) { source in
                                    Button {
                                        if zoomNamespace != nil {
                                            zoomedFilm = source
                                        } else {
                                            path.append(source)
                                        }
                                    } label: {
                                        switch source {
                                        case .preset(let preset):
                                            FilmPresetTile(preset: preset, style: style, zoomNamespace: zoomNamespace)
                                        case .custom(let id, let name, let iso, let fileName):
                                            CustomLUTTile(lut: HomeCustomFilter(id: id, displayName: name, iso: iso, fileName: fileName),
                                                style: style, zoomNamespace: zoomNamespace)
                                        }
                                    }
                                    .buttonStyle(ThumbnailButtonStyle())
                                    .accessibilityIdentifier("films.film.\(source.id)")
                                    .contextMenu {
                                        if case .preset(let preset) = source {
                                            Button { settings.setVisible(preset, false) } label: {
                                                Label("Remove from Films", systemImage: "minus.circle")
                                            }
                                        } else {
                                            Button(role: .destructive) { pendingDelete = source } label: {
                                                Label("Delete", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, sizeClass == .regular ? 24 : 14)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: visibleFilms.isEmpty ? geometry.size.height : nil)
                }
                .appPageBackground()
                .navigationTitle("Films")
                .navigationBarTitleDisplayMode(.inline)
                .softScrollEdges()
                .toolbar {
                    ToolbarItem(placement: usesSystemToolbar ? .automatic : .topBarLeading) {
                        appearanceMenu
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showsManagement = true } label: {
                            Label("Manage Films", systemImage: "arrow.up.arrow.down")
                                .toolbarControlSurface()
                        }
                        .accessibilityLabel("Manage Films")
                        .accessibilityIdentifier("films.manage")
                        .disabled(visibleFilms.isEmpty)
                    }
                }
                .navigationDestination(for: FilmSource.self) { source in
                    CameraView(source: source, filmSettings: settings)
                }
                // The full-screen presentation lets the system disable zoom's drag-to-dismiss gesture.
                .fullScreenCover(item: $zoomedFilm) { source in
                    if #available(iOS 18.0, *) {
                        NavigationStack {
                            CameraView(source: source, filmSettings: settings)
                                .environment(\.cameraPresentation, Binding(
                                    get: { zoomedFilm != nil },
                                    set: { if !$0 { zoomedFilm = nil } }
                                ))
                        }
                        .interactiveDismissDisabled()
                        .navigationTransition(.zoom(sourceID: source.id, in: coverZoom))
                    }
                }
                .sheet(isPresented: $showsManagement) {
                    FilmManagementView(settings: settings, sources: sources, onDelete: deleteCustomLUT)
                }
                .modifier(FilmDeletionConfirmation(pending: $pendingDelete, onDelete: deleteCustomLUT))
            }
            .mainTabRoot(.films)
        }
        .tabNavigationDepth(path.count)
        .task {
            // Keep the prepared rows until the live query actually has a result. An initial
            // empty delivery must not flash away already prepared custom filters.
            if !customLUTs.isEmpty || initialCustomFilters.isEmpty { usesLiveCustomFilters = true }
            else if let current = try? modelContext.fetch(FetchDescriptor<CustomLUT>(sortBy: [SortDescriptor(\CustomLUT.createdAt, order: .reverse)])) {
                initialCustomFilters = current.filter { !$0.isDeleted }.map(HomeCustomFilter.init)
                if initialCustomFilters.isEmpty { usesLiveCustomFilters = true }
            }
        }
        .onChange(of: customLUTs.filter { !$0.isDeleted }.map(\.id)) { oldIDs, newIDs in
            if !newIDs.isEmpty || !oldIDs.isEmpty || initialCustomFilters.isEmpty { usesLiveCustomFilters = true }
        }
    }

    private var appearanceMenu: some View {
        Menu {
            Section("Text Display") {
                Toggle("Show Titles", isOn: $settings.preferences.tileStyle.showsTitle)
                    .accessibilityIdentifier("films.showTitles")
                Toggle("Show Subtitles", isOn: $settings.preferences.tileStyle.showsSubtitle)
                    .accessibilityIdentifier("films.showSubtitles")
            }
            Picker("Cover Size", selection: $settings.preferences.tileStyle.size) {
                Text("Small").tag(FilmTileSize.small)
                Text("Medium").tag(FilmTileSize.medium)
                Text("Large").tag(FilmTileSize.large)
            }
            .pickerStyle(.menu)
            Picker("Cover Corners", selection: $settings.preferences.tileStyle.roundedCorners) {
                Text("Rounded Corners").tag(true)
                Text("Square Corners").tag(false)
            }
            .pickerStyle(.menu)
        } label: {
            Label("View Options", systemImage: "slider.horizontal.3")
                .toolbarControlSurface()
        }
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel("View Options")
        .accessibilityIdentifier("films.appearance")
    }

    private func deleteCustomLUT(_ id: UUID) throws {
        _ = try CustomLUTPersistence.deletePreparedCustomFilter(id: id, queried: customLUTs, in: modelContext)
        initialCustomFilters.removeAll { $0.id == id }
        settings.removeCustomFilm(id: id)
    }
}
