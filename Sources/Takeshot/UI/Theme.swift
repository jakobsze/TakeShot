import SwiftUI
import AppKit

/// The two looks of the app. `classic` uses the system's own colours and controls; `graphite` is
/// always dark: flat near-black surfaces, hairlines, pill buttons, orange for what is selected, on or
/// adjustable, and white for the main action. Graphite is the app's look; TAKESHOT_STYLE=classic
/// shows the old one.
enum Theme {
    static let isGraphite = ProcessInfo.processInfo.environment["TAKESHOT_STYLE"] != "classic"

    private static func pick(_ graphite: Color, _ classic: Color) -> Color { isGraphite ? graphite : classic }
    private static func gray(_ v: Int) -> Color { Color(.sRGB, white: Double(v) / 255, opacity: 1) }

    // Surfaces
    static let panel = pick(gray(0x18), Color(nsColor: .windowBackgroundColor))
    static let canvas = pick(gray(0x20), Color(nsColor: .underPageBackgroundColor))
    static let timeline = pick(gray(0x18), Color(nsColor: .windowBackgroundColor).opacity(0.6))
    static let raised = gray(0x22)
    static let pressed = gray(0x30)
    static let hairline = Color.white.opacity(0.08)

    // Accent: the website's orange.
    private static let orange = Color(.sRGB, red: 1, green: 0x48 / 255, blue: 0, opacity: 1)
    static let accent = pick(orange, .accentColor)
    static let onAccent = Color.white
    static let selectedTab = pick(orange, Color.white.opacity(0.16))
    static let record = pick(orange, Color(nsColor: .systemRed))

    /// Before any window opens: menus, sheets and alerts follow it too.
    @MainActor static func applyAppearance() {
        if isGraphite { NSApp.appearance = NSAppearance(named: .darkAqua) }
    }
}

// MARK: - Buttons

/// A pill with a hairline; `prominent`: white with dark text.
struct GraphiteButtonStyle: ButtonStyle {
    var prominent = false
    /// The donation button: always the brand orange (#FF4800) with white text.
    var coffee = false

    func makeBody(configuration: Configuration) -> some View { Pill(configuration: configuration, prominent: prominent, coffee: coffee) }

    private struct Pill: View {
        let configuration: ButtonStyle.Configuration
        let prominent: Bool
        var coffee = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size
        @State private var hovered = false

        var body: some View {
            let small = size == .small || size == .mini
            let fill: Color = coffee ? Color(red: 1, green: (configuration.isPressed ? 0x3A : (hovered ? 0x5E : 0x48)) / 255.0, blue: hovered && !configuration.isPressed ? 0x1F / 255.0 : 0)
                : prominent ? Color.white.opacity(configuration.isPressed ? 0.75 : (hovered ? 0.88 : 1))
                : (configuration.isPressed ? Theme.pressed : (hovered ? Color.white.opacity(0.09) : Color.white.opacity(0.035)))
            configuration.label
                .font(.system(size: small ? 11.5 : 12.5, weight: prominent || coffee ? .medium : .regular))
                .lineLimit(1)
                .foregroundStyle(prominent ? Color(white: 0.09) : (configuration.role == .destructive ? Color(.sRGB, red: 1, green: 0.5, blue: 0.42, opacity: 1) : Color.white.opacity(0.88)))
                .padding(.horizontal, small ? 10 : 13)
                .frame(minHeight: small ? 24 : 30)
                .background(Capsule(style: .continuous).fill(fill))
                .overlay(Capsule(style: .continuous).strokeBorder(prominent || coffee ? .clear : Theme.hairline, lineWidth: 1))
                .contentShape(Capsule(style: .continuous))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovered = $0 }
        }
    }
}

/// A button that stays lit while on (loop).
private struct GraphiteToggleButtonStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .foregroundStyle(configuration.isOn ? Theme.onAccent : Color.white.opacity(0.88))
                .frame(width: 34, height: 30)
                .background(Capsule(style: .continuous).fill(configuration.isOn ? Theme.accent : Color.white.opacity(0.035)))
                .overlay(Capsule(style: .continuous).strokeBorder(configuration.isOn ? .clear : Theme.hairline, lineWidth: 1))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// The look-dependent changes. Modifiers, not `if/else` in a `View` extension: there both branches
/// carry the whole view's type, so every helper stacked on another doubled it, until the compiler
/// never finished.
private struct Styled: ViewModifier {
    enum Kind { case app, prominent, toolbar, onOff, titleBar, form, panel }
    let kind: Kind

