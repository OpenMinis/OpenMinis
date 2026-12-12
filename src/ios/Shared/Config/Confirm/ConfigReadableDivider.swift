import SwiftUI

/// [T-config-readable] Hairline between a change's raw values (path, old →
/// new) and its readable sentence. System separator color: legible in light
/// and dark mode without competing with the row separators between items.
struct ConfigReadableDivider: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(Color.platformSeparator)
            .frame(height: 1 / displayScale)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
    }
}
