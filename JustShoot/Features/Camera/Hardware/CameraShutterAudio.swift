import AudioToolbox
@preconcurrency import AVFoundation

/// Camera windows share one process-wide audio session. All accesses run on
/// CameraManager.hardwareQueue. A second window must never take the microphone from a Live Photo.
private final class ShutterAudioSession: @unchecked Sendable {
    enum Use: Int { case idle, ambient, playback, recording }
    private struct Requirement {
        let use: Use
        let followsSilentMode: Bool
    }

    static let shared = ShutterAudioSession()
    private lazy var session = AVAudioSession.sharedInstance()
    private var requirements: [UUID: Requirement] = [:]
    private var use = Use.idle
    private var previousCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var enabledRecordingFeedback = false

    var permitsSystemSound: Bool { use != .recording || session.allowHapticsAndSystemSoundsDuringRecording }

    func update(owner: UUID, use requested: Use, followsSilentMode: Bool, refreshRecording: Bool = false) throws {
        if requested == .idle {
            requirements.removeValue(forKey: owner)
        } else {
            requirements[owner] = Requirement(use: requested, followsSilentMode: followsSilentMode)
        }
        let next = requirements.values.map(\.use).max { $0.rawValue < $1.rawValue } ?? .idle
        let needsFeedback = next == .recording && requirements.values.contains(where: \.followsSilentMode)
        if enabledRecordingFeedback && !needsFeedback {
            do {
                try session.setAllowHapticsAndSystemSoundsDuringRecording(false)
                enabledRecordingFeedback = false
            } catch {
                Log.session.error("recording_feedback_restore_failed error=\(error.localizedDescription, privacy: .public)")
            }
        }
        if next == .idle {
            guard let previousCategory else { return }
            deactivate()
            try session.setCategory(previousCategory.0, mode: previousCategory.1, options: previousCategory.2)
            use = .idle
            self.previousCategory = nil
        } else if next != use {
            if previousCategory == nil {
                previousCategory = (session.category, session.mode, session.categoryOptions)
            }
            switch next {
            case .ambient:
                // Capture may activate the shared session. Ambient mixes by default; the automatic
                // shutter itself uses System Sound Services and needs no explicit activation.
                try session.setCategory(.ambient, mode: .default)
                if use == .playback || use == .recording { deactivate() }
            case .playback:
                try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
                try session.setActive(true)
            case .recording:
                // Enabling HFP alongside A2DP gives the hands-free profile priority on headphones.
                // Keep an existing hands-free route, otherwise allow stereo playback with the phone mic.
                var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]
                if session.currentRoute.outputs.contains(where: { $0.portType == .bluetoothHFP }) {
                    options.insert(.allowBluetoothHFP)
                }
                try session.setCategory(.playAndRecord, mode: .default, options: options)
                try session.setActive(true)
            case .idle: break
            }
            use = next
        } else if refreshRecording && next == .recording {
            try session.setActive(true)
        }
        if needsFeedback && !session.allowHapticsAndSystemSoundsDuringRecording {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            enabledRecordingFeedback = true
        }
    }

    private func deactivate() {
        do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        catch { Log.session.error("camera_audio_deactivate_failed error=\(error.localizedDescription, privacy: .public)") }
    }
}

final class CameraShutterAudio: @unchecked Sendable {
    static let sampleURL = Bundle.main.url(forResource: "ShutterClick", withExtension: "wav")

    private let owner = UUID()
    private let session = ShutterAudioSession.shared
    private var active = false
    private var recording = false
    private var canReplace = false
    private var ready = false
    private var mode = ShutterSoundMode.automatic
    private var uiSound: ShutterSystemSound?
    private var player: AVAudioPlayer?

    func setMode(_ value: ShutterSoundMode) {
        if mode == value, ready { return }
        mode = value
        if active { reconcile() }
    }

    func configure(recording: Bool, output: AVCapturePhotoOutput) {
        let supported: Bool
        if #available(iOS 18.0, *) { supported = output.isShutterSoundSuppressionSupported }
        else { supported = false }
        configure(recording: recording, supportsCustomSound: supported)
    }

    func configure(recording: Bool, supportsCustomSound: Bool) {
        self.recording = recording
        canReplace = supportsCustomSound
        active = true
        reconcile(refreshRecording: recording)
    }

    func stop() {
        active = false
        recording = false
        reconcile()
    }

    private func reconcile(refreshRecording: Bool = false) {
        let audible = active && canReplace && mode != .off
        let requested: ShutterAudioSession.Use
        if !active { requested = .idle }
        else if recording { requested = .recording }
        else if audible && mode == .on { requested = .playback }
        else { requested = .ambient }
        if !audible || mode != .on {
            player?.stop()
            player = nil
        }
        ready = false
        do {
            try session.update(owner: owner, use: requested, followsSilentMode: audible && mode == .automatic,
                               refreshRecording: refreshRecording)
            guard audible, let url = Self.sampleURL else { return }
            switch mode {
            case .automatic:
                if uiSound == nil { uiSound = ShutterSystemSound(url: url) }
                ready = uiSound != nil
            case .on:
                if player == nil {
                    let loaded = try AVAudioPlayer(contentsOf: url)
                    if loaded.prepareToPlay() { player = loaded }
                }
                ready = player != nil
            case .off: break
            }
        } catch {
            Log.session.error("camera_audio_config_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    func canSuppressNativeSound(for requested: ShutterSoundMode, supported: Bool) -> Bool {
        if active && canReplace != supported {
            canReplace = supported
            reconcile()
        }
        guard active, supported else { return false }
        if requested == .off { return true }
        guard ready, mode == requested else { return false }
        return mode != .automatic || session.permitsSystemSound
    }

    func play(_ requested: ShutterSoundMode) -> Bool {
        guard active, ready, mode == requested, mode != .off else { return false }
        if mode == .automatic {
            guard session.permitsSystemSound, let uiSound else { return false }
            uiSound.play()
            return true
        }
        guard let player else { return false }
        if player.currentTime > 0 { player.currentTime = 0 }
        return player.play()
    }
}

private final class ShutterSystemSound {
    private let id: SystemSoundID

    init?(url: URL) {
        var sound: SystemSoundID = 0
        let status = AudioServicesCreateSystemSoundID(url as CFURL, &sound)
        guard status == noErr else {
            Log.session.error("shutter_sound_load_failed status=\(status)")
            return nil
        }
        id = sound
    }

    func play() { AudioServicesPlaySystemSoundWithCompletion(id, nil) }

    deinit { AudioServicesDisposeSystemSoundID(id) }
}
