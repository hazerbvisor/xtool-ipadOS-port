import SwiftUI

/// Shared visual vocabulary for the workspace. Insets and hit areas are
/// consistent across chrome; color is reserved for actions and status.
enum IDETheme {
    static let canvas = Color(red: 0.044, green: 0.064, blue: 0.100)
    static let editor = Color(red: 0.059, green: 0.080, blue: 0.120)
    static let chrome = Color(red: 0.067, green: 0.093, blue: 0.137)
    static let panel = Color(red: 0.079, green: 0.106, blue: 0.152)
    static let raised = Color(red: 0.112, green: 0.143, blue: 0.198)
    static let border = Color(red: 0.172, green: 0.206, blue: 0.271)
    static let ink = Color(red: 0.920, green: 0.947, blue: 0.981)
    static let muted = Color(red: 0.637, green: 0.698, blue: 0.785)
    static let accent = Color(red: 0.540, green: 0.763, blue: 1.000)
    static let accentInk = Color(red: 0.030, green: 0.090, blue: 0.170)
    static let success = Color(red: 0.449, green: 0.833, blue: 0.689)
    static let warning = Color(red: 0.998, green: 0.789, blue: 0.482)
    static let failure = Color(red: 1.000, green: 0.591, blue: 0.603)
    static let next = Color(red: 0.349, green: 0.492, blue: 0.664)
}

struct IDEChromeButton: ButtonStyle {
    enum Emphasis {
        case quiet, outlined, primary
    }

    var emphasis: Emphasis = .quiet
    var selected = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(emphasis == .primary ? IDETheme.accentInk
                : (selected ? IDETheme.accent : IDETheme.ink))
            .padding(.horizontal, emphasis == .quiet ? 8 : 13)
            .frame(minWidth: 44, minHeight: 44)
            .background {
                RoundedRectangle(cornerRadius: 8).fill(fill(pressed: configuration.isPressed))
            }
            .overlay {
                if emphasis == .outlined {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(IDETheme.border)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(isEnabled ? 1 : 0.48)
    }

    private func fill(pressed: Bool) -> Color {
        if emphasis == .primary { return IDETheme.accent.opacity(pressed ? 0.79 : 1) }
        if pressed { return IDETheme.raised }
        if selected { return IDETheme.accent.opacity(0.13) }
        return emphasis == .outlined ? IDETheme.panel : .clear
    }
}

struct IDEBrandMark: View {
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: "chevron.left.forwardslash.chevron.right")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(IDETheme.accent)
            .frame(width: size, height: size)
            .background(IDETheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.24))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.24).strokeBorder(IDETheme.accent.opacity(0.25))
            }
            .accessibilityHidden(true)
    }
}

struct IDEStatusText: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(title)
                .lineLimit(1)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(color)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(IDETheme.muted)
        .accessibilityElement(children: .combine)
    }
}
