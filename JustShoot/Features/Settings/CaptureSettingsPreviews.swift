import SwiftUI

struct ShutterAnimationPreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var appScheme
    @AppStorage(AppAppearance.cameraKey) private var cameraAppearance = AppAppearance.automatic
    @State private var previewScheme: ColorScheme?
    @State private var sample: UIImage?
    @State private var failed = false
    @State private var exposure: ShutterExposure?
    @State private var showsThumbnail = false

    var body: some View {
        let scheme = previewScheme ?? cameraAppearance.scheme ?? appScheme
        let housing = RoundedRectangle(cornerRadius: 16)
        VStack(spacing: 0) {
            viewfinder
                .padding(6)
            controls(scheme: scheme)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
        .foregroundStyle(CameraPalette.foreground(for: scheme))
        .background(scheme == .light ? Color.white : .black, in: housing)
        .overlay { housing.strokeBorder(.primary.opacity(0.14), lineWidth: 1) }
        .modifier(CameraShutterTransition(exposure: exposure, image: sample,
            viewfinderCorner: 11, badgeRotation: .zero, reduceMotion: reduceMotion))
        .environment(\.colorScheme, scheme)
        .task {
            let image = await FilmCardImageCache.shared.loadImage(imageName: FilmSampleScene.fuji.filename, maxPixel: 880)
            guard !Task.isCancelled else { return }
            sample = image
            failed = image == nil
        }
        .task(id: exposure?.id) {
            guard exposure != nil else { return }
            let arrival = reduceMotion ? 0.36 : ShutterIrisTiming.duration + ShutterExposure.photoHold + ShutterExposure.flightDuration
            do { try await Task.sleep(for: .seconds(arrival - 0.05)) } catch { return }
            showsThumbnail = true
        }
    }

    private var viewfinder: some View {
        Color.secondary.opacity(0.10)
            .frame(minHeight: 108, idealHeight: 200, maxHeight: .infinity)
            .frame(maxWidth: .infinity)
            .overlay {
                if let sample {
                    Image(uiImage: sample).resizable().scaledToFill()
                } else if failed {
                    Text("Preview unavailable").font(.footnote)
                } else {
                    ProgressView()
                }
            }
            .clipShape(.rect(cornerRadius: 11))
            .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.viewfinder: $0] }
            .accessibilityLabel("Photo preview")
    }

    private func controls(scheme: ColorScheme) -> some View {
        HStack(spacing: 0) {
            thumbnail.frame(width: 44)
            Spacer()
            Button(action: replay) {
                CameraShutterFace(diameter: 40)
                    .frame(width: 48, height: 48)
                    .contentShape(.rect)
            }
            .buttonStyle(CaptureShutterButtonStyle())
            .disabled(sample == nil)
            .accessibilityLabel("Try Shutter")
            .accessibilityHint(reduceMotion ? Text("") : Text("The blades close, then the photo moves into the thumbnail."))
            .accessibilityIdentifier("settings.preview.shutter.play")
            Spacer()
            Button {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if exposure != nil {
                        showsThumbnail = true
                        exposure = nil
                    }
                    previewScheme = scheme == .light ? .dark : .light
                }
            } label: {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 34, height: 34)
                    .background(.primary.opacity(0.08), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview Appearance")
            .accessibilityValue(scheme == .light ? Text("Light") : Text("Dark"))
            .accessibilityIdentifier("settings.preview.shutter.appearance")
        }
    }

    private func replay() {
        showsThumbnail = false
        exposure = ShutterExposure(id: UUID())
    }

    private var thumbnail: some View {
        let outline = RoundedRectangle(cornerRadius: RecentPhotosBadge.cornerRadius)
        return outline.fill(.primary.opacity(0.08))
            .frame(width: 36, height: 36)
            .overlay {
                if showsThumbnail, let sample {
                    Image(uiImage: sample).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(outline)
            .overlay { outline.strokeBorder(.primary.opacity(0.15), lineWidth: 0.5) }
            .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.recentPhoto: $0] }
            .accessibilityHidden(true)
    }
}
