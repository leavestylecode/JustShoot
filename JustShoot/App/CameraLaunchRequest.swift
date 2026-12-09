import SwiftData
import SwiftUI

/// The intent can run before storage is ready or the scene has mounted.
@MainActor @Observable
final class CameraLaunchRequest {
    static let shared = CameraLaunchRequest()
    static let lastFilmKey = "camera.lastFilmID"
    private(set) var pending = false

    func request() { pending = true }

    func consume() -> Bool {
        guard pending else { return false }
        pending = false
        return true
    }

    static func film(lastID: String?, visible: [FilmSource]) -> FilmSource {
        visible.first { $0.id == lastID } ?? visible.first ?? .preset(.kodakPortra400)
    }
}

/// A separate root lets a restored tab, sheet or gallery yield immediately to the viewfinder.
struct CameraLaunchHost: ViewModifier {
    let isReady: Bool
    @State private var showingCamera = false

    func body(content: Content) -> some View {
        Group {
            if showingCamera {
                LaunchedCameraView(isPresented: $showingCamera)
            } else {
                content
            }
        }
        .onChange(of: isReady && CameraLaunchRequest.shared.pending, initial: true) { _, ready in
            if ready, CameraLaunchRequest.shared.consume() { showingCamera = true }
        }
    }
}

private struct LaunchedCameraView: View {
    @Binding var isPresented: Bool
    @Query(sort: \CustomLUT.createdAt, order: .reverse) private var customLUTs: [CustomLUT]
    @State private var source: FilmSource?

    var body: some View {
        NavigationStack {
            if let source {
                CameraView(source: source)
                    .environment(\.cameraPresentation, $isPresented)
            }
        }
        .onAppear {
            guard source == nil else { return }
            let preferences = FilmPageSettings.shared.preferences
            let sources = FilmPagePreferences.catalogPresets.map(FilmSource.preset) + customLUTs.filter { !$0.isDeleted }.map(FilmSource.from)
            let lastID = UserDefaults.standard.string(forKey: CameraLaunchRequest.lastFilmKey)
            source = CameraLaunchRequest.film(lastID: lastID, visible: preferences.ordered(sources).filter(preferences.isVisible))
        }
    }
}
