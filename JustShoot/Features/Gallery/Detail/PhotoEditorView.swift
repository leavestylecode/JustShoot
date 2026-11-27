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
    var recipe = PhotoEditRecipe()
    var session: PhotoEditSession?
    var preview: UIImage?
    var cropImage: UIImage?
    var cropImageRecipe: PhotoEditRecipe?
    var rendered: PreviewRequest?
    var saving = false
    var failure: String?
    var confirmingDiscard = false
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
                Button("Reset") { editor.recipe = .init() }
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
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 40

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Query(sort: \CustomLUT.displayName) private var customLUTs: [CustomLUT]
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    @State private var films: [FilmSource] = []
    @State private var curves: [FilmCurve] = []
    @State private var definitions: [String: PhotoEditCurve] = [:]
    @State private var editingPoints = false
    @State private var selectedPoint: Int?

    var body: some View {
        VStack(spacing: 2) {
            Group {
                if editor.session == nil { ProgressView().accessibilityLabel("Loading photo…") }
                else { controls }
            }
            .frame(maxWidth: .infinity)
            .frame(height: verticalSizeClass == .compact ? max(90, rowHeight * 2.4) : rowHeight * 3)
            HStack(spacing: 0) {
                ForEach(PhotoEditTool.allCases, id: \.self) { tool in
                    Button {
                        if editingPoints { installCurve(editor.recipe.curve) }
                        editor.tool = tool
                        editingPoints = false
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tool.icon).font(.system(size: 18, weight: .medium))
                            Text(tool.label).font(.caption2).lineLimit(1)
                        }
                        .foregroundStyle(editor.tool == tool ? Color.accentColor : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(.rect)
                    }
                    .accessibilityLabel(tool.label)
                    .accessibilityIdentifier("editor.tool.\(tool)")
                    .accessibilityAddTraits(editor.tool == tool ? .isSelected : [])
                }
            }
            .buttonStyle(.plain)
            .disabled(editor.session == nil)
        }
        .pageContentWidth(PageLayout.cameraControlsWidth)
        .disabled(editor.saving)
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
            PhotoEditFilmStrip(films: films, hasCameraOriginal: editor.session?.hasCameraOriginal == true, recipe: $editor.recipe)
        case .curve:
            HStack(spacing: 4) {
                if editingPoints, case .custom(let curve) = editor.recipe.curve {
                    PhotoshopCurveEditor(points: Binding(get: { curve.masterPoints }, set: { points in
                        var updated = curve
                        updated.masterPoints = points
                        editor.recipe.curve = .custom(updated)
                    }), selectedIndex: $selectedPoint, accent: .accentColor)
                    .padding(.leading)
                } else {
                    curveChoices
                }
                Button {
                    if editingPoints {
                        installCurve(editor.recipe.curve)
                    } else if case .preset = editor.recipe.curve {
                        editor.recipe.curve = .custom(CustomFilmCurve(name: String(localized: "Custom curve")))
                    }
                    selectedPoint = nil
                    editingPoints.toggle()
                } label: { Image(systemName: editingPoints ? "checkmark" : "pencil").frame(width: 44, height: 44) }
                .accessibilityLabel(editingPoints ? Text("Done") : Text("Custom curve"))
            }
        case .adjustments:
            VStack(spacing: 0) {
                adjustment(.exposure, value: $editor.recipe.exposure)
                adjustment(.hue, value: $editor.recipe.hue)
                adjustment(.tint, value: $editor.recipe.tint)
            }
            .padding(.horizontal, 16)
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
                        ForEach(curves) { curve in
                            let selected = definitions[curve.id] == editor.recipe.curve
                            Button {
                                if let value = definitions[curve.id] { editor.recipe.curve = value }
                            } label: {
                                VStack(spacing: 4) {
                                    PhotoCurveThumbnail(curve: curve, selected: selected).frame(width: 54, height: 54)
                                    Text(verbatim: curve.displayName).font(.caption2)
                                        .lineLimit(1).minimumScaleFactor(0.75)
                                }
                                .frame(width: width)
                            }
                            .buttonStyle(.plain)
                            .id(curve.id)
                            .accessibilityLabel(curve.displayName)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .onAppear { proxy.scrollTo(editor.recipe.curve.resolved.id, anchor: .leading) }
            }
        }
        .frame(height: 78)
        .padding(.leading, 8)
    }

    private func adjustment(_ kind: PhotoAdjustmentSlider.Kind, value: Binding<Double>) -> some View {
        HStack(spacing: 10) {
            Text(kind == .exposure ? LocalizedStringResource("Exposure") : kind.label).font(.caption).lineLimit(2)
                .frame(width: 72, alignment: .leading).accessibilityHidden(true)
            PhotoAdjustmentSlider(kind: kind, value: value)
            Text(verbatim: kind.reading(value.wrappedValue)).font(.caption.monospacedDigit())
                .frame(minWidth: 50, alignment: .trailing).accessibilityHidden(true)
        }
        .frame(maxHeight: .infinity)
    }

    private func installCurve(_ definition: PhotoEditCurve) {
        let curve = definition.resolved
        definitions[curve.id] = definition
        if let index = curves.firstIndex(where: { $0.id == curve.id }) { curves[index] = curve }
        else { curves.append(curve) }
    }

    private func load() async {
        let available = FilmPagePreferences.catalogPresets.map(FilmSource.preset) + customLUTs.map(FilmSource.from)
        do {
            let session = try await PhotoEditSession.open(id: editor.assetID, films: available)
            try Task.checkCancellation()
            films = available
            curves = FilmCurveLibrary.shared.visibleCurves
            for entry in FilmCurveLibrary.shared.visibleEntries {
                switch entry {
                case .builtIn(let preset): definitions[entry.id] = .preset(preset)
                case .custom(let curve): definitions[entry.id] = .custom(curve)
                }
            }
            installCurve(session.initialRecipe.curve)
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
