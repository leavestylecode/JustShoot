import MapKit
import SwiftUI

/// A still Apple Maps preview can scroll with the photo without owning a second pan gesture.
struct PhotoLocationMap: View {
    static let height: CGFloat = 150
    let location: PhotoLocation
    let poster: UIImage?
    let settled: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var snapshot: MKMapSnapshotter.Snapshot?
    @State private var failed = false
    @State private var renderer: MKMapSnapshotter?

    private struct Request: Equatable {
        let location: PhotoLocation
        let size: CGSize
        let colorScheme: ColorScheme
        let scale: CGFloat
    }

    private var coordinate: CLLocationCoordinate2D {
        .init(latitude: location.latitude, longitude: location.longitude)
    }

    var body: some View {
        Button(action: openLocation) {
            GeometryReader { geometry in
                let request = Request(location: location, size: geometry.size, colorScheme: colorScheme, scale: displayScale)
                ZStack {
                    Color(uiColor: .secondarySystemBackground)
                    if let snapshot {
                        Image(uiImage: snapshot.image).resizable()
                        let point = snapshot.point(for: coordinate)
                        photoPin.position(x: point.x, y: point.y - 22)
                    } else if failed {
                        Label("Photo location", systemImage: "map").font(.subheadline)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .onChange(of: request, initial: true) { _, next in load(next) }
                .onChange(of: settled) { _, visible in
                    if visible && failed { load(request) }
                }
                .onDisappear { renderer?.cancel(); renderer = nil }
            }
            .frame(height: Self.height)
            .clipShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo location")
        .accessibilityIdentifier("gallery.info.map")
    }

    @ViewBuilder private var photoPin: some View {
        if let poster {
            VStack(spacing: -2) {
                Image(uiImage: poster).resizable().scaledToFill()
                    .frame(width: 42, height: 42).clipShape(.rect(cornerRadius: 4))
                    .padding(3).background(.white, in: .rect(cornerRadius: 7))
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9)).foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.26), radius: 2, y: 1)
        } else {
            Image(systemName: "mappin.circle.fill").font(.title).symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
        }
    }

    @MainActor private func load(_ request: Request) {
        renderer?.cancel()
        guard request.size.width > 0, request.size.height > 0 else { return }
        failed = false
        let options = MKMapSnapshotter.Options()
        let configuration = MKStandardMapConfiguration(elevationStyle: .flat)
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        options.size = request.size
        options.region = .init(center: coordinate, latitudinalMeters: 900, longitudinalMeters: 900)
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = request.colorScheme == .dark ? .dark : .light
            traits.displayScale = request.scale
        }
        let next = MKMapSnapshotter(options: options)
        renderer = next
        next.start { [weak next] image, _ in
            guard let next, renderer === next else { return }
            snapshot = image
            failed = image == nil
            renderer = nil
        }
    }

    private func openLocation() {
        let item: MKMapItem
        if #available(iOS 26, *) {
            item = MKMapItem(location: CLLocation(latitude: location.latitude, longitude: location.longitude), address: nil)
        } else {
            item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }
        item.name = String(localized: "Photo location")
        item.openInMaps()
    }
}
