import Foundation
import SwiftData

/// Built at the query boundary. Selection, gestures and toolbar updates share this index.
@MainActor
final class PhotoGalleryCatalog {
    enum Item: Identifiable {
        case saved(id: UUID, photo: Photo, modelID: PersistentIdentifier)
        case pending(CapturePreview)

        var id: UUID {
            switch self {
            case let .saved(id, _, _): id
            case let .pending(preview): preview.id
            }
        }

        var photo: Photo? {
            guard case let .saved(_, photo, _) = self, !photo.isDeleted,
                  photo.modelContext != nil || photo.persistentModelID.storeIdentifier == nil else { return nil }
            return photo
        }
    }

    let pending: CapturePreview?

    let items: [Item]
    let photos: [Photo]
    let ids: [UUID]
    let assetIDs: [String?]
    let indexByID: [UUID: Int]
    let revisions: [UUID: PhotoGridItemRevision]

    init(_ rows: [Photo], pending: CapturePreview? = nil) {
        var photos: [Photo] = [], ids: [UUID] = [], assetIDs: [String?] = [], items: [Item] = []
        var indexByID: [UUID: Int] = [:], revisions: [UUID: PhotoGridItemRevision] = [:]
        photos.reserveCapacity(rows.count)
        ids.reserveCapacity(rows.count)
        assetIDs.reserveCapacity(rows.count)
        items.reserveCapacity(rows.count)
        indexByID.reserveCapacity(rows.count)
        revisions.reserveCapacity(rows.count)
        for photo in rows where !photo.isDeleted {
            let id = photo.id
            let assetID = photo.assetLocalIdentifier
            indexByID[id] = photos.count
            photos.append(photo)
            ids.append(id)
            assetIDs.append(assetID)
            items.append(.saved(id: id, photo: photo, modelID: photo.persistentModelID))
            revisions[id] = PhotoGridItemRevision(assetID: assetID, isLive: photo.isLivePhoto,
                editRevision: PhotoEditChanges.shared.revision(for: assetID))
        }
        if let pending, indexByID[pending.id] == nil {
            let index = photos.firstIndex { $0.timestamp > pending.captureDate } ?? items.endIndex
            items.insert(.pending(pending), at: index)
            ids.insert(pending.id, at: index)
            assetIDs.insert(nil, at: index)
            for i in index..<ids.count { indexByID[ids[i]] = i }
            self.pending = pending
        } else {
            self.pending = nil
        }
        self.photos = photos
        self.ids = ids
        self.assetIDs = assetIDs
        self.items = items
        self.indexByID = indexByID
        self.revisions = revisions
    }

    subscript(id: UUID) -> Photo? {
        guard let index = indexByID[id] else { return nil }
        return items[index].photo
    }
}
