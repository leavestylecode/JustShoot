import AudioToolbox
@preconcurrency import AVFoundation

/// Camera windows share one process-wide audio session. All accesses run on
/// CameraManager.hardwareQueue. A second window must never take the microphone from a Live Photo.
private final class ShutterAudioSession: @unchecked Sendable {
    enum Use: Int {
        case idle, ambient, playback, recording

        var category: AVAudioSession.Category? {
            switch self {
            case .idle: nil
            case .ambient: .ambient
            case .playback: .playback
            case .recording: .playAndRecord
            }
        }
    }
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

    var hasExternalOutput: Bool {
        session.currentRoute.outputs.contains { $0.portType != .builtInReceiver && $0.portType != .builtInSpeaker }
    }

    var usesAmbientCategory: Bool { session.category == .ambient }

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
        } else if next != use || session.category != next.category {
            if previousCategory == nil {
                previousCategory = (session.category, session.mode, session.categoryOptions)
            }
            switch next {
            case .ambient:
                // Ambient allows routed feedback to mix with music and honor the Ring/Silent switch.
                try session.setCategory(.ambient, mode: .default)
                if use == .playback || use == .recording { deactivate() }
            case .playback:
                try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
                try session.setActive(true)
            case .recording:
                // Enabling HFP alongside A2DP gives the hands-free profile priority on headphones.
                // Keep an existing hands-free route, otherwise allow stereo playback with the phone mic.
                var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay]
                if !hasExternalOutput { options.insert(.defaultToSpeaker) }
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
            do {
                try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                enabledRecordingFeedback = true
            } catch {
                Log.session.error("recording_feedback_unavailable error=\(error.localizedDescription, privacy: .public)")
            }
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
    private var sessionReady = false
    private var mode = ShutterSoundMode.automatic
    private var uiSound: ShutterSystemSound?
    private var player: AVAudioPlayer?

    enum Playback: String {
        case silent
        case systemSound = "system_sound"
        case routedPlayer = "routed_player"

        static func resolve(mode: ShutterSoundMode, externalOutput: @autoclosure () -> Bool,
                            ambient: @autoclosure () -> Bool) -> Self {
            switch mode {
            case .off: return .silent
            case .on: return .routedPlayer
            case .automatic:
                guard externalOutput() else { return .systemSound }
                // Recording and forced playback ignore Ring/Silent. Keep automatic feedback
                // silent on headphones while either owns the shared session.
                return ambient() ? .routedPlayer : .silent
            }
        }
    }

    var playback: Playback {
        .resolve(mode: mode, externalOutput: session.hasExternalOutput, ambient: session.usesAmbientCategory)
    }

    func setMode(_ value: ShutterSoundMode) {
        if mode == value, sessionReady { return }
        mode = value
        if active { reconcile() }
    }

    @discardableResult
    func configure(recording: Bool, output: AVCapturePhotoOutput) -> Bool {
        let supported: Bool
        if #available(iOS 18.0, *) { supported = output.isShutterSoundSuppressionSupported }
        else { supported = false }
        return configure(recording: recording, supportsCustomSound: supported)
    }

    @discardableResult
    func configure(recording: Bool, supportsCustomSound: Bool) -> Bool {
        self.recording = recording
        canReplace = supportsCustomSound
        active = true
        reconcile(refreshRecording: recording)
        return sessionReady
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
        // Release a prepared player before deactivating or restoring the session.
        player?.stop()
        player = nil
        sessionReady = false
        do {
            try session.update(owner: owner, use: requested, followsSilentMode: audible && mode == .automatic,
                               refreshRecording: refreshRecording)
            sessionReady = true
            if audible { _ = prepare(playback) }
        } catch {
            Log.session.error("camera_audio_config_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private func prepare(_ playback: Playback) -> Bool {
        switch playback {
        case .silent: return true
        case .systemSound:
            guard session.permitsSystemSound, let url = Self.sampleURL else { return false }
            if uiSound == nil { uiSound = ShutterSystemSound(url: url) }
            return uiSound != nil
        case .routedPlayer:
            if player != nil { return true }
            guard let url = Self.sampleURL else { return false }
            do {
                let loaded = try AVAudioPlayer(contentsOf: url)
                guard loaded.prepareToPlay() else { return false }
                player = loaded
                return true
            } catch {
                Log.session.error("shutter_sound_load_failed error=\(error.localizedDescription, privacy: .public)")
                return false
            }
        }
    }

    func canSuppressNativeSound(for requested: ShutterSoundMode, supported: Bool) -> Bool {
        guard active else { return false }
        if canReplace != supported || !sessionReady {
            canReplace = supported
            reconcile()
        }
        guard supported else { return false }
        if requested == .off { return true }
        // Recheck the route just before capture. Headphones can connect after camera entry.
        return mode == requested && sessionReady && prepare(playback)
    }

    func play(_ requested: ShutterSoundMode) -> Playback? {
        guard active, canReplace, sessionReady, mode == requested else { return nil }
        switch playback {
        case .silent: return .silent
        case .systemSound:
            guard session.permitsSystemSound, let uiSound else { return nil }
            uiSound.play()
            return .systemSound
        case .routedPlayer:
            guard let player else { return nil }
            if player.currentTime > 0 { player.currentTime = 0 }
            return player.play() ? .routedPlayer : nil
        }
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
