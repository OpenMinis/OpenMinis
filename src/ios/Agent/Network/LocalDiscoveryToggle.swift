import SwiftUI

/// [FEAT-261019-10] Settings › Network: whether `minis-bonjour` may find,
/// publish and reach Bonjour services. A row of its own in Settings, not a
/// page: it is one switch, and it does not depend on Network Routing.
struct LocalDiscoveryToggle: View {
    @ObservedObject private var hub = NetworkHub.shared

    var body: some View {
        Toggle(isOn: Binding(
            get: { hub.settings.bonjourEnabled },
            set: { on in hub.update { $0.bonjourEnabled = on } })) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Discovery")
                    Text("Lets programs in the shell find and reach Bonjour devices nearby (minis-bonjour). Off: they cannot browse, publish or connect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                NetworkIcon(symbol: "dot.radiowaves.left.and.right", color: .cyan)
            }
        }
    }
}

/// The 21pt white-on-colour circle the rest of Settings uses (`settingsRow` in
/// SettingsSheet, `settingsIcon` in CloudSyncSettingsView), so these pages
/// look like the Settings rows that open them.
struct NetworkIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 9))
            .foregroundStyle(.white)
            .frame(width: 21, height: 21)
            .background(color, in: Circle())
    }
}
