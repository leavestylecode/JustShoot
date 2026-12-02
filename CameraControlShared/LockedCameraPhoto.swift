import Foundation

/// A session directory contains only complete, atomically published stills.
struct LockedCameraPhoto: Equatable, Sendable {
    let id: UUID
    let presetID: String

    init(id: UUID = UUID(), presetID: String?) {
        self.id = id
        self.presetID = presetID ?? "kodakPortra400"
    }

    init?(url: URL) {
        guard url.pathExtension == "photo" else { return nil }
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { return nil }
        self.init(id: id, presetID: String(parts[1]))
    }

    func url(in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString)_\(presetID).photo")
    }
}
