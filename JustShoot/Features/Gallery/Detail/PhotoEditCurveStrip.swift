import SwiftUI

struct PhotoEditCurveStrip: View {
    struct Options {
        static let photo = "editor.curve.photo"
        static let draft = "editor.curve.draft"
        let photoID: String
        let selectedID: String

        init(photo: PhotoEditCurve, selected: PhotoEditCurve, entries: [FilmCurveLibrary.Entry]) {
            func libraryID(for curve: PhotoEditCurve) -> String? {
                entries.first { curve.hasSameVersion(as: $0.editCurve) }?.id
            }
            photoID = libraryID(for: photo) ?? Self.photo
            selectedID = selected.hasSameVersion(as: photo) ? photoID : libraryID(for: selected) ?? Self.draft
        }
    }

    @ObservedObject var library: FilmCurveLibrary
    let photo: PhotoEditCurve
    @Binding var selection: PhotoEditCurve
    let manage: () -> Void

    var body: some View {
        let entries = library.visibleEntries
        let options = Options(photo: photo, selected: selection, entries: entries)
        PhotoEditPresetStrip(selectedID: options.selectedID) { width in
            if options.photoID == Options.photo {
                snapshotCard(photo, width: width, selected: options.selectedID == Options.photo, caption: "Used in photo")
                    .id(Options.photo)
            }
            // The curve manager can hide or revise a curve while its preview is active.
            if options.selectedID == Options.draft {
                snapshotCard(selection, width: width, selected: true, caption: "Current edit")
                    .id(Options.draft)
            }
            ForEach(entries) { entry in
                PhotoEditPresetButton(title: entry.displayName, width: width, selected: options.selectedID == entry.id,
                                      caption: options.photoID == entry.id ? "Used in photo" : nil) {
                    selection = entry.editCurve
                } preview: {
                    if let data = library.previewData(for: entry) {
                        PhotoCurveThumbnail(data: data, preset: CurvePreset(rawValue: entry.id))
                    }
                }
                .id(entry.id)
            }
            PhotoEditPresetButton(title: String(localized: "Manage"), width: width, action: manage) {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay { Image(systemName: "slider.horizontal.3").font(.title3) }
            }
            .accessibilityLabel("Manage Curves")
            .accessibilityIdentifier("editor.manageCurves")
        }
    }

    private func snapshotCard(_ curve: PhotoEditCurve, width: CGFloat, selected: Bool,
                              caption: LocalizedStringResource) -> some View {
        PhotoEditPresetButton(title: curve.label, width: width, selected: selected, caption: caption) {
            selection = curve
        } preview: { PhotoCurveThumbnail(data: curve.resolved.previewData, preset: nil) }
    }
}
