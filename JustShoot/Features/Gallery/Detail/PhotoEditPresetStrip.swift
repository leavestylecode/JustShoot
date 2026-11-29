import SwiftUI

/// Centered dials follow the reading point. In tap-to-select strips, only the
/// items entering or leaving the viewport scale, so browsing keeps the selection.
struct PhotoEditorScrollScale: ViewModifier {
    let centered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let enabled = !reduceMotion
        let centered = centered
        content.visualEffect { item, geometry in
            let width = max(1, geometry.size.width)
            let viewport = geometry.bounds(of: .scrollView(axis: .horizontal))
            let distance = abs((viewport?.midX ?? width / 2) - width / 2)
            let inset = centered ? 0 : max(0, (viewport?.width ?? 0) / 2 - width)
            let fraction = min(1, max(0, distance - inset) / width)
            return item.scaleEffect(enabled ? 1 - 0.08 * fraction : 1)
        }
    }
}

/// Film covers and curve graphs use the same columns, caption baseline and selection ring.
struct PhotoEditPresetStrip<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var minimumColumnWidth: CGFloat = 68
    @ScaledMetric(relativeTo: .caption) private var captionHeight: CGFloat = 17
    let selectedID: String?
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        let labels = captionHeight * (typeSize.isAccessibilitySize ? 2 : 1)
        GeometryReader { geometry in
            let margin: CGFloat = 12
            let spacing: CGFloat = 4
            let available = max(1, geometry.size.width - 2 * margin)
            let count = max(1, Int((available + spacing) / (min(minimumColumnWidth, 116) + spacing)))
            let width = (available - CGFloat(count - 1) * spacing) / CGFloat(count)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: spacing) { content(width) }
                        .scrollTargetLayout()
                }
                .contentMargins(.horizontal, margin, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .onAppear {
                    if let selectedID { proxy.scrollTo(selectedID, anchor: .leading) }
                }
            }
        }
        .frame(height: PhotoEditPresetMetrics.framedSide + PhotoEditPresetMetrics.captionGap + labels)
        .padding(.bottom, 6)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }
}

private enum PhotoEditPresetMetrics {
    static let preview: CGFloat = 56
    static let ringInset: CGFloat = 4
    static let framedSide = preview + 2 * ringInset
    static let captionGap: CGFloat = 5
}

struct PhotoEditPresetButton<Preview: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let width: CGFloat
    var selected = false
    let action: () -> Void
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        Button(action: action) {
            VStack(spacing: PhotoEditPresetMetrics.captionGap) {
                preview()
                    .frame(width: PhotoEditPresetMetrics.preview, height: PhotoEditPresetMetrics.preview)
                    .padding(PhotoEditPresetMetrics.ringInset)
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 8 + PhotoEditPresetMetrics.ringInset)
                                .strokeBorder(.primary, lineWidth: 2)
                        }
                    }
                Text(verbatim: title)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : .secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1, reservesSpace: true)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: width)
            .modifier(PhotoEditorScrollScale(centered: false))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
