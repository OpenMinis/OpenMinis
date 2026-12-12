//
//  MountedFoldersSettingsView.swift
//  MinisApp
//
//  Settings screen for managing user-mounted external folders. Lets the user
//  pick a folder from iOS Files (e.g. an Obsidian vault in iCloud Drive),
//  give it a custom name, and mount it at /var/minis/mounts/<name>.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let mountUILogger = AppLogger(category: "MountedFoldersUI")

/// Wrapper so we can drive the Add-Mount sheet via `.sheet(item:)`, which
/// guarantees the URL is present when the sheet is constructed. Using two
/// stacked `.sheet(isPresented:)` modifiers races on first pick: the
/// AddMountSheet is built before `pendingPickedURL` has propagated, so its
/// "Source path" section renders empty until the next attempt.
private struct PendingMount: Identifiable {
    let id = UUID()
    let url: URL
    var name: String
    var allowWrite: Bool
}

struct MountedFoldersSettingsView: View {
    @StateObject private var model = MountedFoldersViewModel()
    @State private var showingPicker = false
    @State private var pendingMount: PendingMount?
    @State private var errorText: String?
    /// [T-netmount-p2] Network disks, listed after the local folders.
    @ObservedObject private var network = NetworkMountStore.shared
    @State private var showingNetworkEditor = false
    @State private var networkStates: [String: String] = [:]
    /// [FIX-261024-07] The mount whose folder is being re-selected.
    @State private var reauthorizing: MountedFolderEntry?

