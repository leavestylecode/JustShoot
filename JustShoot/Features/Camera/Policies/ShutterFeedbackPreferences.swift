import Foundation

enum ShutterFeedbackPreferences {
    static let animationKey = "camera.shutter.animation"
    static let animationEnabledByDefault = true
    static let soundKey = "camera.shutter.sound"
}

enum ShutterSoundMode: String, CaseIterable, Sendable {
    case automatic, on, off
}
