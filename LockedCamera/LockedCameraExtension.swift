import ExtensionKit
import ImageIO
import LockedCameraCapture
import SwiftUI
import UniformTypeIdentifiers

@main
struct LockedCameraExtension: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            LockedCameraView(session: session)
        }
    }
}

private struct LockedCameraView: View {
    let session: LockedCameraCaptureSession
    @Environment(\.dismiss) private var dismiss
    @State private var preset: FilmPreset?
    @State private var pickerID = UUID()
    @State private var pending: LockedStill?
    @State private var saveError: String?
    @State private var launchError: String?
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                LockedViewfinder { info in
                    let photo = LockedCameraPhoto(presetID: preset?.id, capturedAt: Date())
                    pending = LockedStill(info: info, destination: photo.url(in: session.sessionContentURL))
                    save()
                } onCancel: { dismiss() }
                .id(pickerID)
                .disabled(saving)
            } else {
                ContentUnavailableView {
                    Label { Text("Camera unavailable", tableName: "CameraControl") } icon: { Image(systemName: "camera") }
                }
            }
            Button {
                Task {
                    do { try await session.openApplication(for: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)) }
                    catch { launchError = error.localizedDescription }
                }
            } label: {
                Label { Text(OpenCameraIntent.title) } icon: { Image(systemName: "lock.open") }
            }
            .disabled(saving)
            .padding(8)
        }
        .preferredColorScheme(.dark)
        .task {
            if let id = try? await OpenCameraIntent.appContext {
                preset = FilmPreset(rawValue: id)?.selectablePreset
            }
        }
        .alert(Text("Save failed", tableName: "CameraControl"), isPresented: errorBinding($saveError)) {
            Button { save() } label: { Text("Retry", tableName: "CameraControl") }
        } message: { Text(verbatim: saveError ?? "") }
        .alert(Text(OpenCameraIntent.title), isPresented: errorBinding($launchError)) {
        } message: { Text(verbatim: launchError ?? "") }
    }

    private func errorBinding(_ error: Binding<String?>) -> Binding<Bool> {
        Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })
    }

    private func save() {
        guard !saving, let pending else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) { try pending.write() }.value
                self.pending = nil
                pickerID = UUID()
            } catch { saveError = error.localizedDescription }
        }
    }
}

/// The system camera picker provides the viewfinder, rotation and physical shutter interaction.
private struct LockedViewfinder: UIViewControllerRepresentable {
    let onCapture: ([UIImagePickerController.InfoKey: Any]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: LockedViewfinder
        init(_ parent: LockedViewfinder) { self.parent = parent }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.onCapture(info)
        }
    }
}

private struct LockedStill: Sendable {
    let sourceURL: URL?
    let image: UIImage?
    let metadata: Data?
    let destination: URL

    init(info: [UIImagePickerController.InfoKey: Any], destination: URL) {
        self.destination = destination
        sourceURL = info[.imageURL] as? URL
        image = info[.originalImage] as? UIImage
        metadata = info[.mediaMetadata].flatMap {
            try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
        }
    }

    func write() throws {
        if let sourceURL {
            try Data(contentsOf: sourceURL, options: .mappedIfSafe).write(to: destination, options: .atomic)
            return
        }
        guard let image, let cgImage = image.cgImage else { throw CocoaError(.fileReadCorruptFile) }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        var properties = try metadata.flatMap {
            try PropertyListSerialization.propertyList(from: $0, options: [], format: nil) as? [CFString: Any]
        } ?? [:]
        properties[kCGImageDestinationLossyCompressionQuality] = 0.98
        if properties[kCGImagePropertyOrientation] == nil {
            properties[kCGImagePropertyOrientation] = CGImagePropertyOrientation(image.imageOrientation).rawValue
        }
        CGImageDestinationAddImage(output, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        try (data as Data).write(to: destination, options: .atomic)
    }
}

private extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