    var body: some View {
        List {
            Section {
                InfoBanner()
            }

            // [FIX-261019-19] Not "no mounts": the lists were not readable yet.
            if model.waitingForProtectedData || network.waitingForProtectedData {
                ProtectedDataWaitingNotice()
            } else if model.entries.isEmpty && network.entries.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.plus")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("No mounted folders")
                            .font(.headline)
                        Text("Tap + to pick a folder from Files (e.g. an Obsidian vault in iCloud Drive).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else if !model.entries.isEmpty {
                if !model.entriesNeedingReauthorization.isEmpty {
                    ReauthorizationBanner(count: model.entriesNeedingReauthorization.count)
                }
                Section {
                    ForEach(model.entries) { entry in
                        if model.state(for: entry.id).needsReauthorization {
                            reauthorizationRow(entry)
                        } else {
                            mountRow(entry)
                        }
                    }
                } header: {
                    HStack {
                        Text("Mounted Folders")
                        Spacer()
                        Text("\(model.entries.count) / \(MountedFoldersManager.maxMountCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(model.isAtCapacity ? .orange : .secondary)
                    }
                } footer: {
                    if model.isAtCapacity {
                        Text("Mount limit reached. Remove an existing mount before adding a new one.")
                            .foregroundStyle(.orange)
                    }
                }
            }
            if !network.entries.isEmpty {
                networkSection
            }
        }
        .navigationTitle("Mount External Folders")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: MountedFoldersManager.entriesReloaded)) { _ in
            model.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: MountedFoldersManager.reauthorizationChanged)) { _ in
            model.refresh()
        }
        .onAppear {
            model.refresh()
            // [T-mount-retry] GH #452: the user came to look at their mounts -
            // give any that failed to activate another (rate-limited) try.
            MountedFoldersManager.shared.retryFailedMounts(reason: "settings")
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                // [T-netmount-p2] Two kinds of mount, each with its own limit.
                Menu {
                    Button {
                        showingPicker = true
                    } label: {
                        Label(AppLocalized("Folder From Files"), systemImage: "folder.badge.plus")
                    }
                    .disabled(model.isAtCapacity || model.waitingForProtectedData || network.waitingForProtectedData)
                    Button {
                        showingNetworkEditor = true
                    } label: {
                        Label(AppLocalized("Network Disk"), systemImage: "network")
                    }
                    .disabled(network.entries.count >= NetworkMountStore.maxCount
                              || model.waitingForProtectedData || network.waitingForProtectedData)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text(AppLocalized("Add Mount")))
            }
        }
        .sheet(isPresented: $showingNetworkEditor) {
            NavigationStack {
                NetworkMountEditorView(existing: nil)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLocalized("Cancel")) { showingNetworkEditor = false }
                        }
                    }
            }
        }
        .task { await refreshNetworkStates() }
        .sheet(isPresented: $showingPicker) {
            FolderPicker { url in
                // `UIDocumentPickerViewController` fires its `didPickDocumentsAt`
                // delegate *after* SwiftUI has already started dismissing the
                // sheet, but we still need to wait until the dismissal fully
                // finishes before presenting a second sheet — iOS refuses to
                // stack two sheets, so assigning `pendingMount` synchronously
                // here silently drops the presentation on first try.
                // Hopping to the next run loop tick lets the picker sheet
                // finish leaving the hierarchy first.
                mountUILogger.info("FolderPicker onPick url=\(url.path)")
                DispatchQueue.main.async {
                    let pm = PendingMount(
                        url: url,
                        name: Self.defaultMountName(for: url),
                        allowWrite: true
                    )
                    mountUILogger.info("async assign pendingMount id=\(pm.id.uuidString) url=\(url.path)")
                    pendingMount = pm
                }
            }
        }
        .sheet(item: $pendingMount) { pending in
            // IMPORTANT: read from the `pending` closure parameter, not from
            // `pendingMount?.url` — the Optional state binding can be
            // momentarily nil while SwiftUI re-routes the sheet, which blanks
            // out the Source Path field.
            AddMountSheet(
                sourceURL: pending.url,
                name: Binding(
                    get: { pendingMount?.name ?? pending.name },
                    set: { pendingMount?.name = $0 }
                ),
                allowWrite: Binding(
                    get: { pendingMount?.allowWrite ?? pending.allowWrite },
                    set: { pendingMount?.allowWrite = $0 }
                ),
                onCancel: {
                    pendingMount = nil
                },
                onConfirm: {
                    let current = pendingMount ?? pending
                    do {
                        _ = try model.add(
                            pickedURL: current.url,
                            customName: current.name,
                            userAllowWrite: current.allowWrite
                        )
                    } catch {
                        errorText = error.localizedDescription
                    }
                    pendingMount = nil
                }
            )
        }
        // [FIX-261024-07] Re-select the folder of a mount whose bookmark died.
        .sheet(item: $reauthorizing) { target in
            FolderPicker { url in
                mountUILogger.info("FolderPicker reauthorize '\(target.name)' url=\(url.path)")
                // Same deferral as the add flow: let the picker finish leaving
                // before an error alert may need to be presented.
                DispatchQueue.main.async {
                    reauthorizing = nil
                    do {
                        try model.reauthorize(id: target.id, pickedURL: url)
                    } catch {
                        errorText = error.localizedDescription
                    }
                }
            }
        }
        .alert(AppLocalized("Error"),
               isPresented: Binding(get: { errorText != nil },
                                    set: { if !$0 { errorText = nil } })) {
            Button(AppLocalized("OK"), role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private func mountRow(_ entry: MountedFolderEntry) -> some View {
        NavigationLink {
            MountDetailView(
                context: detailContext(for: entry),
                onDismiss: { model.refresh() }
            )
        } label: {
            MountedFolderRow(
                entry: entry,
                state: model.state(for: entry.id),
                sourceURL: model.resolvedURL(for: entry.id)
            )
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                model.remove(id: entry.id)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    /// [FIX-261024-07] A mount whose bookmark no longer resolves: no detail
    /// page to open (there is nothing to browse), just the way back in.
    private func reauthorizationRow(_ entry: MountedFolderEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MountedFolderRow(
                entry: entry,
                state: model.state(for: entry.id),
                sourceURL: nil
            )
            Button {
                reauthorizing = entry
            } label: {
                Label(AppLocalized("Re-select Folder"), systemImage: "folder.badge.questionmark")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderless)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                model.remove(id: entry.id)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    /// Build the MountDetailView context for an external-mount entry.
    // MARK: - Network disks [T-netmount-p2]

    private var networkSection: some View {
        Section {
            ForEach(network.entries) { entry in
                NavigationLink {
                    NetworkMountEditorView(existing: entry)
                } label: {
                    NetworkMountRow(entry: entry, state: networkStates[entry.id])
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        network.remove(id: entry.id)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
        } header: {
            HStack {
                Text(AppLocalized("Network Disks"))
                Spacer()
                Text("\(network.entries.count) / \(NetworkMountStore.maxCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(network.entries.count >= NetworkMountStore.maxCount ? .orange : .secondary)
            }
        } footer: {
            Text(AppLocalized("Read-only. Connected on first use; nothing is downloaded until a file is opened."))
        }
    }

    /// States come from the Go mount objects' snapshots: no network access.
    @MainActor
    private func refreshNetworkStates() async {
        while !Task.isCancelled {
            let list = network.entries
            let states = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: list.compactMap { e in NetworkMountIO.status(e).map { (e.id, $0.state) } })
            }.value
            networkStates = states
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    private func detailContext(for entry: MountedFolderEntry) -> MountDetailContext {
        // Host URL for Browse Files goes through the fakefs symlink so the
        // breadcrumb shows /var/minis/mounts/<name>.
        let mountPath = RootfsManager.shared.dataPath
            .appendingPathComponent("var/minis/mounts", isDirectory: true)
            .appendingPathComponent(entry.name)
        return MountDetailContext(
            kind: .external,
            linuxPath: "/var/minis/mounts/\(entry.name)",
            sourceDisplayName: entry.sourceDisplayName,
            hostURL: mountPath,
            iconName: "externaldrive.fill",
            iconColor: .orange,
            subtitle: nil,
            initialName: entry.name,
            canRename: true,
            externalMountId: entry.id,
            isOSWritable: entry.isWritable,
            initialUserAllowWrite: entry.userAllowWrite,
            sharedFolderName: nil,
            initialVisibleInFiles: true,
            isReadOnlyFromFiles: false
        )
    }

    /// Trivial / meaningless segments often appearing at the end of an iCloud
    /// container identifier's reverse-DNS bundle ID (e.g. `iCloud~com~nssurge~inc`
    /// where "inc" is just the company suffix). We skip these when picking a
    /// friendly default mount name.
    private static let trivialSuffixes: Set<String> = [
        "inc", "ltd", "llc", "app", "co", "corp", "gmbh"
    ]

    /// Default mount name suggestion.
    ///
    /// When the user picks an iCloud Drive app folder, `url.lastPathComponent`
    /// is often literally "Documents" because Apple's ubiquity container
    /// structure is:
    ///     .../Mobile Documents/iCloud~<team>~<bundle-parts>/Documents/
    ///
    /// Using "Documents" as the mount name gives no hint about which app the
    /// folder belongs to. We detect that case and instead derive the name
    /// from the parent container, picking the most meaningful segment of the
    /// reverse-DNS bundle ID (e.g. `iCloud~com~nssurge~inc` → `nssurge`, not
    /// `inc`).
    private static func defaultMountName(for url: URL) -> String {
        let lastName = url.lastPathComponent
        let candidate: String
        if lastName == "Documents" {
            // Walk up: parent is the ubiquity container directory.
            let parent = url.deletingLastPathComponent()
            let parentName = parent.lastPathComponent
            if parentName.hasPrefix("iCloud~") {
                // Format: "iCloud~<team>~<bundle-component-1>~<bundle-component-2>..."
                // Drop the "iCloud" prefix and the TLD-like team segment
                // (index 1, usually "com" / "net" / "org" / "io" / "md").
                let parts = parentName.split(separator: "~").map(String.init)
                let remaining = Array(parts.dropFirst(2)) // drop "iCloud" + team
                // Prefer the last segment that isn't a trivial corporate suffix.
                let best = remaining.reversed().first { segment in
                    !Self.trivialSuffixes.contains(segment.lowercased())
                } ?? remaining.last ?? parts.last ?? lastName
                candidate = best
            } else if !parentName.isEmpty {
                // Not an iCloud container but still called Documents —
                // fall back to the parent name for disambiguation.
                candidate = parentName
            } else {
                candidate = lastName
            }
        } else {
            candidate = lastName
        }

        let cleaned = candidate
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
        return cleaned.isEmpty ? "mount" : cleaned
    }
}

// MARK: - Banner

private struct InfoBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Mount external folders", systemImage: "info.circle")
                .font(.subheadline.weight(.semibold))
            Text("Picked folders are bind-mounted at /var/minis/mounts/<name>. You can browse them in Browse Files and read/write them directly from the iSH shell, just like /var/minis/shared. Up to 10 folders can be mounted at a time.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// [FIX-261024-07] Why some mounts stopped working and what to do about it.
private struct ReauthorizationBanner: View {
    let count: Int

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text(count == 1
                         ? AppLocalized("A folder needs to be selected again")
                         : String(format: AppLocalized("%lld folders need to be selected again"), count))
                        .font(.subheadline.weight(.semibold))
                    Text("Access to a folder does not carry over to a new device or a restored backup. Tap Re-select Folder and pick the same folder again; its mount name and settings are kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// [FIX-261024-07] Red dot for the settings entry points while any mounted
/// folder needs re-authorization. Silent otherwise; updates live.
struct MountReauthorizationDot: View {
    @State private var visible = false

    var body: some View {
        Circle()
            .fill(.red)
            .frame(width: 8, height: 8)
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
            .onAppear { update() }
            .onReceive(NotificationCenter.default.publisher(for: MountedFoldersManager.reauthorizationChanged)) { _ in
                update()
            }
    }

    private func update() {
        visible = !MountedFoldersManager.shared.entriesNeedingReauthorization.isEmpty
    }
}

// MARK: - Row

private struct MountedFolderRow: View {
    let entry: MountedFolderEntry
    let state: MountActivationState
    let sourceURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.blue)
                Text(entry.name)
                    .font(.body.weight(.medium))
                accessBadge
                Spacer()
            }
            if state.needsReauthorization {
                Label(AppLocalized("Needs re-authorization"), systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }
            Text("/var/minis/mounts/\(entry.name)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: "← \(sourceURL?.path ?? entry.sourceDisplayName)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }

    /// Small pill reflecting the effective write state of this mount:
    /// - "R/W": the OS allows writes AND the user allowed writes
    /// - "Locked": the OS allows writes but the user set Allow Writes = off
    /// - "Read-only": the OS itself does not allow writes (user choice n/a)
    @ViewBuilder
    private var accessBadge: some View {
        if !entry.isWritable {
            badgePill(text: AppLocalized("Read-only"), color: .orange)
        } else if !entry.userAllowWrite {
            badgePill(text: AppLocalized("Locked"), color: .purple)
        } else {
            badgePill(text: AppLocalized("R/W"), color: .green)
        }
    }

    private func badgePill(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule().strokeBorder(color.opacity(0.5), lineWidth: 1)
            )
    }
}

// MARK: - Add mount sheet

private struct AddMountSheet: View {
    let sourceURL: URL?
    @Binding var name: String
    @Binding var allowWrite: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                if let url = sourceURL {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Source path")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(url.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    } footer: {
                        Text("The path above is how iOS exposes the folder you picked. Use it to confirm which app this data belongs to.")
                            .font(.caption2)
                    }
                }

                Section(header: Text("Mount name")) {
                    TextField("name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("This will be the folder name under /var/minis/mounts/")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle(isOn: $allowWrite) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow writes")
                            Text(allowWrite
                                ? AppLocalized("AI, shell, and Files browser can modify files in this mount.")
                                : AppLocalized("This mount will be exposed as read-only. Useful for reference vaults you don't want the AI to touch."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Permissions")
                } footer: {
                    Text("You can change the write permission later from the mount details page.")
                        .font(.caption)
                }
            }
            .navigationTitle("New Mount")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Mount"), action: onConfirm)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

// MARK: - Folder picker

private struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}

// MARK: - ViewModel

@MainActor
final class MountedFoldersViewModel: ObservableObject {
    @Published private(set) var entries: [MountedFolderEntry] = []
    @Published private(set) var states: [UUID: MountActivationState] = [:]
    @Published private(set) var waitingForProtectedData = false

    var isAtCapacity: Bool {
        entries.count >= MountedFoldersManager.maxMountCount
    }

    init() {
        refresh()
    }

    func refresh() {
        entries = MountedFoldersManager.shared.entries
        states = MountedFoldersManager.shared.activationStates
        waitingForProtectedData = MountedFoldersManager.shared.waitingForProtectedData
    }

    func state(for id: UUID) -> MountActivationState {
        states[id] ?? .failed("")
    }

    var entriesNeedingReauthorization: [MountedFolderEntry] {
        entries.filter { states[$0.id]?.needsReauthorization == true }
    }

    /// [FIX-261024-07] Point an existing mount at a newly picked folder.
    func reauthorize(id: UUID, pickedURL: URL) throws {
        let started = pickedURL.startAccessingSecurityScopedResource()
        defer { if started { pickedURL.stopAccessingSecurityScopedResource() } }
        try MountedFoldersManager.shared.reauthorize(id: id, pickedURL: pickedURL)
        refresh()
    }

    /// Resolved host URL for a mount, if currently active. Exposed to row views
    /// so they can display the underlying iOS filesystem path.
    func resolvedURL(for id: UUID) -> URL? {
        MountedFoldersManager.shared.resolvedURL(for: id)
    }

    @discardableResult
    func add(pickedURL: URL, customName: String, userAllowWrite: Bool) throws -> MountedFolderEntry {
        // The document picker gives a URL with scope active; start it once more
        // defensively so MountedFoldersManager's bookmarkData call inside succeeds.
        let started = pickedURL.startAccessingSecurityScopedResource()
        defer { if started { pickedURL.stopAccessingSecurityScopedResource() } }
        let entry = try MountedFoldersManager.shared.add(
            pickedURL: pickedURL,
            customName: customName,
            userAllowWrite: userAllowWrite
        )
        refresh()
        return entry
    }

    func remove(id: UUID) {
        MountedFoldersManager.shared.remove(id: id)
        refresh()
    }

    func rename(id: UUID, to newName: String) throws {
        try MountedFoldersManager.shared.rename(id: id, to: newName)
        refresh()
    }

    func setUserAllowWrite(id: UUID, to allow: Bool) {
        MountedFoldersManager.shared.setUserAllowWrite(id: id, to: allow)
        refresh()
    }
}
