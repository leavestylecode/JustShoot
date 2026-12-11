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

@MainActor @Observable
final class PhotoEditorState {
    struct Insets: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
    }
    var insets = Insets()
    let assetID: String
    var tool = PhotoEditTool.film {
        didSet { if tool != oldValue { finishAdjustmentDrag(); adjustingCrop = false } }
    }
    var cropViewport = CGSize.zero
    var cropAxis = PhotoCropAxis.straighten {
        didSet { if oldValue != cropAxis { adjustingCrop = false } }
    }
    var showsCropRatios = false {
        didSet { if showsCropRatios { adjustingCrop = false } }
    }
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

    var hasCropEdits: Bool {
        guard let session else { return false }
        return !recipe.crop.matchesFraming(of: session.initialRecipe.crop, in: cropImage?.size)
    }

    var hasPendingEdits: Bool {
        guard let session else { return false }
        return !recipe.matchesEdits(in: session.initialRecipe, cropSize: cropImage?.size)
    }

    func resetEdits() {
        guard let session, !saving else { return }
        recipe = session.initialRecipe
        finishAdjustmentDrag()
        adjustingCrop = false
        preview = nil
        rendered = nil
    }

    func resetCrop() {
        guard let session, !saving else { return }
        adjustingCrop = false
        recipe.crop = session.initialRecipe.crop
    }

    func cancel(or close: () -> Void) {
        guard !saving else { return }
        if hasPendingEdits { confirmingDiscard = true }
        else { close() }
    }
}

/// Place the preview and controls in the same layout so an open edit keeps its
/// view identity, render task and selection as the usable display changes.
struct PhotoEditorWorkspace: Layout {
    let division: DisplayDivision?
    let roomy: Bool
    let expandedSideTools: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let geometry = PhotoEditorWorkspaceGeometry(size: bounds.size, fold: division, roomy: roomy,
            expandedSideTools: expandedSideTools)
        let header = subviews[1].sizeThatFits(.init(width: geometry.actionsArea.width, height: nil)).height
        let controls = geometry.sideTools == nil
            ? subviews[2].sizeThatFits(.init(width: geometry.toolsArea.width, height: nil)).height : 0
        let frames = geometry.frames(headerHeight: header, controlsHeight: controls)

        for (index, frame) in [frames.preview, frames.actions, frames.tools].enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.midX, y: bounds.minY + frame.midY),
                anchor: .center, proposal: .init(frame.size))
        }
    }
}

struct PhotoEditorWorkspaceGeometry {
    struct SideTools {
        let selectorWidth: CGFloat
        let panelWidth: CGFloat
    }

    private let canvas: CGRect
    private let fold: DisplayDivision?
    private let roomy: Bool
    private let expandedSideTools: Bool

    init(size: CGSize, fold: DisplayDivision?, roomy: Bool, expandedSideTools: Bool = false) {
        canvas = CGRect(origin: .zero, size: size)
        self.fold = fold
        self.roomy = roomy
        self.expandedSideTools = expandedSideTools
    }

    private var isBook: Bool { fold.map { $0.first.maxX <= $0.second.minX } ?? false }
    var actionsArea: CGRect { isBook ? canvas : toolsArea }
    var toolsArea: CGRect { fold?.second ?? canvas }
    var sideTools: SideTools? {
        guard isBook || (fold == nil && expandedSideTools) else { return nil }
        return SideTools(selectorWidth: 88, panelWidth: min(218, toolsArea.width * (isBook ? 0.62 : 0.26)))
    }

    func frames(headerHeight: CGFloat, controlsHeight: CGFloat) -> (preview: CGRect, actions: CGRect, tools: CGRect) {
        let actions = CGRect(x: actionsArea.minX, y: actionsArea.minY, width: actionsArea.width,
            height: min(headerHeight, actionsArea.height))
        if let sideTools {
            let stage = fold?.first ?? canvas
            let inset = isBook ? 12 : sideTools.panelWidth
            let preview = CGRect(x: stage.minX + inset, y: actions.maxY + 8,
                width: max(0, stage.width - 2 * inset), height: max(0, stage.maxY - actions.maxY - 20))
            let tools = CGRect(x: toolsArea.minX, y: actions.maxY, width: toolsArea.width,
                height: max(0, toolsArea.maxY - actions.maxY))
            return (preview, actions, tools)
        }

        let toolsTop = actions.maxY
        let toolsSpace = max(0, toolsArea.maxY - toolsTop)
        let toolsHeight = min(controlsHeight, toolsSpace)
        let toolsY = fold == nil ? toolsArea.maxY - toolsHeight
            : toolsTop + (toolsSpace - toolsHeight) * 0.56
        let tools = CGRect(x: toolsArea.minX, y: toolsY, width: toolsArea.width, height: toolsHeight)

        let stage = fold?.first ?? canvas
        let photoTop = fold == nil ? actions.maxY : stage.minY
        let photoBottom = fold == nil ? tools.minY : stage.maxY
        let inset: CGFloat = roomy ? 10 : 0
        let preview = CGRect(x: stage.minX + inset, y: photoTop + inset,
            width: max(0, stage.width - 2 * inset), height: max(0, photoBottom - photoTop - 2 * inset))
        return (preview, actions, tools)
    }
}

