import AVFoundation

// MARK: - 闪光灯模式
enum FlashMode: String, CaseIterable, Sendable {
    case on = "on"
    case off = "off"

    func captureMode(supportedModes: [AVCaptureDevice.FlashMode]) -> AVCaptureDevice.FlashMode {
        self == .on && supportedModes.contains(.on) ? .on : .off
    }
}
