/// Buffer availability and readiness are independent of the user's saved Live preference.
struct LivePhotoCaptureState: Equatable, Sendable {
    let supported: Bool
    let enabled: Bool

    var canCapture: Bool { supported && enabled }
}

/// Resolve once per Live Photo selection or camera session. A gap between songs must
/// not attach a microphone halfway through a Live Photo.
enum LivePhotoAudioPolicy: Equatable {
    case disabled, microphone, preservePlayback

    mutating func select(sound: Bool, newSession: Bool = false, otherAudioPlaying: @autoclosure () -> Bool) {
        guard sound else { self = .disabled; return }
        guard newSession || self == .disabled else { return }
        self = otherAudioPlaying() ? .preservePlayback : .microphone
    }
}
