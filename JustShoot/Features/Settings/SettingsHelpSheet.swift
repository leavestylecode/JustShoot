import SwiftUI

struct SettingsHelpButton<Sheet: View>: View {
    let title: LocalizedStringKey
    let identifier: String
    @ViewBuilder let sheet: () -> Sheet
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: {
            Image(systemName: "questionmark.circle")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("About \(Text(title))"))
        .accessibilityIdentifier(identifier)
        .sheet(isPresented: $isPresented) {
            sheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

struct SettingsHelpSheet<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                ticket(minimumHeight: max(0, min(viewport.size.height, 540) - 32))
                    .padding(16)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func ticket(minimumHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)
                .padding(.top, 20)
            perforation
                .padding(.horizontal, 12)
                .accessibilityHidden(true)
                .anchorPreference(key: TicketSeam.self, value: .center) { $0 }
                .padding(.top, 14)

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(16)
        }
        .frame(minHeight: minimumHeight, idealHeight: minimumHeight)
        .backgroundPreferenceValue(TicketSeam.self) { seam in
            GeometryReader { geometry in
                if let seam {
                    let notches = TicketNotches(seamY: geometry[seam].y)
                    if #available(iOS 26.0, *) {
                        ticketSurface(ConcentricRectangle(corners: .concentric(minimum: .fixed(16)), isUniform: true),
                                      notches: notches)
                    } else {
                        ticketSurface(RoundedRectangle(cornerRadius: 16), notches: notches)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func ticketSurface(_ corners: some Shape, notches: TicketNotches) -> some View {
        let border = Color.primary.opacity(0.15)
        return corners.fill(colorScheme == .dark ? AppBrand.ink : AppBrand.paper)
            .overlay { corners.fill(.white.opacity(colorScheme == .dark ? 0.09 : 0.36)) }
            .overlay { corners.stroke(border, lineWidth: 1) }
            .overlay { notches.stroke(border, lineWidth: 1) }
            .mask(Rectangle().subtracting(notches))
            .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
    }

    private var perforation: some View {
        GeometryReader { geometry in
            Path { line in
                line.move(to: CGPoint(x: 0, y: 0.5))
                line.addLine(to: CGPoint(x: geometry.size.width, y: 0.5))
            }
            .stroke(Color.primary.opacity(0.34), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
        .frame(height: 1)
    }
}

/// The question mark follows the title at every text size. Only the switch uses the trailing column.
struct SettingsHelpRow<Sheet: View>: View {
    let title: LocalizedStringKey
    let identifier: String
    var icon: SettingsIcon?
    var isOn: Binding<Bool>?
    @ViewBuilder let sheet: () -> Sheet

    var body: some View {
        HStack(spacing: 0) {
            if let isOn {
                Button { isOn.wrappedValue.toggle() } label: {
                    heading.frame(minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            } else {
                heading.accessibilityAddTraits(.isHeader)
            }

            SettingsHelpButton(title: title, identifier: isOn == nil ? identifier : identifier + ".help", sheet: sheet)
                // Center the full tap target on the title without adding space above or below it.
                .frame(height: 0)
            Spacer(minLength: 4)
            if let isOn {
                Toggle(title, isOn: isOn)
                    .labelsHidden()
                    .tint(.green)
                    .accessibilityIdentifier(identifier)
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 15) {
            icon
            Text(title)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private enum TicketSeam: PreferenceKey {
    static let defaultValue: Anchor<CGPoint>? = nil

    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) {
        value = nextValue() ?? value
    }
}

private struct TicketNotches: Shape {
    let seamY: CGFloat

    func path(in rect: CGRect) -> Path {
        var notches = Path()
        let radius: CGFloat = 7
        for x in [rect.minX, rect.maxX] {
            let hole = CGRect(x: x - radius, y: rect.minY + seamY - radius,
                              width: radius * 2, height: radius * 2)
            notches.addEllipse(in: hole)
        }
        return notches
    }
}
