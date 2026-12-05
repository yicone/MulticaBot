import SwiftUI
import MulticaCore

/// Tracks whether a view intersects its enclosing vertical `ScrollView` viewport.
///
/// Only installs a geometry observer while `isEnabled` is true (e.g. a running pill or
/// actively streaming bubble), so completed historical rows in `ConversationView`'s plain
/// `VStack` incur zero geometry-tracking overhead.
private struct ScrollViewportVisibilityModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var isVisible: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.onGeometryChange(for: Bool.self) { proxy in
                let space = NamedCoordinateSpace.scrollView(axis: .vertical)
                guard let viewport = proxy.bounds(of: space) else {
                    // Not inside a ScrollView (e.g. preview or standalone card): treat as visible.
                    return true
                }
                let frame = proxy.frame(in: space)
                return ViewportVisibility.isVisible(
                    itemMinY: frame.minY,
                    itemMaxY: frame.maxY,
                    viewportMinY: viewport.minY,
                    viewportMaxY: viewport.maxY
                )
            } action: { visible in
                if isVisible != visible {
                    isVisible = visible
                }
            }
        } else {
            content
        }
    }
}

extension View {
    func trackScrollViewportVisibility(when isEnabled: Bool, isVisible: Binding<Bool>) -> some View {
        modifier(ScrollViewportVisibilityModifier(isEnabled: isEnabled, isVisible: isVisible))
    }
}
