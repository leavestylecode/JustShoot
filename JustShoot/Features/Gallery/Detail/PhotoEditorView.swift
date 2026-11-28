import SwiftData
import SwiftUI

enum PhotoEditTool: CaseIterable {
    case film, curve, adjustments, crop

    var label: LocalizedStringKey {
        switch self {
        case .film: "Film LUT"
        case .curve: "Tone Curve"
        case .adjustments: "Adjust"
        case .crop: "Crop"
        }
    }

    var icon: String {
        switch self {
        case .film: "camera.filters"
        case .curve: "point.topleft.down.to.point.bottomright.curvepath"
        case .adjustments: "slider.horizontal.3"
        case .crop: "crop"
        }
    }
}

@MainActor @Observable
final class PhotoEditorState {
    struct Insets: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
    }
    var insets = Insets()
    let assetID: String
    var tool = PhotoEditTool.film
    var adjustment = PhotoAdjustmentSlider.Kind.exposure
    var recipe = PhotoEditRecipe()
    var session: PhotoEditSession?
    var preview: UIImage?
    var cropImage: UIImage?
    var cropImageRecipe: PhotoEditRecipe?
    var rendered: PreviewRequest?
    var saving = false
    var failure: String?
    var confirmingDiscard = false
    var usesSavedAdjustmentRange = true
    var attempt = 0

    struct PreviewRequest: Equatable {
        let recipe: PhotoEditRecipe
        let cropping: Bool
    }

    var request: PreviewRequest? {
        guard session != nil else { return nil }
        return PreviewRequest(recipe: previewRecipe, cropping: tool == .crop)
    }

    let previews = AsyncStream<PreviewRequest>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(assetID: String) { self.assetID = assetID }

    // The crop canvas moves the frame directly, without decoding or grading while dragging.
    var previewRecipe: PhotoEditRecipe {
        tool == .crop ? uncroppedRecipe : recipe
    }

    var uncroppedRecipe: PhotoEditRecipe {
        var full = recipe
        full.crop.aspect = .original
        full.crop.freeRatio = nil
        full.crop.x = 0.5
        full.crop.y = 0.5
        full.crop.zoom = 1
        return full
    }

    func framedCropPreview() -> UIImage? {
        guard cropImageRecipe == uncroppedRecipe, let pixels = cropImage?.cgImage else { return nil }
        let extent = CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        let rect = recipe.crop.rect(in: extent)
        let topLeft = CGRect(x: rect.minX, y: extent.height - rect.maxY, width: rect.width, height: rect.height)
        return pixels.cropping(to: topLeft).map { UIImage(cgImage: $0) }
    }

    func cancel(or close: () -> Void) {
        guard !saving else { return }
        if let session, recipe != session.initialRecipe { confirmingDiscard = true }
        else { close() }
    }
}

struct PhotoEditorActions: View {
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    let onSave: (UIImage?) -> Void

