import SwiftUI
import UIKit
import AVFoundation

// MARK: - 系统设置跳转
/// 跳转到当前 App 的系统设置页。两处权限被拒流程（相机、定位）共用。
@MainActor
func openAppSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
    }
}

struct ExposureCompensationControl: View {
    let bias: Float
    let setBias: (Float) -> Void

    var body: some View {
        Button { setBias(0) } label: {
            HStack(spacing: 5) {
                Image(systemName: "plusminus")
                Text(verbatim: String(format: "%+.1f", bias)).monospacedDigit()
                Image(systemName: "arrow.counterclockwise").font(.caption2)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(.black.opacity(0.55), in: Capsule())
        }
        .tint(.yellow)
        .accessibilityIdentifier("camera.exposure")
        .accessibilityLabel("Exposure compensation")
        .accessibilityValue(Text(verbatim: String(format: "%+.1f EV", bias)))
        .accessibilityHint("Reset exposure compensation")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setBias(bias + 0.1)
            case .decrement: setBias(bias - 0.1)
            @unknown default: break
            }
        }
    }
}

// MARK: - 对焦完成通知
extension Notification.Name {
    static let focusDidComplete = Notification.Name("JustShoot.focusDidComplete")
}

// MARK: - UIDeviceOrientation Extension
extension UIDeviceOrientation {
    var isValidInterfaceOrientation: Bool {
        switch self {
        case .portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight:
            return true
        default:
            return false
        }
    }
}

// MARK: - Focal lengths

struct FocalLengthStrip: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .subheadline) private var labelScale = 1.0
    let focalInfo: DeviceFocalInfo
    let current: FocalLengthOption
    let contentRotation: Angle
    var axis: Axis = .horizontal
    var isConfigured = true
    var reduceMotion = false
    let onSelect: (FocalLengthOption) -> Void

    @State private var lastDraggedOption: FocalLengthOption?

    private static let spacing: CGFloat = 2
    private static let coordinateSpace = NamedCoordinateSpace.named("focalStrip")
    private var isHorizontal: Bool { axis == .horizontal }
    private var isIPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private var itemWidth: CGFloat {
        guard isHorizontal, !isIPhone else { return isHorizontal ? 36 : 44 }
        return sizeClass == .regular ? 56 * min(labelScale, 1.3) : 44
    }
    private var itemHeight: CGFloat { isHorizontal && isIPhone ? 30 : 44 }
    private var stride: CGFloat { (isHorizontal ? itemWidth : itemHeight) + Self.spacing }
    private var isReversed: Bool { isHorizontal && layoutDirection == .rightToLeft }
    private var showsOptions: Bool {
        isConfigured && focalInfo.options.count > (isHorizontal ? 1 : 0)
    }

    var body: some View {
        ZStack {
            if showsOptions {
                options
                    .transition(.opacity)
            }
        }
        // Reserve the phone row before calibration so revealing the camera
        // controls cannot cause the viewfinder to move.
        .frame(minHeight: isHorizontal ? itemHeight + 8 : nil)
        .animation(.easeOut(duration: 0.18), value: showsOptions)
    }

    private var options: some View {
        let layout = isHorizontal
            ? AnyLayout(HStackLayout(spacing: Self.spacing))
            : AnyLayout(VStackLayout(spacing: Self.spacing))
        return layout {
            ForEach(focalInfo.options) { option in
                Button { onSelect(option) } label: {
                    focalLabel(for: option)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.isApproximate
                    ? Text("Approximately \(option.rawValue)mm equivalent focal length")
                    : Text("\(option.rawValue)mm equivalent focal length"))
                .accessibilityAddTraits(option == current ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("camera.focal_length.\(option.rawValue)")
            }
        }
        .background { selectionIndicator }
        .modifier(FocalStripSurface(axis: axis))
        .coordinateSpace(Self.coordinateSpace)
        .simultaneousGesture(
            DragGesture(minimumDistance: 8, coordinateSpace: Self.coordinateSpace)
                .onChanged { value in
                    let position = isHorizontal ? value.location.x : value.location.y
                    let offset = max(0, position - (isHorizontal ? 6 : 4))
                    let count = focalInfo.options.count
                    let index = min(count - 1, Int(offset / stride))
                    let option = focalInfo.options[isReversed ? count - 1 - index : index]
                    guard option != lastDraggedOption else { return }
                    lastDraggedOption = option
                    if option != current { onSelect(option) }
                }
                .onEnded { _ in lastDraggedOption = nil }
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Focal length selector")
        .accessibilityIdentifier("camera.focal_length")
    }

    private var selectionIndicator: some View {
        let index = focalInfo.options.firstIndex(of: current)
        let distance = (CGFloat(index ?? 0) - CGFloat(focalInfo.options.count - 1) / 2) * stride
        let inset: CGFloat = isHorizontal ? 0 : 8
        let color = isHorizontal ? CameraPalette.accent(for: colorScheme).opacity(0.22)
            : CameraPalette.foreground(for: colorScheme).opacity(0.10)
        return Capsule()
            .fill(color)
            .frame(width: itemWidth - inset, height: itemHeight - inset)
            .offset(x: isHorizontal ? distance : 0, y: isHorizontal ? 0 : distance)
            .opacity(index == nil ? 0 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: current)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func focalLabel(for option: FocalLengthOption) -> some View {
        let regular = sizeClass == .regular
        let horizontalSize: CGFloat = isIPhone ? 13 : (regular ? 17 : 14) * min(labelScale, 1.3)
        let size = isHorizontal ? horizontalSize : 16 * min(labelScale, 1.3)
        let normalOpacity: Double = isHorizontal ? 0.78 : 0.92
        let cropOpacity: Double = isHorizontal ? (colorScheme == .light ? 0.66 : 0.45) : 0.70
        let isSelected = option == current
        return Text(option.label)
            .font(.system(size: size, weight: .semibold, design: isHorizontal ? .rounded : .default))
            .monospacedDigit()
            .foregroundStyle(isSelected ? CameraPalette.accent(for: colorScheme)
                : CameraPalette.foreground(for: colorScheme).opacity(focalInfo.isDigitalCrop(option) ? cropOpacity : normalOpacity))
            .animation(.easeOut(duration: 0.18), value: isSelected)
            .rotationEffect(contentRotation)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30), value: contentRotation)
            .frame(width: itemWidth, height: itemHeight)
            .contentShape(.capsule)
    }
}

