//
//  NetworkMountEditorView.swift
//  Minis - network mounts (Settings › Mounted Folders)
//
//  Add or edit a network disk: server type and connection fields (the same
//  catalog backup servers use), the folder to show, Test Connection, and
//  trusting a self-signed certificate by its fingerprint (design §10, Q8).
//  In edit mode it also shows the mount's live state and its cache.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private let logger = AppLogger(category: "NetworkMountUI")

struct NetworkMountEditorView: View {
    /// nil = add a new network disk.
    let existing: NetworkMountEntry?
    var onDone: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    @State private var backend: RcloneBackendCatalog.Backend?
    @State private var values: [String: String] = [:]
    @State private var name = ""
    @State private var remotePath = ""
    @State private var trustedCert: String?

    @State private var isTesting = false
    @State private var testResult: NetworkMountIO.TestResult?
    /// The config the last test ran with; a change to any field invalidates it.
    @State private var testedConfig: String?
    @State private var errorText: String?
    @State private var confirmSaveUntested = false
    @State private var confirmDelete = false

    @State private var status: NetworkMountIO.Status?
    @State private var cacheBytes: Int64 = 0

    private var isEditing: Bool { existing != nil }

    static let types = RcloneBackendCatalog.all.filter { NetworkMountStore.supportedTypes.contains($0.type) }

