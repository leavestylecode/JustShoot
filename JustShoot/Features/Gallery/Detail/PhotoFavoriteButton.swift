import Photos
import SwiftUI

/// Read the settled asset only. The button is keyed by asset ID so a late read
/// or write can never change the heart on the next photo.
struct PhotoFavoriteButton: View {
    let assetID: String?
    let onError: (String) -> Void
    @State private var favorite: Bool?
    @State private var saving = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Button {
            guard let assetID, let favorite, !saving else { return }
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await PhotoLibrary.setFavorite(!favorite, id: assetID)
                    self.favorite = !favorite
                } catch {
                    if (error as NSError).code != PHPhotosError.Code.userCancelled.rawValue {
                        onError(error.localizedDescription)
                    }
                }
            }
        } label: {
            Label("Favorite", systemImage: favorite == true ? "heart.fill" : "heart")
        }
        .disabled(favorite == nil || saving)
        .accessibilityLabel("Favorite")
        .accessibilityAddTraits(favorite == true ? .isSelected : [])
        .accessibilityIdentifier("gallery.favorite")
        .task(id: scenePhase) {
            guard scenePhase == .active, let assetID else { return }
            let state = await PhotoLibrary.favorite(id: assetID)
            if !Task.isCancelled, !saving { favorite = state }
        }
    }
}
