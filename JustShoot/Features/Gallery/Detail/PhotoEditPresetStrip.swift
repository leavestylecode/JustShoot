import SwiftUI

/// Centered dials follow the reading point. In tap-to-select strips, only the
/// items entering or leaving the viewport scale, so browsing keeps the selection.
struct PhotoEditorScrollScale: ViewModifier {
    let centered: Bool
    var enabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let enabled = enabled && !reduceMotion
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

struct PhotoEditPresetStrip<Content: View>: View {
    @ScaledMetric(relativeTo: .caption) private var minimumColumnWidth: CGFloat = 68
    // Reserve two lines each for the preset name and its localized status.
    @ScaledMetric(relativeTo: .caption) private var labelsHeight: CGFloat = 60
    let selectedID: String?
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        GeometryReader { geometry in
            let margin: CGFloat = 12
            let spacing: CGFloat = 4
            let available = max(1, geometry.size.width - 2 * margin)
            let count = max(1, Int((available + spacing) / (min(minimumColumnWidth, 116) + spacing)))
            let width = (available - CGFloat(count - 1) * spacing) / CGFloat(count)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: spacing) { content(width) }
                        .scrollTargetLayout()
                }
                .contentMargins(.horizontal, margin, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
        .frame(height: PhotoEditPresetMetrics.framedSide + PhotoEditPresetMetrics.captionGap + labelsHeight)
        .padding(.bottom, 4)
    }
}

private enum PhotoEditPresetMetrics {
    static let preview: CGFloat = 56
    static let ringInset: CGFloat = 4
    static let framedSide = preview + 2 * ringInset
    static let captionGap: CGFloat = 5
}

struct PhotoEditPresetButton<Preview: View>: View {
    let title: String
    let width: CGFloat
    var selected = false
    var caption: LocalizedStringResource? = nil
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
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(Color(uiColor: .systemBackground), Color.primary)
                                        .font(.system(size: 15, weight: .bold))
                                        .accessibilityHidden(true)
                                }
                        }
                    }
                VStack(spacing: 1) {
                    Text(verbatim: title)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : .secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.8)
                    if let caption {
                        Text(caption)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(width: width)
            .modifier(PhotoEditorScrollScale(centered: false))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(caption.map { Text($0) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
