import SwiftUI

/// Liquid Glass on macOS 26+, a regular material on older systems.
///
/// macOS 26 "Liquid Glass" is Opt-In per surface: `.glassEffect` gives the real
/// material with its specular edge and refraction. Everything below macOS 26
/// falls back to `NSVisualEffectView`-backed material so the layout is identical.
struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 16
    var tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    .regular.tint(tint),
                    in: .rect(cornerRadius: cornerRadius)
                )
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
                )
        }
    }
}

extension View {
    /// Wrap a panel in Liquid Glass (macOS 26+) or material (older).
    func glassSurface(cornerRadius: CGFloat = 16, tint: Color? = nil) -> some View {
        modifier(GlassSurface(cornerRadius: cornerRadius, tint: tint))
    }

    /// Toolbar/button styling that matches the system glass buttons on macOS 26.
    @ViewBuilder
    func glassButtonStyle() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}