    var body: some View {
        Form {
            if !isEditing {
                typeSection
                copySection
            }
            if let b = backend {
                nameSection
                connectionSection(b)
                folderSection(b)
                testSection
                if let r = testResult, r.cert != nil {
                    certificateSection(r)
                }
            }
            if isEditing {
                statusSection
                Section {
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Text(AppLocalized("Remove Network Disk"))
                    }
                }
            }
            if let errorText {
                Section {
                    Text(errorText).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(isEditing ? (existing?.name ?? "") : AppLocalized("Add Network Disk"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(AppLocalized("Save")) { attemptSave() }
                    .disabled(!canSave || isTesting)
            }
        }
        .alert(AppLocalized("Couldn't Connect"), isPresented: $confirmSaveUntested) {
            Button(AppLocalized("Save Anyway")) { save() }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("The server didn't answer the test. You can save the disk anyway; it shows as offline until the server can be reached."))
        }
        .alert(AppLocalized("Remove Network Disk"), isPresented: $confirmDelete) {
            Button(AppLocalized("Remove"), role: .destructive) {
                if let e = existing { NetworkMountStore.shared.remove(id: e.id) }
                onDone()
                dismiss()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("The disk is unmounted and its saved login and cache are deleted. Files on the server are not touched."))
        }
        .onAppear(perform: loadExisting)
    }

    // MARK: - Sections

    private var typeSection: some View {
        Section {
            ForEach(Self.types) { b in
                Button {
                    selectBackend(b)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: b.icon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(backend?.type == b.type ? Color.blue : Color.gray, in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLocalized(String.LocalizationValue(b.title))).foregroundStyle(.primary)
                            Text(AppLocalized(String.LocalizationValue(b.subtitle)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if backend?.type == b.type {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
            }
        } header: {
            Text(AppLocalized("Server Type"))
        }
    }

    /// Q5: start from a backup server's settings. Everything is copied —
    /// including a copy of its password — and the two stay independent.
    @ViewBuilder
    private var copySection: some View {
        let remotes = RcloneRemoteStore.remotes.filter { NetworkMountStore.supportedTypes.contains($0.backend) }
        if !remotes.isEmpty {
            Section {
                ForEach(remotes) { r in
                    Button {
                        copy(from: r)
                    } label: {
                        HStack {
                            Text(r.name).foregroundStyle(.primary)
                            Spacer()
                            Text(r.backend.uppercased()).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text(AppLocalized("Copy From a Backup Server"))
            } footer: {
                Text(AppLocalized("Copies the address and login. The network disk and the backup server are kept separately from then on."))
            }
        }
    }

    private var nameSection: some View {
        Section {
            TextField(AppLocalized("Name"), text: $name)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .disabled(isEditing)
                .foregroundStyle(isEditing ? .secondary : .primary)
        } header: {
            Text(AppLocalized("Name"))
        } footer: {
            Text(String(format: AppLocalized("Appears in the terminal and to the assistant as %@. Letters, numbers, - and _."),
                        "/var/minis/mounts/\(name.isEmpty ? "…" : name)"))
        }
    }

    private func connectionSection(_ b: RcloneBackendCatalog.Backend) -> some View {
        Section {
            ForEach(b.fields) { f in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(AppLocalized(String.LocalizationValue(f.label)))
                            .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        if f.isOptional {
                            Text(AppLocalized("Optional")).font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    if f.isSecret {
                        SecureField(isEditing ? AppLocalized("Unchanged") : (f.placeholder.isEmpty ? AppLocalized(String.LocalizationValue(f.label)) : f.placeholder),
                                    text: binding(f.key))
                            .textContentType(.password)
                    } else {
                        TextField(f.placeholder.isEmpty ? AppLocalized(String.LocalizationValue(f.label)) : f.placeholder,
                                  text: binding(f.key))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(keyboardType(f.keyboard))
                    }
                    if !f.hint.isEmpty {
                        Text(f.hint).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(AppLocalized("Connection"))
        } footer: {
            Text(AppLocalized("The password is stored in the iOS Keychain on this device only. The assistant never sees it."))
        }
    }

    private func folderSection(_ b: RcloneBackendCatalog.Backend) -> some View {
        Section {
            TextField(folderPlaceholder(b.type), text: $remotePath)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } header: {
            Text(AppLocalized("Folder on the Server"))
        } footer: {
            Text(folderHint(b.type))
        }
    }

    private var testSection: some View {
        Section {
            Button {
                Task { await runTest() }
            } label: {
                HStack {
                    Text(AppLocalized("Test Connection"))
                    Spacer()
                    if isTesting { ProgressView() }
                }
            }
            .disabled(!requiredFieldsFilled || isTesting)
            if let r = testResult, currentConfigTested {
                if r.ok {
                    Label(String(format: AppLocalized("Connected. %d items at the top level."), r.entries ?? 0),
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.footnote)
                } else if r.cert == nil {
                    Label(Self.describe(r), systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red).font(.footnote)
                }
            }
        } footer: {
            Text(AppLocalized("Network disks are read-only. The first test may ask for permission to find devices on your local network."))
        }
    }

    private func certificateSection(_ r: NetworkMountIO.TestResult) -> some View {
        Section {
            if let cert = r.cert {
                VStack(alignment: .leading, spacing: 6) {
                    Text(r.certChanged == true
                         ? AppLocalized("The server's certificate has changed. If you didn't replace it, someone may be intercepting the connection.")
                         : AppLocalized("The server uses a certificate your device doesn't trust (often a NAS's own certificate). Trust it only if this fingerprint matches the one your server shows."))
                        .font(.footnote)
                    if r.certChanged == true, let old = trustedCert {
                        fingerprintRow(AppLocalized("Previously trusted"), old)
                    }
                    fingerprintRow(AppLocalized("SHA-256 fingerprint"), cert.sha256)
                    if !cert.subject.isEmpty {
                        Text(cert.subject).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Button(AppLocalized("Trust This Certificate")) {
                    trustedCert = cert.sha256
                    logger.info("[NetworkMountUI] certificate trusted by fingerprint \(cert.sha256.prefix(12))…")
                    Task { await runTest() }
                }
            }
        } header: {
            Text(AppLocalized("Certificate"))
        }
    }

    private func fingerprintRow(_ title: String, _ fp: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(Self.groupedFingerprint(fp))
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        Section {
            HStack {
                Text(AppLocalized("Status"))
                Spacer()
                NetworkMountStateBadge(state: status?.state)
            }
            if let st = status, !st.lastError.isEmpty, st.state != "online" {
                Text(st.lastError).font(.caption).foregroundStyle(.secondary)
            }
            if let st = status, st.state == "offline", st.retryAt > 0 {
                HStack {
                    Text(AppLocalized("Next Retry"))
                    Spacer()
                    Text(Date(timeIntervalSince1970: TimeInterval(st.retryAt)), style: .relative)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(AppLocalized("Cache"))
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)).foregroundStyle(.secondary)
            }
            Button(AppLocalized("Clear Cache")) { clearCache() }
                .disabled(cacheBytes == 0)
        } header: {
            Text(AppLocalized("Status"))
        } footer: {
            Text(AppLocalized("Files you open are cached on this device so they open faster next time. iOS may clear the cache when storage runs low."))
        }
        .task { await refreshStatusLoop() }
    }

    // MARK: - Logic

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }

    private func selectBackend(_ b: RcloneBackendCatalog.Backend) {
        guard backend?.type != b.type else { return }
        backend = b
        values = [:]
        trustedCert = nil
        testResult = nil
        if name.isEmpty || Self.types.contains(where: { $0.type == name }) { name = defaultName(b.type) }
    }

    private func copy(from r: RcloneRemoteStore.Remote) {
        guard let b = RcloneBackendCatalog.backend(for: r.backend) else { return }
        backend = b
        values = r.params
        if let secret = RcloneRemoteStore.secretForCopy(remoteName: r.name), let key = RcloneBackendCatalog.secretField(for: r.backend) {
            values[key] = secret
        }
        remotePath = r.path
        name = defaultName(r.name)
        trustedCert = nil
        testResult = nil
        logger.info("[NetworkMountUI] copied settings from backup server \(r.name) (\(r.backend))")
    }

    private func defaultName(_ base: String) -> String {
        let clean = base.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let root = clean.isEmpty ? "nas" : clean
        var candidate = root
        var n = 1
        while !NetworkMountStore.shared.isNameAvailable(candidate) {
            n += 1
            candidate = "\(root)\(n)"
        }
        return candidate
    }

    private func loadExisting() {
        guard let e = existing, backend == nil else { return }
        backend = RcloneBackendCatalog.backend(for: e.remoteType)
        values = e.remoteParams
        name = e.name
        remotePath = e.remotePath
        trustedCert = e.trustedCertSHA256
    }

    private var requiredFieldsFilled: Bool {
        guard let b = backend else { return false }
        return b.fields.allSatisfy { f in
            f.isOptional || (f.isSecret && isEditing) || !(values[f.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private var canSave: Bool {
        guard requiredFieldsFilled else { return false }
        if isEditing { return true }
        let n = name.trimmingCharacters(in: .whitespaces)
        return MountedFolderEntry.isValidMountName(n) && NetworkMountStore.shared.isNameAvailable(n)
    }

    /// The secret typed in the form; nil in edit mode when left blank (keep).
    private var typedSecret: String? {
        guard let key = backend.flatMap({ RcloneBackendCatalog.secretField(for: $0.type) }) else { return nil }
        let v = values[key] ?? ""
        return (isEditing && v.isEmpty) ? nil : v
    }

    private var publicValues: [String: String] {
        var v = values
        if let key = backend.flatMap({ RcloneBackendCatalog.secretField(for: $0.type) }) { v.removeValue(forKey: key) }
        return v.mapValues { $0.trimmingCharacters(in: .whitespaces) }
    }

    private var normalizedRemotePath: String {
        NetworkMountEditorView.normalizedRemotePath(remotePath, type: backend?.type ?? "")
    }

    static func normalizedRemotePath(_ raw: String, type: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if RcloneBackendCatalog.usesAbsolutePaths(type) {
            if t == "/" { return "/" }
            return t.hasSuffix("/") ? String(t.dropLast()) : t
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Config for a test; the secret is the typed one or, when editing and
    /// left blank, the stored one.
    private func testConfigJSON() -> String {
        let secret = typedSecret ?? existing.flatMap { NetworkMountStore.loadSecret(account: $0.keychainAccount) }
        return NetworkMountStore.configJSON(id: "test-\(UUID().uuidString)", name: name.isEmpty ? "test" : name,
                                            type: backend?.type ?? "", params: publicValues, secret: secret,
                                            remotePath: normalizedRemotePath, trustedCertSHA256: trustedCert,
                                            cacheLimitMB: 16)
    }

    /// Identity of the current form values, to tell whether the last test
    /// still applies (the test config embeds a fresh id, so compare this).
    private var formSignature: String {
        "\(backend?.type ?? "")|\(publicValues.sorted { $0.key < $1.key })|\(typedSecret ?? "<kept>")|\(normalizedRemotePath)|\(trustedCert ?? "")"
    }

    private var currentConfigTested: Bool { testedConfig == formSignature }

    @MainActor
    private func runTest() async {
        guard !isTesting else { return }
        isTesting = true
        errorText = nil
        let json = testConfigJSON()
        let signature = formSignature
        let result = await Task.detached(priority: .userInitiated) { NetworkMountIO.test(configJSON: json) }.value
        testResult = result
        testedConfig = signature
        isTesting = false
        logger.info("[NetworkMountUI] test \(backend?.type ?? "?") ok=\(result.ok) cause=\(result.cause ?? "-") cert=\(result.cert != nil)")
    }

    private func attemptSave() {
        if let r = testResult, currentConfigTested, r.ok {
            save()
            return
        }
        Task {
            await runTest()
            if testResult?.ok == true { save() } else { confirmSaveUntested = true }
        }
    }

    private func save() {
        guard let b = backend else { return }
        do {
            if let e = existing {
                try NetworkMountStore.shared.update(id: e.id, params: publicValues, secret: typedSecret,
                                                    remotePath: normalizedRemotePath, trustedCertSHA256: trustedCert)
            } else {
                try NetworkMountStore.shared.add(name: name, remoteType: b.type, params: publicValues,
                                                 secret: typedSecret, remotePath: normalizedRemotePath,
                                                 trustedCertSHA256: trustedCert)
            }
            onDone()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func clearCache() {
        guard let e = existing else { return }
        // Only cached copies: the next read fetches the block again.
        try? FileManager.default.removeItem(at: NetworkMountStore.cacheURL(id: e.id))
        try? FileManager.default.removeItem(at: NetworkMountStore.copiesURL(id: e.id))
        cacheBytes = 0
        logger.info("[NetworkMountUI] cache cleared for \(e.name)")
    }

    @MainActor
    private func refreshStatusLoop() async {
        guard let e = existing else { return }
        while !Task.isCancelled {
            let (st, bytes) = await Task.detached(priority: .utility) {
                (NetworkMountIO.status(e), NetworkMountEditorView.directorySize(NetworkMountStore.cacheURL(id: e.id))
                    + NetworkMountEditorView.directorySize(NetworkMountStore.copiesURL(id: e.id)))
            }.value
            status = st
            cacheBytes = bytes
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    // MARK: - Text

    static func describe(_ r: NetworkMountIO.TestResult) -> String {
        let detail = r.message ?? ""
        switch r.cause {
        case "auth": return AppLocalized("The server rejected the user name or password.")
        case "refused": return AppLocalized("The server refused the connection. Check the address and port.")
        case "connect":
            return AppLocalized("The server can't be reached. Check the address, that you're on the same network, and that Minis may access the local network (Settings › Privacy & Security › Local Network).")
        case "timeout": return AppLocalized("The server didn't answer in time.")
        case "not-found": return AppLocalized("That folder doesn't exist on the server.")
        // [T-netmount-403-per-path] Logged in, but this folder is off limits.
        case "forbidden": return AppLocalized("Could not access the selected folder.")
        default:
            return detail.isEmpty ? AppLocalized("The connection failed.") : String(format: AppLocalized("The connection failed: %@"), detail)
        }
    }

    static func groupedFingerprint(_ fp: String) -> String {
        let hex = Array(fp.uppercased())
        return stride(from: 0, to: hex.count, by: 2).map { String(hex[$0..<min($0 + 2, hex.count)]) }.joined(separator: ":")
    }

    private func folderPlaceholder(_ type: String) -> String {
        switch type {
        case "smb": return "share/folder"
        case "s3": return "bucket/folder"
        case "sftp": return "/home/me/docs"
        default: return "folder"
        }
    }

    private func folderHint(_ type: String) -> String {
        switch type {
        case "smb": return AppLocalized("Start with the share name, e.g. “share/folder”. Leave blank to show every share.")
        case "s3": return AppLocalized("Start with the bucket name, e.g. “bucket/folder”.")
        case "sftp": return AppLocalized("An absolute path starting with /, or a path relative to the user's home folder. Leave blank for the home folder.")
        default: return AppLocalized("Leave blank to show the whole server.")
        }
    }

    private func keyboardType(_ k: RcloneBackendCatalog.Field.KeyboardKind) -> UIKeyboardType {
        switch k {
        case .url: return .URL
        case .numeric: return .numberPad
        case .email: return .emailAddress
        case .default: return .default
        }
    }
}

// MARK: - Row + badge

struct NetworkMountStateBadge: View {
    let state: String?

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var label: String {
        switch state {
        case "online": return AppLocalized("Online")
        case "connecting", "half-open": return AppLocalized("Connecting")
        case "degraded": return AppLocalized("Not Responding")
        case "offline": return AppLocalized("Offline")
        case "auth-failed": return AppLocalized("Login Failed")
        case nil: return AppLocalized("Not Mounted")
        default: return AppLocalized("Ready")  // idle: not accessed yet
        }
    }

    private var color: Color {
        switch state {
        case "online": return .green
        case "degraded", "connecting", "half-open": return .orange
        case "offline", "auth-failed", nil: return .red
        default: return .secondary
        }
    }
}

struct NetworkMountRow: View {
    let entry: NetworkMountEntry
    let state: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: RcloneBackendCatalog.backend(for: entry.remoteType)?.icon ?? "network")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.blue)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.body)
                    Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(Text(AppLocalized("Read-only")))
                }
                Text(entry.displaySource).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            NetworkMountStateBadge(state: state)
        }
    }
}
