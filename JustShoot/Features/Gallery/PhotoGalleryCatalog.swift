import Foundation
import SwiftData

/// Built at the query boundary. Selection, gestures and toolbar updates share this index.
@MainActor
final class PhotoGalleryCatalog {
    struct Item: Identifiable {
        let id: UUID
        let photo: Photo
        let modelID: PersistentIdentifier
    }

    let items: [Item]
    let photos: [Photo]
    let ids: [UUID]
    let indexByID: [UUID: Int]
    let revisions: [UUID: PhotoGridItemRevision]

    init(_ rows: [Photo]) {
        var photos: [Photo] = [], ids: [UUID] = [], items: [Item] = []
        var indexByID: [UUID: Int] = [:], revisions: [UUID: PhotoGridItemRevision] = [:]
        photos.reserveCapacity(rows.count)
        ids.reserveCapacity(rows.count)
        items.reserveCapacity(rows.count)
        indexByID.reserveCapacity(rows.count)
        revisions.reserveCapacity(rows.count)
        for photo in rows where !photo.isDeleted {
            let id = photo.id
            let assetID = photo.assetLocalIdentifier
            indexByID[id] = photos.count
            photos.append(photo)
            ids.append(id)
            items.append(Item(id: id, photo: photo, modelID: photo.persistentModelID))
            revisions[id] = PhotoGridItemRevision(assetID: assetID, isLive: photo.isLivePhoto,
                editRevision: PhotoEditChanges.shared.revision(for: assetID))
        }
        self.photos = photos
        self.ids = ids
        self.items = items
        self.indexByID = indexByID
        self.revisions = revisions
    }

    subscript(id: UUID) -> Photo? {
        guard let index = indexByID[id] else { return nil }
        return photos[index]
    }
}
