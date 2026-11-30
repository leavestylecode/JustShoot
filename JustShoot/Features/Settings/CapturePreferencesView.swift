import SwiftUI

struct CapturePreferencesView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsHDR = PhotoCaptureMode.supportsHDR && CameraManager.cachedHDRCaptureSupport == true
    @AppStorage(PhotoCaptureMode.hdrPreferenceKey) private var hdrEnabled = PhotoCaptureMode.hdrEnabledByDefault
    @AppStorage(ShutterFeedbackPreferences.animationKey) private var animationEnabled = ShutterFeedbackPreferences.animationEnabledByDefault
    @AppStorage(ShutterFeedbackPreferences.soundKey) private var sound = ShutterSoundMode.automatic

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if showsHDR {
                    Toggle(isOn: $hdrEnabled) {
                        SettingRow(icon: SettingsIcon("camera.aperture", color: .indigo), title: "HDR Capture")
                    }
                    .tint(.green)
                    .accessibilityIdentifier("settings.capture.hdr")
                    Divider()
                }
                SettingsHelpRow(title: "Shutter Animation", identifier: "settings.capture.shutterAnimation",
                                icon: SettingsIcon("camera.shutter.button", color: .cyan), isOn: $animationEnabled) {
                    SettingsHelpSheet(title: "Shutter Animation") {
                        ShutterAnimationPreview()
                    }
                }
                Divider()
                SettingRow(icon: SettingsIcon("speaker.wave.2", color: .orange), title: "Shutter Sound")
                    .accessibilityAddTraits(.isHeader)
                AppSegmentedPicker(title: "Shutter Sound", selection: $sound, options: ShutterSoundMode.allCases) { mode in
                    Text(mode.title)
                }
                .accessibilityIdentifier("settings.capture.shutterSound")
            }
            .padding(16)
            .settingsGlassCard(cornerRadius: 24)
            .padding(16)
            .pageContentWidth()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            let supported = await CameraManager.deviceSupportsHDRCapture()
            if !Task.isCancelled { showsHDR = supported }
        }
        .appPageBackground()
        .navigationTitle("Preferences")
        .navigationBarTitleDisplayMode(.inline)
        .matchingNavigationBackButton()
    }
}

extension ShutterSoundMode {
    var title: LocalizedStringKey {
        switch self {
        case .automatic: "Automatic"
        case .on: "shutter.sound.on"
        case .off: "shutter.sound.off"
        }
    }
}
