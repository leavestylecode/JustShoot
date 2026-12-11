import SwiftUI

extension PhotoCropAxis {
    var label: LocalizedStringResource {
        switch self {
        case .straighten: "Straighten"
        case .vertical: "Vertical perspective"
        case .horizontal: "Horizontal perspective"
        }
    }

    var symbol: String {
        switch self {
        case .straighten: "circle.and.line.horizontal.fill"
        case .vertical, .horizontal: "trapezoid.and.line.vertical.fill"
        }
    }
}

extension PhotoEditCrop {
    var displayAspect: String {
        guard let ratio = freeRatio, ratio < 1, let nominal = aspect.ratio, nominal > 1 else { return aspect.label }
        return aspect.label.split(separator: ":").reversed().joined(separator: ":")
    }
}

/// The ratio button replaces the two bottom rows in place, keeping the crop workspace stationary.
struct PhotoCropControls: View {
    @Bindable var editor: PhotoEditorState
    let wallpaperRatio: CGFloat
    let usesPanel: Bool
    let vertical: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let presets: [PhotoCropAspect] = [
        .original, .freeform, .square, .wallpaper, .wide, .fiveFour, .sevenFive, .landscape, .fiveThree, .threeTwo
    ]
    private var crop: PhotoEditCrop { editor.recipe.crop }
    private var selectedPreset: PhotoCropAspect {
        switch crop.aspect {
        case .tall: .wide
        case .portrait: .landscape
        case .locked: .freeform
        default: crop.aspect
        }
    }
    private var sourceSize: CGSize? { editor.cropImage?.size }
    private var isPortrait: Bool {
        guard let sourceSize else { return false }
        let frame = crop.selection(in: sourceSize)
        return frame.height > frame.width
    }
    private var canOrient: Bool { ![.freeform, .square].contains(selectedPreset) }
    private var motion: Animation? { reduceMotion ? nil : .snappy(duration: 0.25) }

    private var ruler: some View {
        let axis = editor.cropAxis
        let angle = Binding(get: { crop[keyPath: axis.key] }, set: { value in
            guard editor.tool == .crop, editor.cropAxis == axis, !editor.showsCropRatios, !editor.saving else { return }
            editor.recipe.crop.disabledAxes.remove(axis)
            editor.recipe.crop[keyPath: axis.key] = value
        })
        return PhotoAdjustmentSlider(kind: .crop(axis), position: angle, bypassed: crop.disabledAxes.contains(axis)) { raw in
            guard editor.tool == .crop, editor.cropAxis == axis, !editor.showsCropRatios, !editor.saving else { return }
            let moving = raw != nil
            if editor.adjustingCrop != moving { editor.adjustingCrop = moving }
        }
        .frame(height: 44)
        .accessibilityIdentifier("editor.crop.ruler")
    }