private struct FocalStripSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let axis: Axis

    @ViewBuilder
    func body(content: Content) -> some View {
        if axis == .horizontal {
            content
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(.primary.opacity(colorScheme == .light ? 0.045 : 0.10), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            content.padding(4)
                .background(colorScheme == .light ? .white.opacity(0.76) : .black.opacity(0.30), in: Capsule())
                .background(AppSurfaceMaterial.ultraThin, in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
        }
    }
}

// MARK: - 拍摄页右下角胶片封面缩略图
/// 拍摄页右下角的胶片封面缩略图（与左下最近照片缩略图对称）。
/// FilmSource.preset → 加载胶片图鉴的 libraryCardImage；FilmSource.custom → 配色 + 滤镜图标
/// （和列表 CustomLUTTile 一致）。点击封面的交互由拍摄页的胶片选择器按钮承载。
struct FilmSourceCoverThumbnail: View {
    let source: FilmSource
    @State private var image: UIImage?
    @State private var displayedSourceID: String?
    @Environment(\.displayScale) private var displayScale

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 8, style: .continuous) }

    var body: some View {
        ZStack {
            switch source {
            case .preset:
                Color.white.opacity(0.05)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .id(displayedSourceID)
                        .transition(.opacity)
                } else {
                    Image(systemName: "film").foregroundStyle(.secondary)
                }
            case .custom:
                CustomLUTCover()
            }
        }
        .animation(.easeOut(duration: 0.18), value: displayedSourceID)
        .clipShape(shape)
        // 不用 glassEffect：与左下角照片角标渲染一致——纯封面图裁成圆角方块，整块随设备方向旋转。
        // glass 的高光描边会让旋转中途的方块对角线特别显眼（看起来像突然放大），左角标没有这层描边，
        // 所以整块旋转也不刺眼。去掉 glass 后两边外观与旋转手感完全统一。
        .task(id: source.id) {
            // Leave headroom for rotation; the shared cache groups nearby display sizes.
            guard case .preset(let preset) = source, let imageName = preset.libraryCardImage else {
                image = nil
                displayedSourceID = nil
                return
            }
            let pixel = max(Int(46.0 * displayScale * 1.5), 100)
            let loaded = await FilmCardImageCache.shared.loadImage(
                imageName: imageName,
                maxPixel: pixel
            )
            guard !Task.isCancelled else { return }
            image = loaded
            displayedSourceID = source.id
        }
        .accessibilityLabel(Text("Current film: \(source.displayName)"))
    }
}

struct CameraCaptureToggle: View {
    let isOn: Bool
    let onSymbol: String
    let offSymbol: String
    let compact: Bool
    let rotation: Angle
    var toolbarTitle: LocalizedStringKey? = nil
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tint: Color = isOn ? .yellow : CameraPalette.foreground(for: colorScheme)
        if let toolbarTitle {
            Button(toolbarTitle, systemImage: isOn ? onSymbol : offSymbol, action: action)
                .tint(tint)
        } else {
            overlayButton(tint: tint)
        }
    }

    private func overlayButton(tint: Color) -> some View {
        Button(action: action) {
            Image(systemName: isOn ? onSymbol : offSymbol)
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                .foregroundStyle(tint)
                .animation(.easeOut(duration: 0.18), value: isOn)
                .rotationEffect(rotation)
                .animation(reduceMotion ? nil : .smooth(duration: 0.30), value: rotation)
                .cameraTool(compact: compact, interactive: true)
                .contentShape(.circle)
        }
        .tint(tint)
    }
}

extension View {
    func cameraTool(compact: Bool = false, interactive: Bool = false) -> some View {
        font(.system(size: compact ? 18 : 20, weight: .medium))
            .buttonStyle(.plain)
            .frame(width: compact ? 44 : 52, height: compact ? 44 : 52)
            .cameraControlSurface(interactive: interactive)
            .frame(width: compact ? 44 : 56, height: compact ? 44 : 56)
    }
}
