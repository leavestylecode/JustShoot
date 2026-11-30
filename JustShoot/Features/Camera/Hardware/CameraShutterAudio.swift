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
    private(set) var use = Use.idle
    private var previousCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var enabledRecordingFeedback = false

    var permitsSystemSound: Bool { use != .recording || session.allowHapticsAndSystemSoundsDuringRecording }

    func update(owner: UUID, use requested: Use, followsSilentMode: Bool, refreshRecording: Bool = false) throws {
        requirements[owner] = requested == .idle ? nil : Requirement(use: requested, followsSilentMode: followsSilentMode)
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
            do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
            catch { Log.session.error("camera_audio_deactivate_failed error=\(error.localizedDescription, privacy: .public)") }
            try session.setCategory(previousCategory.0, mode: previousCategory.1, options: previousCategory.2)
            use = .idle
            self.previousCategory = nil
        } else if next != use {
            if previousCategory == nil {
                previousCategory = (session.category, session.mode, session.categoryOptions)
            }
            switch next {
            case .ambient: try session.setCategory(.ambient)
            case .playback: try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            case .recording:
                try session.setCategory(.playAndRecord, mode: .videoRecording,
                                        options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
            case .idle: break
            }
            try session.setActive(true)
            use = next
        } else if refreshRecording && next == .recording {
            try session.setActive(true)
        }
        if needsFeedback && !session.allowHapticsAndSystemSoundsDuringRecording {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            enabledRecordingFeedback = true
        }
    }
}

final class CameraShutterAudio: @unchecked Sendable {
    private let owner = UUID()
    private let session = ShutterAudioSession.shared
    private var active = false
    private var recording = false
    private var canReplace = false
    private var ready = false
    private var mode = ShutterSoundMode.automatic
    private var level = ShutterSoundLevel.standard
    private var uiSound: ShutterSystemSound?
    private var player: AVAudioPlayer?

    func setMode(_ value: ShutterSoundMode, level: ShutterSoundLevel = .standard) {
        if self.level == level, mode == value, ready { return }
        if self.level != level {
            self.level = level
            uiSound = nil
            player?.stop()
            player = nil
        }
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
        if recording { requested = .recording }
        else if !audible { requested = .idle }
        else { requested = mode == .automatic ? .ambient : .playback }
        if !audible || (recording && mode == .automatic) {
            player?.stop()
            player = nil
        }
        ready = false
        do {
            try session.update(owner: owner, use: requested, followsSilentMode: audible && mode == .automatic,
                               refreshRecording: refreshRecording)
            guard audible, let url = level.sampleURL else { return }
            // A microphone or another window can require a category that ignores the Silent switch.
            // Prime the system effect for that case before exposure.
            if mode == .automatic && uiSound == nil { uiSound = ShutterSystemSound(url: url) }
            if player == nil && (!recording || mode == .on) {
                let loaded = try AVAudioPlayer(contentsOf: url)
                if loaded.prepareToPlay() { player = loaded }
            }
            ready = true
        } catch {
            Log.session.error("camera_audio_config_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private var usesSystemSound: Bool { mode == .automatic && session.use != .ambient }

    func canSuppressNativeSound(for requested: ShutterSoundMode, supported: Bool) -> Bool {
        if active && canReplace != supported {
            canReplace = supported
            reconcile()
        }
        guard active, supported else { return false }
        if requested == .off { return true }
        guard ready, mode == requested else { return false }
        return usesSystemSound ? uiSound != nil && session.permitsSystemSound : player != nil
    }

    func play(_ requested: ShutterSoundMode) -> Bool {
        guard active, ready, mode == requested, mode != .off else { return false }
        if usesSystemSound {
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

    func play() { AudioServicesPlaySystemSound(id) }

    deinit { AudioServicesDisposeSystemSoundID(id) }
}
