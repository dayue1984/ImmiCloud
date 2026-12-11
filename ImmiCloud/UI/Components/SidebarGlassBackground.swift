import AppKit
import SwiftUI

/// The sidebar surface.
///
/// macOS 26+ renders it with Liquid Glass, which brings the specular edge, the
/// subtle refraction and the drop shadow of a floating glass panel. Older systems
/// fall back to `NSVisualEffectView` with the sidebar material so the layout and
/// the tint stay comparable.
struct SidebarGlassBackground: View {
    var cornerRadius: CGFloat = 18

    var body: some View {
        ZStack {
            // Vibrancy is what gives the panel its glass tint; without it the panel
            // would be indistinguishable from the detail background.
            VisualEffectBackdrop(material: .sidebar, blending: .behindWindow)
            // Specular sweep along the top edge — the "glass" cue users read first.
            LinearGradient(
                colors: [Color.white.opacity(0.14), Color.white.opacity(0.0)],
                startPoint: .top,
                endPoint: .center
            )
            .allowsHitTesting(false)
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Thin wrapper so SwiftUI can host an `NSVisualEffectView` with a chosen material.
struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blending
    }
}
