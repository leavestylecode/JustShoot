import SwiftData
import SwiftUI

enum PhotoEditTool: CaseIterable {
    case film, curve, adjustments, crop

    var label: LocalizedStringKey {
        switch self {
        case .film: "Films"
        case .curve: "Curves"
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

enum PhotoEditorPrimaryAction {
    case inactive, save, reset

    init(recipe: PhotoEditRecipe, saved: PhotoEditRecipe?, cropSize: CGSize? = nil) {
        guard let saved else { self = .inactive; return }
        func matches(_ a: PhotoEditRecipe, _ b: PhotoEditRecipe) -> Bool {
            guard a.crop.matchesFraming(of: b.crop, in: cropSize) else { return false }
            var comparable = a
            comparable.crop = b.crop
            return comparable == b
        }
        if matches(recipe, saved) { self = matches(saved, .init()) ? .inactive : .reset }
        else { self = .save }
    }

    var fill: Color? {
        switch self {
        case .inactive: nil
        case .save: .yellow
        case .reset: .red
        }
    }

    var foreground: Color {
        switch self {
        case .inactive: .primary.opacity(0.6)
        case .save: .black
        case .reset: .white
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
    var tool = PhotoEditTool.film {
        didSet { if tool != oldValue { finishAdjustmentDrag(); adjustingCrop = false } }
    }
    var cropViewport = CGSize.zero
    var cropAxis = PhotoCropAxis.straighten
    var showsCropRatios = false
    var adjustingCrop = false
    var adjustment = PhotoEditAdjustment.exposure {
        didSet { if adjustment != oldValue { finishAdjustmentDrag() } }
    }
    @ObservationIgnored private var dragValue: Double?
    var recipe = PhotoEditRecipe()
    var session: PhotoEditSession?
    var preview: UIImage?
    var cropImage: UIImage?
    var cropImageRecipe: PhotoEditRecipe?
    var rendered: PreviewRequest?
    var saving = false
    var failure: String?
    var confirmingDiscard = false
    private(set) var adjusting = false
    var attempt = 0

    struct PreviewRequest: Equatable {
        let recipe: PhotoEditRecipe
        let cropping: Bool
    }

    var committedRequest: PreviewRequest? {
        guard session != nil else { return nil }
        return PreviewRequest(recipe: previewRecipe, cropping: tool == .crop)
    }

    var request: PreviewRequest? {
        guard let committedRequest else { return nil }
        guard let dragValue, tool == .adjustments else { return committedRequest }
        var live = recipe
        live[keyPath: adjustment.recipeKey] = dragValue
        return PreviewRequest(recipe: live, cropping: false)
    }

    func dragAdjustment(_ kind: PhotoEditAdjustment, to raw: Double?) {
        guard tool == .adjustments, kind == adjustment else { return }
        if raw != nil, recipe.disabledAdjustments.contains(kind) { recipe.disabledAdjustments.remove(kind) }
        if adjusting != (raw != nil) { adjusting = raw != nil }
        dragValue = raw
        if let request { previews.continuation.yield(request) }
    }

    func finishAdjustmentDrag() {
        guard dragValue != nil else { return }
        dragValue = nil
        adjusting = false
        if let committedRequest { previews.continuation.yield(committedRequest) }
    }

    func acceptsCompletedPreview(_ completed: PreviewRequest) -> Bool {
        // While dragging, a completed frame can lead into the next one. Once the
        // finger lifts, only the chosen detent may replace the displayed image.
        guard let current = request else { return false }
        if completed == current { return true }
        if adjustingCrop, tool == .crop, completed.cropping {
            var frame = completed.recipe
            frame.crop[keyPath: cropAxis.key] = current.recipe.crop[keyPath: cropAxis.key]
            return frame == current.recipe
        }
        guard dragValue != nil, tool == .adjustments, !completed.cropping else { return false }
        var frame = completed.recipe
        frame[keyPath: adjustment.recipeKey] = current.recipe[keyPath: adjustment.recipeKey]
        return frame == current.recipe
    }

    func toggleAdjustment(_ kind: PhotoEditAdjustment) {
        guard recipe[keyPath: kind.recipeKey] != 0 else { return }
        finishAdjustmentDrag()
        recipe.disabledAdjustments.formSymmetricDifference([kind])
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

    var hasCropEdits: Bool { !recipe.crop.matchesFraming(of: .init(), in: cropImage?.size) }

    var primaryAction: PhotoEditorPrimaryAction {
        PhotoEditorPrimaryAction(recipe: recipe, saved: session?.initialRecipe, cropSize: cropImage?.size)
    }

    func cancel(or close: () -> Void) {
        guard !saving else { return }
        if primaryAction == .save { confirmingDiscard = true }
        else { close() }
    }
}

struct PhotoEditorActions: View {
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    let onSave: (UIImage?) -> Void

    var body: some View {
        let primary = editor.primaryAction
        HStack(spacing: 12) {
            Button { editor.cancel(or: onCancel) } label: {
                actionIcon("xmark")
            }
            .accessibilityLabel("Cancel")
            .accessibilityIdentifier("editor.cancel")

            if editor.tool == .crop {
                HStack(spacing: 0) {
                    Button { editor.recipe.crop.flipHorizontally() } label: {
                        cropIcon("arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .accessibilityLabel("Flip horizontally")
                    Button { editor.recipe.crop.rotateLeft() } label: { cropIcon("rotate.left") }
                        .accessibilityLabel("Rotate left")
                }
                .cameraControlSurface()
            } else if primary == .save && editor.recipe != PhotoEditRecipe() {
                Button(action: reset) { actionIcon("arrow.counterclockwise") }
                    .accessibilityLabel("Reset")
                    .accessibilityIdentifier("editor.reset")
            }
            Spacer(minLength: 0)
            if editor.tool == .crop {
                Button { editor.showsCropRatios.toggle() } label: {
                    actionIcon(editor.showsCropRatios ? "aspectratio.fill" : "aspectratio")
                }
                .accessibilityLabel("Aspect ratio")
                .accessibilityValue(editor.recipe.crop.displayAspect)
                .accessibilityAddTraits(editor.showsCropRatios ? .isSelected : [])
                .accessibilityIdentifier("editor.crop.ratios")
            }
            Button {
                if primary == .reset { reset() } else { save() }
            } label: {
                actionIcon(primary == .reset ? "arrow.counterclockwise" : "checkmark",
                           fill: primary.fill, foreground: primary.foreground, saving: editor.saving)
            }
            .accessibilityLabel(primary == .reset ? Text("Reset") : Text("Done"))
            .accessibilityIdentifier(primary == .reset ? "editor.reset" : "editor.done")
            .disabled(primary == .inactive)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .confirmationDialog("Discard photo edits?", isPresented: $editor.confirmingDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive, action: onCancel)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func reset() {
        editor.finishAdjustmentDrag()
        editor.recipe = .init()
    }

    private func actionIcon(_ symbol: String, fill: Color? = nil, foreground: Color = .primary,
                            saving: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 21, weight: .medium))
            .opacity(saving ? 0 : 1)
            .overlay { if saving { ProgressView().controlSize(.small).tint(foreground) } }
            .foregroundStyle(foreground)
            .frame(width: 44, height: 44)
            .modifier(EditorActionSurface(fill: fill))
            .contentShape(.circle)
    }

    private func cropIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 20, weight: .medium))
            .frame(width: 44, height: 44).contentShape(.rect)
    }

    private func save() {
        guard let session = editor.session, !editor.saving else { return }
        editor.finishAdjustmentDrag()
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

private struct EditorActionSurface: ViewModifier {
    let fill: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content
                .glassEffect(.regular.tint(fill).interactive(), in: .circle)
                .background(fill ?? .clear, in: .circle)
        } else {
            content
                .background {
                    if let fill { Circle().fill(fill) }
                    else { Circle().fill(AppSurfaceMaterial.regular) }
                }
                .overlay { Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false) }
        }
    }
}

/// Controls for the current gallery page. The page owns the image viewport for both modes.
struct PhotoEditorView: View {
    @ScaledMetric(relativeTo: .subheadline) private var titleHeight: CGFloat = 20
    @ScaledMetric(relativeTo: .caption) private var toolWidth: CGFloat = 54
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Query(sort: \CustomLUT.displayName) private var customLUTs: [CustomLUT]
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    let wallpaperRatio: CGFloat
    @State private var films: [FilmSource] = []
    @ObservedObject private var filmSettings = FilmPageSettings.shared
    @ObservedObject private var curveLibrary = FilmCurveLibrary.shared
    @State private var showsCurveManager = false

    var body: some View {
        VStack(spacing: verticalSizeClass == .compact ? 4 : 8) {
            Group {
                if editor.session == nil { ProgressView().accessibilityLabel("Loading photo…") }
                else { controls }
            }
            .frame(maxWidth: .infinity)
            // The crop workspace reserves extra room above its ruler for the frame to settle.
            .frame(height: titleHeight * (typeSize.isAccessibilitySize ? 2 : 1) + (verticalSizeClass == .compact ? 92 : editor.tool == .crop ? 124 : 108))
            toolBar
        }
        .pageContentWidth(PageLayout.cameraControlsWidth)
        .sheet(isPresented: $showsCurveManager) {
            NavigationStack { FilmCurveLibraryView(showsDoneButton: true) }
                .environmentObject(curveLibrary)
        }
        .task(id: editor.attempt) { await load() }
        .onChange(of: editor.committedRequest, initial: true) { _, _ in
            if let request = editor.request { editor.previews.continuation.yield(request) }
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

    private var toolBar: some View {
        HStack(spacing: 0) {
            ForEach(PhotoEditTool.allCases, id: \.self) { tool in
                let selected = tool == editor.tool
                Button { editor.tool = tool } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tool.icon)
                            .font(.system(size: 19, weight: selected ? .semibold : .regular))
                            .frame(height: 22)
                        Text(tool.label)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(selected ? Color.primary : .secondary)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background {
                        if selected { Capsule().fill(.primary.opacity(0.08)) }
                    }
                    .contentShape(.rect)
                }
                .accessibilityLabel(tool.label)
                .accessibilityIdentifier("editor.tool.\(tool)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(4)
        .frame(maxWidth: toolWidth * CGFloat(PhotoEditTool.allCases.count) + 8)
        .cameraControlSurface()
        .disabled(editor.session == nil)
    }

    private var retainedFilm: (id: String, name: String, recipe: PhotoEditRecipe)? {
        guard let session = editor.session, let id = session.initialRecipe.filmID,
              !films.contains(where: { $0.id == id }) else { return nil }
        return (id, session.savedFilmName ?? String(localized: "Custom LUT"), session.initialRecipe)
    }

    @ViewBuilder private var controls: some View {
        switch editor.tool {
        case .film:
            let choices = filmSettings.preferences.ordered(films).filter(filmSettings.preferences.isVisible)
            PhotoEditFilmStrip(films: choices, hasCameraOriginal: editor.session?.hasCameraOriginal == true,
                              retainedFilm: retainedFilm, recipe: $editor.recipe)
        case .curve:
            curveChoices
        case .adjustments:
            adjustmentControls
        case .crop:
            PhotoCropControls(editor: editor, wallpaperRatio: wallpaperRatio)
        }
    }

    private var curveChoices: some View {
        let entries = curveLibrary.visibleEntries
        let selectedID = entries.first { $0.editCurve == editor.recipe.curve }?.id
        return PhotoEditPresetStrip(selectedID: selectedID) { width in
            ForEach(entries) { entry in
                PhotoEditPresetButton(title: entry.displayName, width: width, selected: entry.id == selectedID) {
                    editor.recipe.curve = entry.editCurve
                } preview: {
                    if let data = curveLibrary.previewData(for: entry) {
                        PhotoCurveThumbnail(data: data, preset: CurvePreset(rawValue: entry.id))
                    }
                }
                .id(entry.id)
            }
            PhotoEditPresetButton(title: String(localized: "Manage"), width: width) {
                showsCurveManager = true
            } preview: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay { Image(systemName: "slider.horizontal.3").font(.title3) }
            }
            .accessibilityLabel("Manage Curves")
            .accessibilityIdentifier("editor.manageCurves")
        }
    }

    private var adjustmentControls: some View {
        let adjustment = editor.adjustment
        let position = Binding<PhotoEditAdjustment?>(get: { editor.adjustment }, set: {
            if let kind = $0 { editor.adjustment = kind }
        })
        let scale = PhotoAdjustmentScale(adjustment, recipe: editor.recipe)
        let value = Binding<Double>(
            get: { scale.position(for: editor.recipe[keyPath: adjustment.recipeKey]) },
            set: {
                var edit = editor.recipe
                scale.setLevel($0, in: &edit)
                editor.recipe = edit
            })
        return VStack(spacing: 0) {
            Text(adjustment.label)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: adjustment)
                .font(.subheadline.weight(.medium))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
                .padding(.bottom, verticalSizeClass == .compact ? 2 : 8)
            GeometryReader { geometry in
                let slot = min(70, max(48, (geometry.size.width - 50) / 4))
                let centerX = geometry.frame(in: .global).midX
                let scalesWithScroll = !reduceMotion
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(PhotoEditAdjustment.allCases, id: \.self) { kind in
                            let level = PhotoAdjustmentScale(kind, recipe: editor.recipe).position(for: editor.recipe[keyPath: kind.recipeKey]).rounded()
                            Button {
                                if editor.adjustment == kind {
                                    editor.toggleAdjustment(kind)
                                } else {
                                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.27)) { editor.adjustment = kind }
                                }
                            } label: {
                                adjustmentDial(kind, reading: level)
                                    .visualEffect { dial, geometry in
                                        let distance = min(1, abs(geometry.frame(in: .global).midX - centerX) / slot)
                                        return dial.scaleEffect(scalesWithScroll ? 1 - 0.08 * distance : 1)
                                    }
                                    .frame(width: slot, height: geometry.size.height)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("editor.adjustment.\(kind)")
                            .accessibilityLabel(Text(kind.label))
                            .accessibilityValue(editor.recipe.disabledAdjustments.contains(kind) ? String(localized: "Off") : Int(level).formatted())
                            .accessibilityAddTraits(kind == adjustment ? .isSelected : [])
                        }
                    }
                    .scrollTargetLayout()
                }
                .safeAreaPadding(.horizontal, max(0, (geometry.size.width - slot) / 2))
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                .scrollPosition(id: position, anchor: .center)
            }
            .frame(height: verticalSizeClass == .compact ? 44 : 54)
            PhotoAdjustmentSlider(kind: adjustment, position: value,
                                  bypassed: editor.recipe.disabledAdjustments.contains(adjustment)) { raw in
                editor.dragAdjustment(adjustment, to: raw.map(scale.physicalValue(at:)))
            }
            .frame(height: 44)
            .accessibilityIdentifier("editor.adjustment.ruler")
        }
        .padding(.horizontal, 16)
    }

    private func adjustmentDial(_ kind: PhotoEditAdjustment, reading: Double) -> some View {
        let selected = kind == editor.adjustment
        let accent = kind.indicatorColor(for: reading)
        let bypassed = editor.recipe.disabledAdjustments.contains(kind)
        let amount = bypassed ? 0 : abs(reading) / 100
        let showsNumber = selected && (reading != 0 || editor.adjusting) && !bypassed
        let diameter: CGFloat = verticalSizeClass == .compact ? 42 : 48
        let motion: Animation? = reduceMotion ? nil : .snappy(duration: 0.20, extraBounce: 0)
        return ZStack {
            Circle()
                .fill(Color(uiColor: .tertiarySystemFill))
                .overlay { Circle().strokeBorder(.secondary.opacity(selected ? 0.65 : 0.4), lineWidth: 1.2) }
            ForEach([false, true], id: \.self) { negative in
                Circle().inset(by: 1)
                    .trim(from: 0, to: (reading < 0) == negative ? amount : 0)
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .scaleEffect(x: negative ? -1 : 1, y: 1)
                    .opacity(amount > 0 ? 1 : 0)
            }
            Image(systemName: kind.symbol)
                .font(.system(size: 20, weight: .medium))
                .scaleEffect(showsNumber && !reduceMotion ? 0.82 : 1)
                .opacity(showsNumber ? 0 : 1)
            if showsNumber {
                Text(verbatim: Int(reading).formatted())
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accent)
                    .contentTransition(.identity)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .padding(.horizontal, 3)
                    .transition(.opacity)
            }
        }
        .frame(width: diameter, height: diameter)
        .opacity(bypassed ? 0.38 : 1)
        .animation(editor.adjusting ? nil : motion, value: reading)
        .animation(motion, value: selected)
        .animation(motion, value: bypassed)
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
        guard editor.request == request, editor.rendered != request else { return }
        // Keep the detail's already displayed, full-quality photo on first entry and after undo.
        if !cropping && edit.appliedRecipe == session.initialRecipe.appliedRecipe {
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
            let result = try await session.preview(edit, cropping: cropping)
            try Task.checkCancellation()
            guard editor.acceptsCompletedPreview(request) else { return }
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
