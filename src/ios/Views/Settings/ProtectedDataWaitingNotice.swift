import SwiftUI

/// [FIX-261019-19] Shown where a settings list would otherwise look empty
/// because its data could not be read yet: after a restart, before the
/// device has been unlocked. Nothing is lost; the list fills in by itself.
struct ProtectedDataWaitingNotice: View {
    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Waiting for the device to be unlocked")
                        .font(.subheadline.weight(.semibold))
                    Text("This data is protected until the first unlock after a restart. It will appear here by itself; nothing has been lost.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
