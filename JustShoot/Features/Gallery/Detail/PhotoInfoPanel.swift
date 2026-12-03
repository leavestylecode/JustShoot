import SwiftUI

struct PhotoInfoPanel: View {
    let photo: Photo
    let dismisser: DragDismissController

    private struct Version: Equatable {
        let library: Int
        let edit: Int
    }

    private struct Request: Equatable {
        let version: Version
        let phase: DragDismissController.InformationPhase
    }

    private struct Metadata {
        let version: Version
        var location: PhotoLocation?
        var exif: ParsedExifInfo?
        var captureLook: PhotoFilmLook?
        var editedLook: PhotoFilmLook?
        var filename: String?
        var byteCount: Int64?
        var originalByteCount: Int64?
        var isEdited = false
        var hasCurrentFile = false
    }

    @State private var metadata: Metadata?
    @State private var libraryVersion = 0
    @State private var hasOpenedMap = false

    private func close() { dismisser.setInformationVisible(false) }

    var body: some View {
        let request = Request(version: Version(library: libraryVersion, edit: PhotoEditChanges.shared[photo]),
                              phase: dismisser.informationPhase)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                fileHeader
                Spacer()
                Button(action: close) {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("gallery.info.close")
            }

            if let exif = metadata?.exif {
                cameraDetails(exif)
            } else {
                RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemBackground))
                    .frame(height: 106).accessibilityHidden(true)
            }

            if let location = metadata?.location {
                if hasOpenedMap {
                    let poster = dismisser.currentViewport.flatMap { $0.photoID == photo.id ? $0.transitionImage : nil }
                    PhotoLocationMap(location: location, poster: poster, settled: request.phase == .information)
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                        .frame(height: PhotoLocationMap.height).accessibilityHidden(true)
                }
                if let altitude = location.altitude {
                    Text("Altitude \(String(format: "%.1f", altitude))m").font(.caption).foregroundStyle(.secondary)
                }
            }

            let captureLook = metadata?.captureLook
            if let editedLook = metadata?.editedLook {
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
        .accessibilityAction(.escape, close)
        .onChange(of: request.phase, initial: true) { _, phase in
            if phase == .information { hasOpenedMap = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .photoLibraryDidReconcile)) { _ in libraryVersion += 1 }
        .task(id: request) { await load(request) }
    }

    private func load(_ request: Request) async {
        guard request.phase != .moving, !photo.isDeleted else { return }
        let requested = request.phase == .information
        if let metadata, metadata.version == request.version, metadata.hasCurrentFile || !requested { return }
        if !requested {
            // Prepare only the current photo after browsing pauses. Never download an iCloud original speculatively.
            guard photo.assetLocalIdentifier != nil else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        }
        guard !Task.isCancelled, !photo.isDeleted else { return }
        let file = PhotoFileReference(photo)
        let asShot = PhotoFilmLook(filmID: photo.filmPresetName, filmName: photo.filmDisplayLabel,
                                   curve: photo.captureCurveData.flatMap { try? JSONDecoder().decode(PhotoEditCurve.self, from: $0) })
        var result = Metadata(version: request.version, captureLook: asShot)
        if let assetID = file.assetID {
            (result.filename, result.location) = await Task.detached(priority: .utility) { () -> (String?, PhotoLocation?) in
                guard let asset = AssetImageLoader.shared.asset(id: assetID) else { return (nil, nil) }
                let place = asset.location.flatMap { PhotoLocation(latitude: $0.coordinate.latitude,
                    longitude: $0.coordinate.longitude, altitude: $0.verticalAccuracy >= 0 ? $0.altitude : nil) }
                return (PhotoLibrary.stillFilename(of: asset), place)
            }.value
            guard !Task.isCancelled else { return }
            // A remote original can take time. Show the locally available filename and GPS once at rest.
            if requested, metadata == nil, dismisser.informationPhase == .information {
                metadata = result
            }
            if let info = try? await PhotoLibrary.currentFileInfo(id: assetID, networkAccessAllowed: requested) {
                result.byteCount = info.bytes
                result.originalByteCount = info.originalBytes
                result.isEdited = info.isEdited
                result.exif = info.exif
                (result.captureLook, result.editedLook) = info.adjustment?.looks(asShot: asShot) ?? (asShot, nil)
                result.hasCurrentFile = true
            }
        } else {
            result.location = PhotoLocation(latitude: photo.latitude, longitude: photo.longitude, altitude: photo.altitude)
        }
        if !result.hasCurrentFile && requested {
            guard !Task.isCancelled else { return }
            let data = await PhotoImage.exifData(for: photo)
            let (info, localName) = await Task.detached(priority: .utility) {
                let info = data.map(ParsedExifInfo.parse) ?? .empty
                return (info, file.assetID == nil ? file.filename(localExtension: info.fileFormat) : nil)
            }.value
            result.exif = info
            if file.assetID == nil, photo.assetLocalIdentifier == nil {
                result.byteCount = data.map { Int64($0.count) }
                result.location = result.location ?? info.location
                result.filename = localName
                result.hasCurrentFile = data != nil
            }
        }
        guard !Task.isCancelled, dismisser.informationPhase == request.phase else { return }
        // Keep the finished snapshot until the selection or its version changes.
        metadata = result
    }

    private var fileHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(photo.timestamp, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let filename = metadata?.filename {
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
        let fileSize = metadata?.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let originalSize = metadata?.originalByteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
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
                            Image(systemName: fired ? "bolt.fill" : "bolt.slash")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityLabel(fired ? Text("Flash fired") : Text("No flash"))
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
                                if let fileSize {
                                    if let originalSize {
                                        Text("Edited \(fileSize) · Original \(originalSize)")
                                            .multilineTextAlignment(.trailing)
                                    } else if metadata?.isEdited == true {
                                        Text("Edited \(fileSize)")
                                    } else {
                                        Text(verbatim: fileSize)
                                    }
                                }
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
