import SwiftUI

/// Quiet surfaces keep the hierarchy stable across artwork and appearances.
struct FiloPalette {
    let scheme: ColorScheme
    var canvas: Color { color(0xF5F5F2, 0x191918) }
    var surface: Color { color(0xFDFDFC, 0x242423) }
    var text: Color { color(0x242423, 0xF0F0EC) }
    var secondary: Color { color(0x64645E, 0xB1B1A8) }
    var accent: Color { color(0x287C74, 0x88C7BA) }
    var warning: Color { color(0x956017, 0xE6B76C) }
    var failure: Color { color(0xB34437, 0xEF9A8C) }
    var border: Color { text.opacity(scheme == .dark ? 0.13 : 0.10) }
    var hover: Color { text.opacity(0.055) }

    private func color(_ light: UInt32, _ dark: UInt32) -> Color {
        let value = scheme == .dark ? dark : light
        return Color(.sRGB, red: Double((value >> 16) & 255) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255, opacity: 1)
    }
}

/// Native menus retain their keyboard behavior and their full rectangular hit area.
struct QuietControl: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        let palette = FiloPalette(scheme: colorScheme)
        content
            .background(hovering && isEnabled ? palette.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.secondary, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
    }
}
