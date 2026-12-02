import AppIntents

@available(iOS 18, *)
struct OpenCameraIntent: CameraCaptureIntent {
    // Only a bundled film identifier is available to the locked camera.
    typealias AppContext = String
    static let title = LocalizedStringResource("Open OOO Cam", table: "CameraControl")

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !CAMERA_EXTENSION
        CameraLaunchRequest.shared.request()
        #endif
        return .result()
    }
}