    var body: some View {
        HStack {
            Button { editor.cancel(or: onCancel) } label: { Text("Cancel").frame(minHeight: 44).contentShape(.rect) }
            Spacer()
            if editor.tool == .crop {
                Button { editor.recipe.crop.flipHorizontally() } label: {
                    cropIcon("arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .accessibilityLabel("Flip horizontally")
                Button { editor.recipe.crop.rotateLeft() } label: { cropIcon("rotate.left") }
                    .accessibilityLabel("Rotate left")
                Menu {
                    Button(editor.recipe.crop.aspect == .freeform ? "Lock aspect ratio" : "Unlock aspect ratio") {
                        changeAspect(editor.recipe.crop.aspect == .freeform ? .locked : .freeform)
                    }
                    Picker("Aspect ratio", selection: Binding(get: { editor.recipe.crop.aspect }, set: changeAspect)) {
                        ForEach(PhotoCropAspect.allCases.filter { $0 != .locked || editor.recipe.crop.aspect == .locked }, id: \.self) { Text($0.label).tag($0) }
                    }
                } label: { cropIcon("aspectratio") }
                .accessibilityLabel("Aspect ratio")
                .accessibilityValue(editor.recipe.crop.aspect.label)
            } else if editor.recipe != PhotoEditRecipe() {
                Button("Reset") {
                    editor.usesSavedAdjustmentRange = false
                    editor.recipe = .init()
                }
            }
            Spacer()
            Button(action: save) {
                Text("Done").fontWeight(.semibold)
                    .opacity(editor.saving ? 0 : 1)
                    .overlay { if editor.saving { ProgressView() } }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .disabled(editor.session == nil)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal)
        .frame(minHeight: 44)
        .disabled(editor.saving)
        .confirmationDialog("Discard photo edits?", isPresented: $editor.confirmingDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive, action: onCancel)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func cropIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 44, height: 44).contentShape(.rect)
    }

    private func changeAspect(_ aspect: PhotoCropAspect) {
        guard let size = editor.cropImage?.size else { return }
        editor.recipe.crop.changeAspect(to: aspect, in: size)
    }

    private func save() {
        guard let session = editor.session, !editor.saving else { return }
        let edit = editor.recipe
        guard edit != session.initialRecipe else { onCancel(); return }
        editor.saving = true
        Task {
            defer { editor.saving = false }
            do {
                let poster: UIImage?
                if editor.rendered == .init(recipe: edit, cropping: false), let preview = editor.preview {
                    poster = preview
                } else if let framed = editor.framedCropPreview() {
                    poster = framed
                } else {
                    let result = try await session.preview(edit)
                    poster = UIImage(cgImage: result.image)
                }
                try await session.save(edit)
                onSave(poster)
            } catch { editor.failure = error.localizedDescription }
        }
    }
}

/// Controls for the current gallery page. The page owns the image viewport for both modes.
struct PhotoEditorView: View {
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 50
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Query(sort: \CustomLUT.displayName) private var customLUTs: [CustomLUT]
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    @State private var films: [FilmSource] = []
    @ObservedObject private var filmSettings = FilmPageSettings.shared
    @ObservedObject private var curveLibrary = FilmCurveLibrary.shared
    @State private var showsCurveManager = false

    var body: some View {
        VStack(spacing: 2) {
            Group {
                if editor.session == nil { ProgressView().accessibilityLabel("Loading photo…") }
                else { controls }
            }
            .frame(maxWidth: .infinity)
            .frame(height: verticalSizeClass == .compact ? max(108, rowHeight * 2.2) : rowHeight * 2.65)
            HStack(spacing: 0) {
                ForEach(PhotoEditTool.allCases, id: \.self) { tool in
                    Button {
                        editor.tool = tool
                    } label: {
                        VStack(spacing: 2) {
                            Circle().fill(Color(uiColor: .systemYellow))
                                .frame(width: 4, height: 4)
                                .opacity(editor.tool == tool ? 1 : 0)
                            Image(systemName: tool.icon).font(.system(size: 18, weight: .medium))
                            Text(tool.label).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(editor.tool == tool ? Color.primary : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(.rect)
                    }
                    .accessibilityLabel(tool.label)
                    .accessibilityIdentifier("editor.tool.\(tool)")
                    .accessibilityAddTraits(editor.tool == tool ? .isSelected : [])
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .frame(maxWidth: 270)
            .cameraControlSurface()
            .disabled(editor.session == nil)
        }
        .pageContentWidth(PageLayout.cameraControlsWidth)
        .disabled(editor.saving)
        .sheet(isPresented: $showsCurveManager) {
            NavigationStack { FilmCurveLibraryView(showsDoneButton: true) }
                .environmentObject(curveLibrary)
        }
        .task(id: editor.attempt) { await load() }
        .onChange(of: editor.request, initial: true) { _, request in
            if let request { editor.previews.continuation.yield(request) }
        }
        .task {
            // Keep showing completed frames while dragging, and skip superseded requests in the queue.
            for await request in editor.previews.stream {
                guard !Task.isCancelled else { break }
                await renderPreview(request)
            }
        }
        .alert("Photo action failed", isPresented: Binding(get: { editor.failure != nil }, set: { if !$0 { editor.failure = nil } })) {
            if editor.session == nil {
                Button("Retry") { editor.attempt += 1 }
                Button("Cancel", role: .cancel, action: onCancel)
            } else { Button("OK", role: .cancel) {} }
        } message: { Text(editor.failure ?? "") }
    }

    @ViewBuilder private var controls: some View {
        switch editor.tool {
        case .film:
            let choices = filmSettings.preferences.ordered(films).filter(filmSettings.preferences.isVisible)
            PhotoEditFilmStrip(films: choices, hasCameraOriginal: editor.session?.hasCameraOriginal == true, recipe: $editor.recipe)
        case .curve:
            curveChoices
        case .adjustments:
            adjustmentControls
        case .crop:
            VStack(spacing: 2) {
                HStack {
                    Text("Straighten")
                    Spacer()
                    Button("Reset crop") { editor.recipe.crop = .init() }
                        .disabled(editor.recipe.crop == .init())
                }
                HStack {
                    Slider(value: $editor.recipe.crop.straighten, in: -45...45, step: 0.5)
                        .accessibilityLabel("Straighten")
                    Text(verbatim: editor.recipe.crop.straighten.formatted() + "°").monospacedDigit()
                }
            }
            .font(.subheadline).padding(.horizontal, 24)
        }
    }

    private var curveChoices: some View {
        GeometryReader { geometry in
            let columns = max(1, Int(geometry.size.width / 66))
            let width = geometry.size.width / CGFloat(columns)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(curveLibrary.visibleEntries) { entry in
                            let selected = entry.editCurve == editor.recipe.curve
                            Button { editor.recipe.curve = entry.editCurve } label: {
                                VStack(spacing: 4) {
                                    if let data = curveLibrary.previewData(for: entry) {
                                        PhotoCurveThumbnail(data: data, preset: CurvePreset(rawValue: entry.id), selected: selected)
                                            .frame(width: 54, height: 54)
                                    }
                                    Text(verbatim: entry.displayName).font(.caption2)
                                        .lineLimit(1).minimumScaleFactor(0.75)
                                }
                                .frame(width: width)
                            }
                            .buttonStyle(.plain)
                            .id(entry.id)
                            .accessibilityLabel(entry.displayName)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                        Button { showsCurveManager = true } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "slider.horizontal.3")
                                    .frame(width: 54, height: 54)
                                    .background(.quaternary, in: .rect(cornerRadius: 8))
                                Text("Manage").font(.caption2)
                            }
                            .frame(width: width)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Manage Curves")
                        .accessibilityIdentifier("editor.manageCurves")
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .onAppear {
                    if let selected = curveLibrary.visibleEntries.first(where: { $0.editCurve == editor.recipe.curve }) {
                        proxy.scrollTo(selected.id, anchor: .leading)
                    }
                }
            }
        }
        .frame(height: 78)
        .padding(.leading, 8)
    }

    private var adjustmentControls: some View {
        let adjustment = editor.adjustment
        let position = Binding<PhotoAdjustmentSlider.Kind?>(get: { editor.adjustment }, set: {
            if let kind = $0 { editor.adjustment = kind }
        })
        let initial = editor.usesSavedAdjustmentRange ? editor.session?.initialRecipe[keyPath: adjustment.recipeKey] ?? 0 : 0
        return VStack(spacing: 0) {
            Text(adjustment.label)
                .font(.subheadline.weight(.medium))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
            GeometryReader { geometry in
                let slot = min(70, max(48, (geometry.size.width - 50) / 4))
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(PhotoAdjustmentSlider.Kind.allCases, id: \.self) { kind in
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { editor.adjustment = kind }
                            } label: {
                                adjustmentDial(kind)
                                    .frame(width: slot, height: geometry.size.height)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("editor.adjustment.\(kind)")
                            .accessibilityLabel(Text(kind.label))
                            .accessibilityValue(kind.reading(editor.recipe[keyPath: kind.recipeKey]))
                            .accessibilityAddTraits(kind == adjustment ? .isSelected : [])
                        }
                    }
                    .scrollTargetLayout()
                }
                .safeAreaPadding(.horizontal, max(0, (geometry.size.width - slot) / 2))
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: position, anchor: .center)
            }
            .frame(height: verticalSizeClass == .compact ? 48 : 60)
            PhotoAdjustmentSlider(kind: adjustment, initial: initial, value: $editor.recipe[dynamicMember: adjustment.recipeKey])
                .id(adjustment)
                .frame(height: 44)
                .accessibilityIdentifier("editor.adjustment.ruler")
        }
        .padding(.horizontal, 16)
    }

    private func adjustmentDial(_ kind: PhotoAdjustmentSlider.Kind) -> some View {
        let reading = editor.recipe[keyPath: kind.recipeKey]
        let selected = kind == editor.adjustment
        let accent = kind.indicatorColor(for: reading)
        let amount = min(1, abs(reading) / kind.limit)
        let diameter: CGFloat = verticalSizeClass == .compact ? 44 : 50
        return ZStack {
            Circle()
                .fill(Color(uiColor: .tertiarySystemFill))
                .overlay { Circle().strokeBorder(.secondary.opacity(selected ? 0.8 : 0.45), lineWidth: 1.25) }
            if reading != 0 {
                Circle()
                    .inset(by: 0.75)
                    .trim(from: reading < 0 ? 1 - amount : 0, to: reading < 0 ? 1 : amount)
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            if selected && reading != 0 {
                Text(verbatim: kind.dialReading(reading))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(kind == .exposure ? accent : Color.primary)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .padding(.horizontal, 3)
            } else {
                Image(systemName: kind.symbol).font(.system(size: 20, weight: .medium))
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private func load() async {
        let available = FilmPreset.allCases.map(FilmSource.preset) + customLUTs.map(FilmSource.from)
        do {
            let session = try await PhotoEditSession.open(id: editor.assetID, films: available)
            try Task.checkCancellation()
            films = available
            editor.recipe = session.initialRecipe
            editor.session = session
        } catch {
            if !Task.isCancelled { editor.failure = error.localizedDescription }
        }
    }

    private func renderPreview(_ request: PhotoEditorState.PreviewRequest) async {
        guard let session = editor.session else { return }
        let edit = request.recipe, cropping = request.cropping
        guard editor.request == request else { return }
        // Keep the detail's already displayed, full-quality photo on first entry and after undo.
        if !cropping && edit == session.initialRecipe {
            editor.preview = nil
            editor.rendered = request
            return
        }
        if !cropping, let framed = editor.framedCropPreview() {
            editor.preview = framed
            editor.rendered = request
            return
        }
        do {
            let result = try await session.preview(edit)
            try Task.checkCancellation()
            guard cropping == (editor.tool == .crop) else { return }
            let image = UIImage(cgImage: result.image)
            if cropping {
                editor.cropImage = image
                editor.cropImageRecipe = edit
            } else { editor.preview = image }
            editor.rendered = request
        } catch {
            if !Task.isCancelled, editor.request == request { editor.failure = error.localizedDescription }
        }
    }
}