    func body(content: Content) -> some View {
        switch (kind, Theme.isGraphite) {
        case (.app, true): content.buttonStyle(GraphiteButtonStyle()).menuStyle(.button).tint(Theme.accent)
        case (.prominent, true): content.buttonStyle(GraphiteButtonStyle(prominent: true))
        case (.prominent, false): content.buttonStyle(.borderedProminent)
        case (.toolbar, true): content.buttonStyle(GraphiteButtonStyle()).menuStyle(.button)
        case (.onOff, true): content.toggleStyle(GraphiteToggleButtonStyle())
        case (.onOff, false): content.toggleStyle(.button)
        case (.titleBar, true): content.toolbarBackground(Theme.panel, for: .windowToolbar).toolbarBackground(.visible, for: .windowToolbar)
        case (.form, true): content.scrollContentBackground(.hidden).background(Theme.panel)
        case (.panel, true): content.background(Theme.panel)
        default: content
        }
    }
}

extension View {
    /// Put on the root of every window and sheet.
    func appStyle() -> some View { modifier(Styled(kind: .app)) }
    /// The one main action of a window.
    func prominentButton() -> some View { modifier(Styled(kind: .prominent)) }
    func toolbarButton() -> some View { modifier(Styled(kind: .toolbar)) }
    func onOffButton() -> some View { modifier(Styled(kind: .onOff)) }
    /// Flat window: the title bar in the panel's colour, without the system's separate shade.
    func flatTitleBar() -> some View { modifier(Styled(kind: .titleBar)) }
    func panelForm() -> some View { modifier(Styled(kind: .form)) }
    /// A sheet's or small window's background.
    func panelBackground() -> some View { modifier(Styled(kind: .panel)) }
}

extension ToolbarContent {
    /// Newer macOS puts toolbar items on glass; the pills bring their own background.
    @ToolbarContentBuilder func flatItems() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            self.sharedBackgroundVisibility(Theme.isGraphite ? .hidden : .automatic)
        } else {
            self
        }
    }
}

// MARK: - Slider

/// A slider whose track is the whole row: name inside on the left, filled up to a thin marker,
/// with the value as an editable field at the end.
struct TrackSlider<Field: View>: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let onChange: (Double) -> Void
    let onEditing: (Bool) -> Void
    @ViewBuilder var field: Field
    @State private var dragging = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { geo in
                let span = max(0.000001, range.upperBound - range.lowerBound)
                let part = CGFloat(min(max((value - range.lowerBound) / span, 0), 1))
                let x = 3 + part * max(1, geo.size.width - 6)
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.accent.opacity(dragging || hovered ? 0.34 : 0.24)).frame(width: x)
                    Text(label).font(.system(size: 12.5)).foregroundStyle(Color.white.opacity(0.75)).lineLimit(1).padding(.leading, 11)
                    Capsule().fill(Theme.accent).frame(width: 2, height: 16).offset(x: x - 1)
                }
                // The whole track takes the mouse, not only its filled part.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if !dragging { dragging = true; onEditing(true) }
                        onChange(range.lowerBound + Double(min(max((v.location.x - 3) / max(1, geo.size.width - 6), 0), 1)) * span)
                    }
                    .onEnded { _ in dragging = false; onEditing(false) })
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityValue(String(format: "%.2f", value))
                .accessibilityAdjustableAction { direction in
                    let step = span / 20
                    onChange(min(max(value + (direction == .increment ? step : -step), range.lowerBound), range.upperBound))
                }
            }
            Rectangle().fill(Theme.hairline).frame(width: 1)
            field
        }
        .frame(height: 32)
        .listRowSeparator(.hidden)
        .background(Color.black.opacity(0.22))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1).allowsHitTesting(false))
    }
}

/// An inspector section whose title folds it. Remembered by title.
struct FoldingSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @AppStorage private var folded: Bool

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
        _folded = AppStorage(wrappedValue: false, "inspectorFolded.\(title)")
    }

    var body: some View {
        Section {
            if !folded { content }
        } header: {
            Button { folded.toggle() } label: {
                HStack {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.white.opacity(0.9))
                    Spacer()
                    symbolImage("chevron.down", size: 12).font(.system(size: 10, weight: .medium)).foregroundStyle(Color.white.opacity(0.45))
                        .rotationEffect(.degrees(folded ? -90 : 0))
                }
                .padding(.bottom, folded ? 14 : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(folded ? "Shows this section" : "Hides this section")
        }
    }
}
