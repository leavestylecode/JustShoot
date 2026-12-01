import SwiftUI

struct CameraAppearancePreviewSheet: View {
    let canvasSize: CGSize

    var body: some View {
        SettingsHelpSheet(title: "Camera Appearance") {
            HStack(alignment: .top, spacing: 12) {
                swatch(.light)
                swatch(.dark)
            }
        }
    }

    private func swatch(_ appearance: ColorScheme) -> some View {
        let title: LocalizedStringKey = appearance == .light ? "Light" : "Dark"
        let canvas = UIDevice.current.userInterfaceIdiom == .pad ? canvasSize : CGSize(width: 390, height: 550)
        return VStack(spacing: 10) {
            CameraAppearanceSample(canvas: canvas)
                .aspectRatio(canvas.width / max(1, canvas.height), contentMode: .fit)
                .environment(\.colorScheme, appearance)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.medium))
                .accessibilityAddTraits(.isImage)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A scaled illustration of the capture controls, backed by a bundled photo.
private struct CameraAppearanceSample: View {
    @Environment(\.colorScheme) private var scheme
    let canvas: CGSize
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad
    private let focalInfo = DeviceFocalInfo.placeholder

    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / max(canvas.width, 1), geometry.size.height / max(canvas.height, 1))
            let outline = RoundedRectangle(cornerRadius: 24)

            Group {
                if isPad {
                    tablet(aspect: canvas.width > canvas.height ? 4.0 / 3 : 3.0 / 4)
                } else {
                    phone
                }
            }
            .dynamicTypeSize(.large)
            .frame(width: canvas.width, height: canvas.height)
            .foregroundStyle(CameraPalette.foreground(for: scheme))
            .background(scheme == .light ? Color.white : .black)
            .clipShape(outline)
            .overlay { outline.strokeBorder(.primary.opacity(0.16), lineWidth: 1) }
            .scaleEffect(scale)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            .accessibilityHidden(true)
        }
        .allowsHitTesting(false)
    }

    private var phone: some View {
        VStack(spacing: 0) {
            viewfinder
                .clipShape(.rect(cornerRadius: 14))
                .padding([.horizontal, .top], 14)
            zoom(.horizontal)
                .padding(.top, 8)
            IPhoneCameraCaptureBar {
                thumbnail
            } shutter: {
                shutter
            } filmPicker: {
                filmCover(size: 46)
            }
        }
    }

    private func tablet(aspect: CGFloat) -> some View {
        IPadCameraLayout(aspect: aspect, showsPicker: false,
            toolCount: LivePhotoEncoderConfiguration.isSupported ? 4 : 3, zoomCount: focalInfo.options.count) {
            viewfinder
        } tools: { axis in
            let compact = axis == .horizontal
            IPadCameraTools(axis: axis) {
                Image(systemName: "bolt.slash.fill").cameraTool(compact: compact)
                if LivePhotoEncoderConfiguration.isSupported {
                    Image(systemName: "livephoto.slash").cameraTool(compact: compact)
                }
                Image(systemName: "drop.halffull").cameraTool(compact: compact)
                filmCover(size: compact ? 44 : 56)
            }
        } shutter: {
            shutter
        } recentPhoto: {
            thumbnail
        } zoom: {
            zoom(.vertical)
        } picker: {
            EmptyView()
        } overlays: { layout in
            NavigationBackLabel().position(layout.back)
        }
    }

    private var viewfinder: some View {
        VaultImage(filename: FilmSampleScene.seaSunset.filename, maxPixel: 880)
    }

    private var thumbnail: some View {
        let size: CGFloat = isPad ? 56 : 46
        return VaultImage(filename: FilmSampleScene.torii.filename, maxPixel: 160)
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: 8))
    }

    private var shutter: some View {
        CameraShutterButton(isCapturing: false, isPreparingFilm: false, canCapture: true, isPressed: false) {}
    }

    private func filmCover(size: CGFloat) -> some View {
        FilmSourceCoverThumbnail(source: .preset(.fujiRawVelvia)).frame(width: size, height: size)
    }

    private func zoom(_ axis: Axis) -> some View {
        FocalLengthStrip(focalInfo: focalInfo, current: focalInfo.defaultOption, contentRotation: .zero,
            axis: axis, reduceMotion: true) { _ in }
    }
}
