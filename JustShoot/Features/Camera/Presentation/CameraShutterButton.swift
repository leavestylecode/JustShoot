import SwiftUI

/// Capture/save waits dim the shutter; short look updates retain its brightness.
struct CameraShutterButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    let isCapturing: Bool
    let isPreparingFilm: Bool
    let canCapture: Bool
    let isPressed: Bool
    var showsProgress: Bool = false
    let action: () -> Void

    private var isUnavailable: Bool { isCapturing || isPreparingFilm || !canCapture }
    // Color adjustments prepare a new LUT repeatedly. Keep that gate out of visual feedback
    // while still disabling capture until the selected look has reached the preview.
    private var shutterColor: Color {
        isEnabled && !isCapturing && canCapture ? CameraPalette.foreground(for: colorScheme) : .gray
    }
    private var isWaitingForSave: Bool { !isCapturing && !isPreparingFilm && !canCapture }
    private var status: LocalizedStringKey {
        if isCapturing { return "Capturing" }
        if isPreparingFilm { return "Preparing film" }
        if isWaitingForSave { return "Saving…" }
        return "Ready"
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                CameraShutterFace(diameter: 72, isPressed: isPressed)
                    .foregroundStyle(shutterColor)
                    .animation(.easeOut(duration: 0.16), value: shutterColor)
                if showsProgress {
                    ProgressView()
                        .tint(CameraPalette.foreground(for: colorScheme))
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.16), value: showsProgress)
            .background {
                if colorScheme == .light {
                    // Keep the dark ring legible over the iPad viewfinder.
                    Circle().fill(.white.opacity(0.9)).padding(-4)
                }
            }
        }
        .buttonStyle(CaptureShutterButtonStyle())
        .accessibilityLabel("Capture")
        .accessibilityIdentifier("camera.shutter")
        .accessibilityHint("Take a photo")
        .accessibilityValue(Text(status))
        .disabled(isUnavailable)
    }
}

struct CameraShutterFace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let diameter: CGFloat
    var isPressed = false

    var body: some View {
        ZStack {
            Circle().stroke(lineWidth: diameter / 18)
            Circle()
                .padding(diameter / 12)
                .scaleEffect(isPressed && !reduceMotion ? 0.88 : 1)
                .opacity(isPressed && reduceMotion ? 0.82 : 1)
                .animation(.smooth(duration: 0.16), value: isPressed)
        }
        .frame(width: diameter, height: diameter)
    }
}

/// Touch-down responds independently of storage and native capture callbacks.
struct CaptureShutterButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.82 : 1)
            .animation(.smooth(duration: configuration.isPressed ? 0.10 : 0.18), value: configuration.isPressed)
    }
}

#Preview("Capture feedback") {
    HStack(spacing: 24) {
        CameraShutterButton(isCapturing: false, isPreparingFilm: false, canCapture: true, isPressed: false) { }
        CameraShutterButton(isCapturing: false, isPreparingFilm: true, canCapture: true, isPressed: false) { }
        CameraShutterButton(isCapturing: true, isPreparingFilm: false, canCapture: true, isPressed: true) { }
        CameraShutterButton(isCapturing: false, isPreparingFilm: false, canCapture: false, isPressed: false) { }
    }
    .padding(24)
    .background(.black)
    .preferredColorScheme(.dark)
}
