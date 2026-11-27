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
        photos = rows.filter { !$0.isDeleted }
        ids = photos.map(\.id)
        items = zip(ids, photos).map { Item(id: $0, photo: $1, modelID: $1.persistentModelID) }
        indexByID = Dictionary(uniqueKeysWithValues: zip(ids, photos.indices))
        revisions = Dictionary(uniqueKeysWithValues: zip(ids, photos.map {
            PhotoGridItemRevision(assetID: $0.assetLocalIdentifier, isLive: $0.isLivePhoto,
                editRevision: PhotoEditChanges.shared[$0])
        }))
    }

    subscript(id: UUID) -> Photo? {
        guard let index = indexByID[id] else { return nil }
        return photos[index]
    }
}