    var body: some View {
        VStack(spacing: 2) {
            if editor.showsCropRatios {
                HStack(spacing: 0) {
                    orientationButton(portrait: true)
                    orientationButton(portrait: false)
                }
                .disabled(!canOrient)
                .opacity(canOrient ? 1 : 0.70)
                .frame(height: 50)
                if vertical {
                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 2) { presetButtons }
                } else {
                    presets
                }
            } else if vertical {
                HStack(spacing: 12) {
                    VStack(spacing: 12) {
                        ForEach(PhotoCropAxis.allCases, id: \.self) { axisButton($0, slot: 60) }
                    }
                    ruler.photoEditorVerticalRuler()
                }
            } else {
                axes
                ruler.padding(.horizontal, 16)
            }
        }
        .frame(maxHeight: vertical ? nil : .infinity, alignment: .bottom)
    }

    private var axes: some View {
        let selection = Binding<PhotoCropAxis?>(get: { editor.cropAxis }, set: {
            if let axis = $0 { editor.cropAxis = axis }
        })
        return GeometryReader { geometry in
            let slot = usesPanel ? min(70, geometry.size.width / CGFloat(PhotoCropAxis.allCases.count)) : 70
            let buttons = HStack(spacing: 0) {
                ForEach(PhotoCropAxis.allCases, id: \.self) { axis in
                    axisButton(axis, slot: slot)
                }
            }
            if usesPanel {
                buttons.frame(maxWidth: .infinity)
            } else {
                ScrollView(.horizontal) { buttons.scrollTargetLayout() }
                    .safeAreaPadding(.horizontal, max(0, (geometry.size.width - slot) / 2))
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                    .scrollPosition(id: selection, anchor: .center)
            }
        }
        .frame(height: 50)
    }

    private func axisButton(_ axis: PhotoCropAxis, slot: CGFloat) -> some View {
        let value = crop[keyPath: axis.key]
        let reading = PhotoAdjustmentSlider.Kind.crop(axis).reading(at: value)
        return Button {
            if axis == editor.cropAxis {
                if value != 0 {
                    editor.adjustingCrop = false
                    editor.recipe.crop.disabledAxes.formSymmetricDifference([axis])
                }
            } else {
                withAnimation(motion) { editor.cropAxis = axis }
            }
        } label: {
            ZStack {
                Circle().fill(.primary.opacity(0.04))
                Circle().strokeBorder(.secondary.opacity(0.55), lineWidth: 1.6)
                if value == 0 {
                    Image(systemName: axis.symbol)
                        .font(.system(size: 20, weight: .semibold))
                        .rotationEffect(.degrees(axis == .horizontal ? 90 : 0))
                } else {
                    Circle().trim(from: 0, to: abs(value) / axis.limit)
                        .stroke(.yellow, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .scaleEffect(x: value < 0 ? -1 : 1, y: 1)
                    Text(verbatim: reading)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(Color(uiColor: PhotoAdjustmentSlider.Track.accent))
                }
            }
            .frame(width: 48, height: 48)
            .opacity(crop.disabledAxes.contains(axis) ? 0.4 : 1)
            .frame(width: slot, height: 50)
            .background {
                if usesPanel && editor.cropAxis == axis {
                    RoundedRectangle(cornerRadius: 14).fill(.primary.opacity(0.08))
                        .padding(.horizontal, 6)
                }
            }
            .modifier(PhotoEditorScrollScale(centered: true, enabled: !usesPanel))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(axis.label))
        .accessibilityValue(crop.disabledAxes.contains(axis) ? String(localized: "Off") : reading)
        .accessibilityIdentifier("editor.crop.\(axis)")
        .accessibilityAddTraits(editor.cropAxis == axis ? .isSelected : [])
    }

    private func orientationButton(portrait: Bool) -> some View {
        let selected = canOrient && portrait == isPortrait
        return Button { choose(selectedPreset, portrait: portrait) } label: {
            RoundedRectangle(cornerRadius: 3)
                .fill(.primary.opacity(selected ? 0.38 : 0.10))
                .strokeBorder(.secondary.opacity(0.6), lineWidth: 1.5)
                .frame(width: portrait ? 20 : 30, height: portrait ? 30 : 20)
                .overlay { if selected { Image(systemName: "checkmark").font(.caption.bold()) } }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(portrait ? Text("Portrait orientation") : Text("Landscape orientation"))
        .accessibilityIdentifier(portrait ? "editor.crop.portrait" : "editor.crop.landscape")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var presets: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        presetButtons
                    }
                    .padding(.horizontal, geometry.size.width * 0.22)
                }
                .scrollIndicators(.hidden)
                .onAppear {
                    if ![.original, .freeform, .square].contains(selectedPreset) {
                        proxy.scrollTo(selectedPreset, anchor: .center)
                    }
                }
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                           .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                }
            }
        }
        .frame(height: 44)
    }

    private var presetButtons: some View {
        ForEach(Self.presets, id: \.self) { preset in
            let selected = selectedPreset == preset
            let title = presetTitle(preset)
            Button { choose(preset, portrait: preset == .wallpaper || isPortrait) } label: {
                Text(verbatim: title.localizedUppercase)
                    .font(.subheadline.weight(selected ? .bold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.72)
                    .fixedSize(horizontal: !vertical, vertical: false)
                    .padding(.horizontal, vertical ? 4 : 9)
                    .padding(.vertical, 3)
                    .background { if selected { Capsule().fill(.primary.opacity(0.16)) } }
                    .frame(maxWidth: vertical ? .infinity : nil, minHeight: 44)
                    .modifier(PhotoEditorScrollScale(centered: false, enabled: !vertical))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(selected ? .primary : .secondary)
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("editor.crop.preset.\(preset.rawValue)")
            .id(preset)
        }
    }

    private func presetTitle(_ preset: PhotoCropAspect) -> String {
        if isPortrait, let ratio = preset.ratio, ratio > 1 {
            return preset.label.split(separator: ":").reversed().joined(separator: ":")
        }
        return preset.label
    }

    private func choose(_ preset: PhotoCropAspect, portrait: Bool) {
        guard let size = sourceSize else { return }
        if preset == .freeform || preset == .square {
            if crop.aspect != preset { editor.recipe.crop.changeAspect(to: preset, in: size, viewport: editor.cropViewport) }
            return
        }
        let natural = preset == .wallpaper ? wallpaperRatio : (preset.ratio ?? size.width / size.height)
        let longSide = max(natural, 1 / natural)
        let ratio = portrait ? 1 / longSide : longSide
        let aspect: PhotoCropAspect = switch preset {
        case .landscape: portrait ? .portrait : .landscape
        case .wide: portrait ? .tall : .wide
        default: preset
        }
        let intrinsic = aspect.ratio ?? (aspect == .original ? size.width / size.height : 0)
        editor.recipe.crop.changeAspect(to: aspect, in: size, ratio: abs(ratio - intrinsic) < 0.000001 ? nil : ratio,
                                      viewport: editor.cropViewport)
    }
}
