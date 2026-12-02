import AppIntents
import SwiftUI
import WidgetKit

@main
struct CameraControlWidgets: WidgetBundle {
    var body: some Widget { OpenCameraControl() }
}

private struct OpenCameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "leavestylecode.JustShoot.openCamera") {
            ControlWidgetButton(action: OpenCameraIntent()) {
                Label { Text(OpenCameraIntent.title) } icon: { Image(systemName: "camera.fill") }
            }
        }
        .displayName(OpenCameraIntent.title)
    }
}
