import SwiftUI

/// The same square response graph and output swatches identify a curve in the editor and its metadata.
struct PhotoCurveThumbnail: View {
    let data: CurvePreviewData
    let preset: CurvePreset?
    var selected = false

    var body: some View {
        let accent = preset?.graphAccent ?? Color.mint
        VStack(spacing: 2) {
            CurveGraphView(data: data, accent: accent, showsGrid: true, guideColor: .white)
            CurveOutputStrip(data: data).frame(height: 4)
        }
        .padding(6)
        .aspectRatio(1, contentMode: .fit)
        .background(Color(white: 0.10), in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .white.opacity(0.15),
                lineWidth: selected ? 2 : 0.5)
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}
