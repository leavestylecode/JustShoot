import MapKit
import SwiftUI

struct PhotoInfoPanel: View {
    let photo: Photo
    let onClose: () -> Void
    @State private var location: PhotoLocation?
    @State private var atTop = true
    @State private var startedAtTop: Bool?
    @State private var exif: ParsedExifInfo?
    @State private var captureLook: PhotoFilmLook?
    @State private var editedLook: PhotoFilmLook?
    @State private var filename: String?
    @State private var byteCount: Int64?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    fileHeader
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "chevron.down").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("gallery.info.close")
                }

                if let exif {
                    cameraDetails(exif)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }

                if let location {
                    let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
                    Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 1000,
                        longitudinalMeters: 1000)), interactionModes: []) {
                        Marker("Photo location", coordinate: coordinate)
                    }
                    .frame(height: 150)
                    .clipShape(.rect(cornerRadius: 16))
                    .accessibilityLabel("Photo location")
                    .accessibilityIdentifier("gallery.info.map")
                    if let altitude = location.altitude {
                        Text("Altitude \(String(format: "%.1f", altitude))m").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let editedLook {
                    PhotoLookCard(look: editedLook.displayed(over: captureLook),
                                  showsNoLUT: editedLook.filmID == nil && captureLook == nil)
                    if let captureLook, captureLook.hasRecord {
                        DisclosureGroup("As Shot") {
                            PhotoLookCard(look: captureLook).padding(.top, 8)
                        }
                        .font(.subheadline)
                        .tint(.secondary)
                    }
                } else if let captureLook, captureLook.hasRecord {
                    PhotoLookCard(look: captureLook)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: Bool.self) { $0.frame(in: .named("photoInfoScroll")).minY >= -1 } action: { atTop = $0 }
        }
        .coordinateSpace(name: "photoInfoScroll")
        .simultaneousGesture(DragGesture(coordinateSpace: .global)
            .onChanged { _ in if startedAtTop == nil { startedAtTop = atTop } }
            .onEnded { drag in
                defer { startedAtTop = nil }
                if startedAtTop == true, drag.translation.height > 55, drag.translation.height > abs(drag.translation.width) {
                    onClose()
                }
            })
        .scrollBounceBehavior(.basedOnSize)
        .appPageBackground(showsGradient: false)
        .accessibilityAction(.escape, onClose)
        .task(id: PhotoFileReference(photo)) {
            let file = PhotoFileReference(photo)
            let asShot = PhotoFilmLook(filmID: photo.filmPresetName, filmName: photo.filmDisplayLabel,
                                       curve: photo.captureCurveData.flatMap { try? JSONDecoder().decode(PhotoEditCurve.self, from: $0) })
            captureLook = nil
            editedLook = nil
            exif = nil
            filename = nil
            byteCount = nil
            let assetID = file.assetID
            if asShot.hasRecord || assetID == nil { captureLook = asShot }
            location = assetID == nil ? PhotoLocation(latitude: photo.latitude, longitude: photo.longitude, altitude: photo.altitude) : nil
            if let assetID {
                let (name, place) = await Task.detached(priority: .userInitiated) { () -> (String?, PhotoLocation?) in
                    guard let asset = AssetImageLoader.shared.asset(id: assetID) else { return (nil, nil) }
                    let place = asset.location.flatMap { PhotoLocation(latitude: $0.coordinate.latitude,
                        longitude: $0.coordinate.longitude, altitude: $0.verticalAccuracy >= 0 ? $0.altitude : nil) }
                    return (PhotoLibrary.stillFilename(of: asset), place)
                }.value
                guard !Task.isCancelled else { return }
                filename = name
                location = place
            }
            if let assetID, let info = try? await PhotoLibrary.currentFileInfo(id: assetID) {
                guard !Task.isCancelled else { return }
                byteCount = info.bytes
                exif = info.exif
                let looks = info.adjustment?.looks(asShot: asShot) ?? (asShot, nil)
                captureLook = looks.0
                editedLook = looks.1
            } else {
                guard !Task.isCancelled else { return }
                captureLook = asShot
                let data = await PhotoImage.exifData(for: photo)
                let (info, localName) = await Task.detached(priority: .userInitiated) {
                    let info = data.map(ParsedExifInfo.parse) ?? .empty
                    let name = file.assetID == nil ? file.filename(localExtension: info.fileFormat) : nil
                    return (info, name)
                }.value
                guard !Task.isCancelled else { return }
                byteCount = data.map { Int64($0.count) }
                exif = info
                if assetID == nil, location == nil { location = info.location }
                if let localName { filename = localName }
            }
        }
    }

    private var fileHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(photo.timestamp, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let filename {
                Text(verbatim: filename)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func resolution(_ info: ParsedExifInfo) -> String? {
        guard let width = info.pixelWidth, let height = info.pixelHeight else { return nil }
        let megapixels = (Double(width) * Double(height) / 1e6).formatted(.number.precision(.fractionLength(0...1)))
        return "\(megapixels) MP  ·  \(width) × \(height)"
    }

    @ViewBuilder private func cameraDetails(_ info: ParsedExifInfo) -> some View {
        let unknown = String(localized: "Unknown")
        let camera = info.deviceInfo.map { device in
            let model = device.model == unknown ? "" : device.model
            let make = device.make == unknown || model.localizedCaseInsensitiveContains(device.make) ? "" : device.make
            return [make, model].filter { !$0.isEmpty }.joined(separator: " ")
        } ?? ""
        let lens = info.lensModel ?? ""
        let dimensions = resolution(info)
        let fileSize = byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let settings = [info.iso, info.focalLength, info.exposureBias, info.aperture, info.shutterSpeed]
            .compactMap { $0 }.filter { $0 != unknown }
        // With sparse EXIF, use the next available fact alongside the file format.
        let heading = [camera, lens].first { !$0.isEmpty }
        let headerText = heading ?? dimensions ?? ""
        let bodyDimensions = heading == nil ? nil : dimensions
        let showsLens = !camera.isEmpty && !lens.isEmpty
        let showsFileDetails = bodyDimensions != nil || fileSize != nil
        let hasHeader = !headerText.isEmpty || info.fileFormat != nil || info.flashFired != nil
        let hasBody = showsLens || showsFileDetails || !settings.isEmpty
        if hasHeader || hasBody {
            VStack(alignment: .leading, spacing: 0) {
                if hasHeader {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: headerText).font(.body)
                        Spacer(minLength: 0)
                        if let fired = info.flashFired {
                            Label {
                                if fired { Text("Flash fired") } else { Text("No flash") }
                            } icon: {
                                Image(systemName: fired ? "bolt.fill" : "bolt.slash")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        if let format = info.fileFormat {
                            Text(verbatim: format == "JPG" ? "JPEG" : format)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color(uiColor: .systemFill), in: .rect(cornerRadius: 5))
                                .fixedSize()
                        }
                    }
                    .padding(16)
                }
                if hasHeader && hasBody { Divider() }
                if hasBody {
                    VStack(alignment: .leading, spacing: 8) {
                        if showsLens { Text(verbatim: lens).font(.subheadline) }
                        if showsFileDetails {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if let bodyDimensions { Text(verbatim: bodyDimensions) }
                                Spacer(minLength: 0)
                                if let fileSize { Text(verbatim: fileSize).multilineTextAlignment(.trailing) }
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                        if (showsLens || showsFileDetails) && !settings.isEmpty { Divider() }
                        if !settings.isEmpty { exposureRow(settings) }
                    }
                    .padding(16)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.10)) }
        }
    }

    private func exposureRow(_ values: [String]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(values.indices, id: \.self) { index in
                    if index > 0 { Spacer(minLength: 8) }
                    Text(verbatim: values[index]).fixedSize()
                }
            }
            Text(verbatim: values.joined(separator: "  ·  "))
        }
        .font(.caption.monospacedDigit())
        .accessibilityElement(children: .combine)
    }
}
