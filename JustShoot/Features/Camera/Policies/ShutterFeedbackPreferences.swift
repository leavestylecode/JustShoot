import Foundation

enum ShutterFeedbackPreferences {
    static let animationKey = "camera.shutter.animation"
    static let animationEnabledByDefault = true
    static let soundKey = "camera.shutter.sound"
    static let levelKey = "camera.shutter.level"
}

enum ShutterSoundMode: String, CaseIterable, Sendable {
    case automatic, on, off
}

enum ShutterSoundLevel: String, CaseIterable, Sendable {
    case soft, standard, loud

    // System Sound Services follows Silent Mode but has no per-sound gain control.
    // All playback routes therefore share the same three mastered PCM assets.
    var sampleURL: URL? {
        let name = switch self {
        case .soft: "ShutterClickSoft"
        case .standard: "ShutterClick"
        case .loud: "ShutterClickLoud"
        }
        return Bundle.main.url(forResource: name, withExtension: "wav")
    }
}