struct PhotoEditorActions: View {
    @Bindable var editor: PhotoEditorState
    let onCancel: () -> Void
    let onSave: (UIImage?) -> Void

    var body: some View {
        let hasEdits = editor.hasPendingEdits
        HStack(spacing: editor.tool == .crop ? 3 : 8) {
            Button { editor.cancel(or: onCancel) } label: {
                actionIcon("xmark")
            }
            .accessibilityLabel("Cancel")
            .accessibilityIdentifier("editor.cancel")

            if hasEdits {
                Button(action: editor.resetEdits) {
                    ViewThatFits(in: .horizontal) {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                            .font(.subheadline.weight(.medium)).fixedSize()
                            .padding(.horizontal, 12).frame(height: 44).cameraControlSurface()
                        actionIcon("arrow.counterclockwise")
                    }
                }
                .accessibilityLabel("Reset")
                .accessibilityIdentifier("editor.reset")
            }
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
            Button(action: save) {
                ViewThatFits(in: .horizontal) {
                    Text("Save").font(.subheadline.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 16).frame(minWidth: 44, minHeight: 44)
                    Image(systemName: "checkmark").frame(width: 44, height: 44)
                }
                .opacity(editor.saving ? 0 : 1)
                .overlay { if editor.saving { ProgressView().controlSize(.small).tint(.black) } }
                .foregroundStyle(hasEdits ? Color.black : .secondary)
                .modifier(EditorActionSurface(fill: hasEdits ? .yellow : nil))
                .contentShape(.capsule)
            }
            .accessibilityLabel("Save")
            .accessibilityIdentifier("editor.done")
            .disabled(!hasEdits || editor.saving)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    @ToolbarContentBuilder var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", systemImage: "xmark") { editor.cancel(or: onCancel) }
                .accessibilityIdentifier("editor.cancel")
                .disabled(editor.saving)
        }
        ToolbarItemGroup(placement: .automatic) {
            if editor.hasPendingEdits {
                Button("Reset", systemImage: "arrow.counterclockwise", action: editor.resetEdits)
                    .accessibilityIdentifier("editor.reset")
                    .disabled(editor.saving)
            }
            if editor.tool == .crop {
                Group {
                    Button("Flip horizontally", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                        editor.recipe.crop.flipHorizontally()
                    }
                    Button("Rotate left", systemImage: "rotate.left") { editor.recipe.crop.rotateLeft() }
                    Button("Aspect ratio", systemImage: editor.showsCropRatios ? "aspectratio.fill" : "aspectratio") {
                        editor.showsCropRatios.toggle()
                    }
                    .accessibilityValue(editor.recipe.crop.displayAspect)
                    .accessibilityAddTraits(editor.showsCropRatios ? .isSelected : [])
                    .accessibilityIdentifier("editor.crop.ratios")
                    if editor.hasCropEdits {
                        Button("Reset crop", systemImage: "crop", action: editor.resetCrop)
                            .accessibilityIdentifier("editor.crop.reset")
                    }
                }
                .disabled(editor.saving)
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(action: save) {
                Label { Text("Save") } icon: {
                    if editor.saving { ProgressView() } else { Image(systemName: "checkmark") }
                }
            }
            .accessibilityIdentifier("editor.done")
            .disabled(!editor.hasPendingEdits || editor.saving)
        }
    }

    private func actionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 21, weight: .medium))
            .frame(width: 44, height: 44)
            .modifier(EditorActionSurface(fill: nil))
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
        editor.adjustingCrop = false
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
                .glassEffect(.regular.tint(fill).interactive(), in: .capsule)
                .background(fill ?? .clear, in: .capsule)
        } else {
            content
                .background {
                    if let fill { Capsule().fill(fill) }
                    else { Capsule().fill(AppSurfaceMaterial.regular) }
                }
                .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false) }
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
    let roomyWorkspace: Bool
    let sideTools: PhotoEditorWorkspaceGeometry.SideTools?
    @State private var films: [FilmSource] = []
    @State private var visibleFilms: [FilmSource] = []
    @State private var photoFilm: PhotoEditFilmStrip.PhotoFilm?
    @ObservedObject private var filmSettings = FilmPageSettings.shared
    @ObservedObject private var curveLibrary = FilmCurveLibrary.shared
    @State private var showsCurveManager = false

    var body: some View {
        let titleSpace = titleHeight * (typeSize.isAccessibilitySize ? 2 : 1)
        let compact = verticalSizeClass == .compact
        let controlHeight = titleSpace + (compact ? 92 : editor.tool == .crop ? 124 : 108)
        Group {
            if let sideTools {
                HStack(spacing: 0) {
                    toolBar(vertical: true)
                        .frame(width: sideTools.selectorWidth)
                    Spacer(minLength: 0)
                    parameterControls
                        .padding(.horizontal, 10)
                        .frame(width: sideTools.panelWidth)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: verticalSizeClass == .compact ? 4 : 8) {
                    parameterControls
                        .frame(height: editor.session != nil && (editor.tool == .film || editor.tool == .curve) ? nil :
                            roomyWorkspace && editor.tool == .crop ? 96 : controlHeight)
                        .frame(minHeight: roomyWorkspace ? titleSpace + (compact ? 92 : 108) : nil, alignment: .center)
                    toolBar(vertical: false)
                }
                .pageContentWidth(PageLayout.cameraControlsWidth)
            }
        }
        .sheet(isPresented: $showsCurveManager) {
            NavigationStack { FilmCurveLibraryView(showsDoneButton: true) }
                .environmentObject(curveLibrary)
        }
        .task(id: editor.attempt) { await load() }
        .onChange(of: filmSettings.preferences) { _, _ in
            if let session = editor.session { updateFilmChoices(for: session) }
        }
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

    private var parameterControls: some View {
        Group {
            if editor.session == nil { ProgressView().accessibilityLabel("Loading photo…") }
            else { controls }
        }
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private func toolBar(vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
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
        .frame(width: vertical ? 68 : nil)
        .frame(maxWidth: vertical ? nil : toolWidth * CGFloat(PhotoEditTool.allCases.count) + (roomyWorkspace ? 52 : 8))
        .cameraControlSurface()
        .disabled(editor.session == nil)
    }

    private func updateFilmChoices(for session: PhotoEditSession) {
        let preferences = filmSettings.preferences
        visibleFilms = preferences.ordered(films).filter(preferences.isVisible)
        photoFilm = .init(saved: session.initialRecipe, name: session.savedFilmName, catalog: films, visible: visibleFilms)
    }

    @ViewBuilder private var controls: some View {
        switch editor.tool {
        case .film:
            if let session = editor.session {
                PhotoEditFilmStrip(films: visibleFilms, hasCameraOriginal: session.hasCameraOriginal,
                                   asShot: session.asShotRecipe, saved: session.initialRecipe,
                                   photoFilm: photoFilm,
                                   unavailableFilm: session.unavailableFilm, recipe: $editor.recipe)
            }
        case .curve:
            if let session = editor.session {
                PhotoEditCurveStrip(library: curveLibrary, photo: session.initialRecipe.curve,
                                    selection: $editor.recipe.curve) { showsCurveManager = true }
            }
        case .adjustments:
            adjustmentControls
        case .crop:
            PhotoCropControls(editor: editor, wallpaperRatio: wallpaperRatio, usesPanel: roomyWorkspace,
                vertical: sideTools != nil)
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
        let ruler = PhotoAdjustmentSlider(kind: .adjustment(adjustment), position: value,
            bypassed: editor.recipe.disabledAdjustments.contains(adjustment)) { raw in
                editor.dragAdjustment(adjustment, to: raw.map(scale.physicalValue(at:)))
            }
            .frame(height: 44)
            .accessibilityIdentifier("editor.adjustment.ruler")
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
            if sideTools != nil {
                HStack(spacing: 12) {
                    VStack(spacing: 12) {
                        ForEach(PhotoEditAdjustment.allCases, id: \.self) { kind in
                            adjustmentButton(kind, size: CGSize(width: 60, height: 50))
                        }
                    }
                    ruler.photoEditorVerticalRuler()
                }
            } else {
                GeometryReader { geometry in
                    let slot = min(70, max(48, (geometry.size.width - 50) / 4))
                    let dialWidth = slot * CGFloat(PhotoEditAdjustment.allCases.count)
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(PhotoEditAdjustment.allCases, id: \.self) { kind in
                                adjustmentButton(kind, size: CGSize(width: slot, height: geometry.size.height))
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .safeAreaPadding(.horizontal, roomyWorkspace ? 0 : max(0, (geometry.size.width - slot) / 2))
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                    .scrollPosition(id: position, anchor: .center)
                    .frame(width: roomyWorkspace ? min(geometry.size.width, dialWidth) : geometry.size.width)
                    .frame(maxWidth: .infinity)
                }
                .frame(height: verticalSizeClass == .compact ? 44 : 54)
                ruler
            }
        }
        .padding(.horizontal, sideTools == nil ? 16 : 0)
    }

    private func adjustmentButton(_ kind: PhotoEditAdjustment, size: CGSize) -> some View {
        let level = PhotoAdjustmentScale(kind, recipe: editor.recipe).position(for: editor.recipe[keyPath: kind.recipeKey]).rounded()
        return Button {
            if editor.adjustment == kind {
                editor.toggleAdjustment(kind)
            } else {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.27)) { editor.adjustment = kind }
            }
        } label: {
            adjustmentDial(kind, reading: level)
                .frame(width: size.width, height: size.height)
                .modifier(PhotoEditorScrollScale(centered: true, enabled: sideTools == nil))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editor.adjustment.\(kind)")
        .accessibilityLabel(Text(kind.label))
        .accessibilityValue(editor.recipe.disabledAdjustments.contains(kind) ? String(localized: "Off") : Int(level).formatted())
        .accessibilityAddTraits(kind == editor.adjustment ? .isSelected : [])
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
            updateFilmChoices(for: session)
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
