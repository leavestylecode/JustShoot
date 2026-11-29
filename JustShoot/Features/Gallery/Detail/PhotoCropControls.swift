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

    private var angle: Binding<Double> {
        let axis = editor.cropAxis
        return Binding(get: { crop[keyPath: axis.key] }, set: { value in
            editor.recipe.crop.disabledAxes.remove(axis)
            editor.recipe.crop[keyPath: axis.key] = value
        })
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
                presets
            } else {
                axes
                CropAngleRuler(axis: editor.cropAxis, value: angle, tracking: $editor.adjustingCrop)
                    .opacity(crop.disabledAxes.contains(editor.cropAxis) ? 0.45 : 1)
                    .padding(.horizontal, 16)
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private var axes: some View {
        let selection = Binding<PhotoCropAxis?>(get: { editor.cropAxis }, set: {
            if let axis = $0 { editor.cropAxis = axis }
        })
        return GeometryReader { geometry in
            let slot: CGFloat = 70
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(PhotoCropAxis.allCases, id: \.self) { axis in
                        let value = crop[keyPath: axis.key]
                        Button {
                            if axis == editor.cropAxis {
                                if value != 0 { editor.recipe.crop.disabledAxes.formSymmetricDifference([axis]) }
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
                                    Text(verbatim: Int(value.rounded()).formatted())
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color(uiColor: PhotoAdjustmentSlider.Track.accent))
                                }
                            }
                            .frame(width: 48, height: 48)
                            .opacity(crop.disabledAxes.contains(axis) ? 0.4 : 1)
                            .frame(width: slot, height: 50)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(axis.label))
                        .accessibilityValue(crop.disabledAxes.contains(axis) ? String(localized: "Off") : value.formatted())
                        .accessibilityIdentifier("editor.crop.\(axis)")
                        .accessibilityAddTraits(editor.cropAxis == axis ? .isSelected : [])
                    }
                }
                .scrollTargetLayout()
            }
            .safeAreaPadding(.horizontal, max(0, (geometry.size.width - slot) / 2))
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
            .scrollPosition(id: selection, anchor: .center)
        }
        .frame(height: 50)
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
                        ForEach(Self.presets, id: \.self) { preset in
                            let selected = selectedPreset == preset
                            let title = presetTitle(preset)
                            Button { choose(preset, portrait: preset == .wallpaper || isPortrait) } label: {
                                Text(verbatim: title.localizedUppercase)
                                    .font(.subheadline.weight(selected ? .bold : .medium))
                                    .lineLimit(1).fixedSize()
                                    .padding(.horizontal, 9).padding(.vertical, 3)
                                    .background { if selected { Capsule().fill(.primary.opacity(0.16)) } }
                                    .frame(minHeight: 44)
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

private struct CropAngleRuler: View {
    let axis: PhotoCropAxis
    @Binding var value: Double
    @Binding var tracking: Bool
    @State private var initial: Double?
    @Environment(\.layoutDirection) private var direction
    private let spacing: CGFloat = 9
    private var sign: CGFloat { direction == .rightToLeft ? -1 : 1 }

    var body: some View {
        Canvas { context, size in
            let center = size.width / 2
            let baseline = size.height / 2 + 8
            for tick in -Int(axis.limit)...Int(axis.limit) {
                let x = center + sign * (Double(tick) - value) * spacing
                guard x >= 0, x <= size.width else { continue }
                let height: CGFloat = tick.isMultiple(of: 5) ? 16 : 12
                context.fill(Path(roundedRect: CGRect(x: x - 0.75, y: baseline - height, width: 1.5, height: height),
                                  cornerRadius: 0.75), with: .color(.primary.opacity(tick.isMultiple(of: 5) ? 0.50 : 0.32)))
            }
            context.fill(Path(roundedRect: CGRect(x: center - 1.1, y: baseline - 28, width: 2.2, height: 28),
                              cornerRadius: 1), with: .color(.yellow))
        }
        .frame(height: 44)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
            if initial == nil { initial = value; tracking = true }
            let next = (initial ?? value) - sign * drag.translation.width / spacing
            value = (max(-axis.limit, min(axis.limit, next)) * 10).rounded() / 10
        }.onEnded { _ in finish() })
        .onChange(of: axis) { _, _ in finish() }
        .onDisappear { finish() }
        .sensoryFeedback(.alignment, trigger: value.rounded()) { _, new in tracking && new == 0 }
        .accessibilityElement()
        .accessibilityLabel(Text(axis.label))
        .accessibilityValue(value.formatted(.number.precision(.fractionLength(0...1))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(axis.limit, value + 1)
            case .decrement: value = max(-axis.limit, value - 1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("editor.crop.ruler")
    }

    private func finish() {
        initial = nil
        tracking = false
    }
}
