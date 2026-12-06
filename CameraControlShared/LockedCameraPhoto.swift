import Foundation

/// A session directory contains only complete, atomically published stills.
struct LockedCameraPhoto: Equatable, Sendable {
    let id: UUID
    let presetID: String
    let capturedAt: Date?
    let timeZone: TimeZone?

    init(id: UUID = UUID(), presetID: String?, capturedAt: Date? = nil, timeZone: TimeZone = .current) {
        self.id = id
        self.presetID = presetID ?? "kodakPortra400"
        self.capturedAt = capturedAt.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
        self.timeZone = capturedAt.flatMap { TimeZone(secondsFromGMT: timeZone.secondsFromGMT(for: $0)) }
    }

    init?(url: URL) {
        guard url.pathExtension == "photo" else { return nil }
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { return nil }
        let details = parts[1].split(separator: "_", maxSplits: 2)
        if details.count == 3, let timestamp = Int64(details[0]), let offset = Int(details[1]),
           let timeZone = TimeZone(secondsFromGMT: offset) {
            self.init(id: id, presetID: String(details[2]), capturedAt: Date(timeIntervalSince1970: Double(timestamp)), timeZone: timeZone)
        } else {
            self.init(id: id, presetID: String(parts[1]))
        }
    }

    func url(in directory: URL) -> URL {
        if let capturedAt, let timeZone {
            let timestamp = Int64(capturedAt.timeIntervalSince1970)
            return directory.appendingPathComponent("\(id.uuidString)_\(timestamp)_\(timeZone.secondsFromGMT())_\(presetID).photo")
        }
        return directory.appendingPathComponent("\(id.uuidString)_\(presetID).photo")
    }
}
