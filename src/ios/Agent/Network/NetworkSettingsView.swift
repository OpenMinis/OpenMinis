import SwiftUI
#if os(iOS)
import SafariServices
#else
import AppKit
#endif
import AuthenticationServices

/// Which part of Settings > Network a `NetworkSettingsView` shows. The Network
/// section of Settings lists them as separate rows [T-ios-network-section].
enum NetworkSettingsPage: Hashable {
    /// The master switch, Diagnose Network, the default route and "Used By".
    case routing
    case tailscale
    case proxies

    var title: LocalizedStringKey {
        switch self {
        case .routing: return "Network Routing"
        case .tailscale: return "Tailscale"
        case .proxies: return "Proxies"
        }
    }
}

/// Settings > Network: built-in Tailscale, upstream proxies, and which route
/// each part of the app uses. Runtime lives in NetworkHub.
/// [T-ios-network-section] One view showing one `page`, so the sheets, polling
/// and confirmation dialog stay in one place for all three Settings rows.
struct NetworkSettingsView: View {
    var page: NetworkSettingsPage = .routing
    /// [FIX-261019-30] Opens this proxy's editor on appear (banner / deep link).
    var initialEditProxyId: String? = nil
    @ObservedObject private var hub = NetworkHub.shared
    @ObservedObject private var alerts = NetworkAlertCenter.shared
    @ObservedObject private var providers = ProviderConfigStore.shared
    @State private var editingProxy: ProxyServer?
    @State private var openedInitialProxy = false
    @StateObject private var login = TailscaleLoginFlow()
    @State private var showAuthKey = false
    @State private var confirmClear = false
    @State private var hostnameDraft = ""
    @State private var addingProviderRoutes = false

    var body: some View {
        Form {
            #if os(macOS)
            // iOS lists Local Discovery as a row of its own in Settings; the
            // Mac's sidebar lists pages only, so it heads Network Routing.
            if page == .routing {
                Section { LocalDiscoveryToggle() }
            }
            #endif
            // Tailscale and proxies are paused while routing is off, so their
            // pages show the master switch then, to turn it back on in place.
            if page == .routing || !hub.settings.routingEnabled {
                masterSection
            }
            if hub.settings.routingEnabled {
                switch page {
                case .routing:
                    defaultRouteSection
                    scopesSection
                    providersSection
                case .tailscale:
                    tailscaleSection
                    tailscaleFailureSection
                case .proxies:
                    proxiesSection
                }
            }
            if let err = hub.lastError {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            hostnameDraft = hub.settings.hostname
            hub.startPolling()
            if !openedInitialProxy, let id = initialEditProxyId {
                openedInitialProxy = true
                editingProxy = hub.settings.proxies.first { $0.id == id }
            }
        }
        .onDisappear {
            hub.stopPolling()
            login.screenDisappeared()
        }
        .sheet(item: $editingProxy) { proxy in
            NavigationStack { ProxyEditorView(proxy: proxy) }
        }
        .sheet(isPresented: $showAuthKey) {
            NavigationStack { AuthKeyView() }
        }
        .sheet(isPresented: $addingProviderRoutes) {
            NavigationStack { AddProviderRoutesView() }
        }
        .confirmationDialog("Sign out and remove this device from Tailscale?",
                            isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Sign Out and Clear", role: .destructive) { hub.clearTailscale() }
        } message: {
            Text("The device key is deleted. Turning Tailscale on again adds this device as a new machine.")
        }
    }

    // MARK: Master switch + diagnose

    private var masterSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { hub.settings.routingEnabled },
                set: { hub.setRoutingEnabled($0) })) {
                NetworkRowLabel("Network Routing", symbol: "network", color: .indigo)
            }
            NavigationLink {
                NetworkDiagnoseView()
            } label: {
                NetworkRowLabel("Diagnose Network", symbol: "stethoscope", color: .green)
            }
        } footer: {
            Text(hub.settings.routingEnabled
                 ? "Turn off to connect everything directly, exactly as before these settings existed - at once, without restarting. Your settings are kept."
                 : "Everything connects directly. Tailscale, proxies and routes are paused; turn this on to use them again.")
        }
    }

    // MARK: Default route

    private var defaultRouteSection: some View {
        Section {
            Picker(selection: Binding(
                get: { NetworkRoute(raw: hub.settings.defaultRoute) },
                set: { r in hub.update { $0.defaultRoute = r.raw } })) {
                RouteOptions(includeFollowDefault: false, proxies: hub.settings.proxies)
            } label: {
                NetworkRowLabel("Default Route", symbol: "arrow.triangle.turn.up.right.diamond", color: .blue)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Used by every part of the app set to “Follow Default”. Addresses in your tailnet always go through Tailscale while it is on, whatever the route.")
                // [FEAT-261021-14 G5] iOS 16 has no API to route URLSession
                // or WKWebView traffic (proxyConfigurations is iOS 17+).
                if #unavailable(iOS 17.0) {
                    Text("On iOS 16, requests the app makes itself - AI models, sign-ins, downloads and the browser - always connect directly; iOS 16 cannot route them. The shell, MCP servers and backups follow these routes.")
                }
            }
        }
    }

    // MARK: Tailscale

    /// [FIX-261019-30] Opened from the "keeps failing" banner: why, and that
    /// the switch above is the way out.
    @ViewBuilder
    private var tailscaleFailureSection: some View {
        if hub.settings.tailscaleEnabled, let e = alerts.failing[.tailscale] {
            Section {
                NetworkFailureNote(event: e)
            } footer: {
                Text("Turn Tailscale off above to connect directly again, or keep it on and Minis keeps trying.")
            }
        }
    }

    private var tailscaleSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { hub.settings.tailscaleEnabled },
                set: { on in hub.update { $0.tailscaleEnabled = on } })) {
                NetworkRowLabel("Tailscale", symbol: "point.3.connected.trianglepath.dotted", color: .blue)
            }
            if hub.settings.tailscaleEnabled {
                statusRow
                if hub.tailscale.needsLogin {
                    // [FIX-261019-24] Always tappable: the flow waits for the
                    // login URL itself, so one tap opens the page.
                    Button {
                        login.start()
                    } label: {
                        HStack {
                            NetworkRowLabel("Log In with Browser", symbol: "safari", color: .blue)
                            Spacer()
                            if login.phase != .idle { ProgressView() }
                        }
                    }
                    .disabled(login.phase != .idle)
                    if let failure = login.failure {
                        Label(failure, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.footnote)
                        // Fallback only: the page could not be opened in the app.
                        if let link = login.fallbackLink {
                            Button {
                                Pasteboard.string = link
                            } label: {
                                NetworkRowLabel("Copy Login Link", symbol: "doc.on.doc", color: .gray)
                            }
                        }
                    }
                    Button {
                        showAuthKey = true
                    } label: {
                        NetworkRowLabel("Log In with Auth Key", symbol: "key.fill", color: .orange)
                    }
                }
                // [FEAT-261108-01] Optional self-hosted coordination server
                // (Headscale). Empty = Tailscale's own, as before.
                NavigationLink {
                    TailscaleControlServerView()
                } label: {
                    LabeledContent {
                        Text(hub.settings.controlURL.isEmpty
                             ? AppLocalized("Tailscale (Default)")
                             : (URL(string: hub.settings.controlURL)?.host ?? hub.settings.controlURL))
                            .lineLimit(1)
                    } label: {
                        NetworkRowLabel("Control Server", symbol: "server.rack", color: .teal)
                    }
                }
                HStack {
                    NetworkRowLabel("Device Name", symbol: "tag.fill", color: .gray)
                    TextField("Automatic", text: $hostnameDraft)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { hub.update { $0.hostname = hostnameDraft } }
                }
                Toggle(isOn: Binding(
                    get: { hub.settings.acceptRoutes },
                    set: { on in hub.update { $0.acceptRoutes = on } })) {
                    NetworkRowLabel("Use Subnet Routes", symbol: "arrow.triangle.merge", color: .purple)
                }
                if hub.tailscale.isLoggedIn {
                    exitNodePicker
                    // [FEAT-261021-20] How the shell behaves through an exit
                    // node (iSH stage 2: UDP and DNS). Both off by default.
                    if hub.settings.exitNodeIP != nil {
                        Toggle(isOn: Binding(
                            get: { hub.settings.exitNodeDNS },
                            set: { on in hub.update { $0.exitNodeDNS = on } })) {
                            NetworkRowLabel("Exit Node DNS", symbol: "magnifyingglass", color: .blue)
                        }
                        Toggle(isOn: Binding(
                            get: { hub.settings.exitNodeFailClosed },
                            set: { on in hub.update { $0.exitNodeFailClosed = on } })) {
                            NetworkRowLabel("Block Shell Traffic If Unreachable", symbol: "hand.raised", color: .red)
                        }
                        Text("Exit Node DNS: the shell looks names up through the exit node too. Off: it asks this device's own DNS server, which sees the names and your real network, but DNS that only works on this device (a VPN app's, a company's) keeps working. Tailnet names always resolve through Tailscale.\nBlock Shell Traffic If Unreachable: a shell connection that cannot go through Tailscale fails instead of going out directly from your real address.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    NavigationLink {
                        TailscalePeersView()
                    } label: {
                        LabeledContent {
                            Text(verbatim: "\(hub.tailscale.peers.filter(\.online).count)/\(hub.tailscale.peers.count)")
                        } label: {
                            NetworkRowLabel("Devices", symbol: "desktopcomputer", color: .indigo)
                        }
                    }
                    Button {
                        hub.logout()
                    } label: {
                        NetworkRowLabel("Sign Out", symbol: "rectangle.portrait.and.arrow.right", color: .gray)
                    }
                }
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    NetworkRowLabel("Sign Out and Clear…", symbol: "trash", color: .red)
                }
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text("Runs inside Minis, without a VPN profile: only Minis's own connections can reach your tailnet, and only while Minis is running. “Use Subnet Routes” lets addresses that other devices share (such as a home network) go through Tailscale.")
        }
    }

    private var statusRow: some View {
        let st = hub.tailscale
        let state: LocalizedStringKey
        let color: Color
        let iconColor: Color
        if hub.isApplying && !st.running {
            state = "Starting…"; color = .secondary; iconColor = .gray
        } else if st.isLoggedIn {
            state = "Connected"; color = .green; iconColor = .green
        } else if st.needsLogin {
            state = "Not Logged In"; color = .orange; iconColor = .orange
        } else if st.running {
            state = "Connecting…"; color = .secondary; iconColor = .gray
        } else {
            state = "Off"; color = .secondary; iconColor = .gray
        }
        // The details sit in the label so they line up with "Status", not
        // under the icon.
        return Label {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Status")
                    Spacer()
                    Text(state).foregroundStyle(color)
                }
                if st.isLoggedIn {
                    if !st.tailnet.isEmpty {
                        Text(st.tailnet).font(.caption).foregroundStyle(.secondary)
                    }
                    if let ip = st.ips.first(where: { !$0.contains(":") }) ?? st.ips.first {
                        Text(verbatim: ip + (st.dnsName.isEmpty ? "" : " · " + st.dnsName))
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        } icon: {
            NetworkIcon(symbol: "antenna.radiowaves.left.and.right", color: iconColor)
        }
    }

    private var exitNodePicker: some View {
        let options = hub.tailscale.peers.filter(\.exitNodeOption)
        return Picker(selection: Binding(
            get: { hub.settings.exitNodeIP ?? "" },
            set: { ip in hub.update { $0.exitNodeIP = ip.isEmpty ? nil : ip } })) {
            Text("None").tag("")
            ForEach(options) { p in
                if let ip = p.ips.first(where: { !$0.contains(":") }) {
                    Group {
                        if p.online { Text(verbatim: p.displayName) } else { Text("\(p.displayName) (offline)") }
                    }
                    .tag(ip)
                }
            }
        } label: {
            NetworkRowLabel("Exit Node", symbol: "arrow.up.right.circle", color: .orange)
        }
    }

    // MARK: Proxies

    private var proxiesSection: some View {
        Section {
            ForEach(hub.settings.proxies) { p in
                Button {
                    editingProxy = p
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: p.displayName).foregroundStyle(.primary)
                            Text(verbatim: "\(p.kind.label) · \(p.host):\(p.port)")
                                .font(.caption).foregroundStyle(.secondary)
                            if alerts.failing[.proxy(id: p.id)] != nil {
                                Label("Keeps failing", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    } icon: {
                        NetworkIcon(symbol: "arrow.triangle.branch", color: .orange)
                    }
                }
            }
            .onDelete { idx in
                for i in idx { hub.deleteProxy(hub.settings.proxies[i].id) }
            }
            Button {
                editingProxy = ProxyServer()
            } label: {
                NetworkRowLabel("Add Proxy", symbol: "plus", color: .green)
            }
        } header: {
            Text("Proxies")
        } footer: {
            Text("HTTP, HTTPS or SOCKS5 proxies. Passwords are kept in the Keychain.")
        }
    }

    // MARK: Scopes

    private var scopesSection: some View {
        Section {
            ForEach(NetworkScope.allCases) { scope in
                Picker(selection: Binding(
                    get: { hub.settings.route(for: scope) },
                    set: { r in hub.update { $0.scopes[scope.rawValue] = r.raw } })) {
                    RouteOptions(includeFollowDefault: true, proxies: hub.settings.proxies)
                } label: {
                    NetworkRowLabel(scope.title, symbol: scope.symbol, color: scope.color)
                }
            }
        } header: {
            Text("Used By")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                // [FEAT-261021-14 G2] What the Backup row covers.
                Text("Backup: WebDAV, S3, SFTP and FTP servers follow this route; SMB servers always connect directly.")
                if #unavailable(iOS 17.0) {
                    Text("The browser can use a route only on iOS 17 or later; here it always connects directly.")
                }
            }
        }
    }

    // MARK: Providers

    /// [FEAT-261020-10] Provider routes in one place. The pickers read and
    /// write the same NetworkHub.providerRoute(_:) / setProviderRoute(_:for:)
    /// as ProviderNetworkRouteSection on the provider's detail page, so the
    /// two stay in step.
    /// [FEAT-261021-12] Only providers with a route of their own are listed;
    /// with many providers a row per provider buried the rest of the page.
    /// "Add Providers" picks several at once and gives them one route.
    /// Choosing "Follow Default" in a row, or swiping it away, removes the
    /// override, so the provider leaves the list.
    @ViewBuilder
    private var providersSection: some View {
        let instances = providers.instances
        // Overrides of deleted providers stay in settings but are not shown.
        let routed = instances.filter { hub.settings.providerRoutes[$0.id] != nil }
        if !instances.isEmpty {
            Section {
                ForEach(routed) { instance in
                    Picker(selection: Binding(
                        get: { hub.providerRoute(instance.id) },
                        set: { hub.setProviderRoute($0, for: instance.id) })) {
                        RouteOptions(includeFollowDefault: true, proxies: hub.settings.proxies)
                    } label: {
                        ProviderRowLabel(instance: instance)
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { routed[$0].id }
                    hub.update { s in ids.forEach { s.providerRoutes.removeValue(forKey: $0) } }
                }
                if routed.count < instances.count {
                    Button {
                        addingProviderRoutes = true
                    } label: {
                        NetworkRowLabel("Add Providers", symbol: "plus", color: .green)
                    }
                }
            } header: {
                Text("LLM Providers")
            } footer: {
                if #unavailable(iOS 17.0) {
                    Text("Routes for model requests need iOS 17 or later; on this device they connect directly.")
                } else {
                    Text("Providers not listed here follow the Default Route, which is Direct unless you change it. A provider's route can also be set on its page in Settings > Providers.")
                }
            }
        }
    }
}

private extension NetworkScope {
    var title: LocalizedStringKey {
        switch self {
        case .shell: return "iSH Shell"
        case .browser: return "Browser"
        case .mcp: return "MCP"
        case .backup: return "Backup"
        }
    }

    /// Matches the icon of the Settings row for the same feature.
    var symbol: String {
        switch self {
        case .shell: return "terminal"
        case .browser: return "safari"
        case .mcp: return "square.stack.3d.up"
        case .backup: return "arrow.triangle.2.circlepath"
        }
    }

    var color: Color {
        switch self {
        case .shell: return .green
        case .browser: return .blue
        case .mcp: return .teal
        case .backup: return .indigo
        }
    }
}

private struct NetworkRowLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    let color: Color

    init(_ title: LocalizedStringKey, symbol: String, color: Color) {
        self.title = title
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            NetworkIcon(symbol: symbol, color: color)
        }
    }
}

/// A provider instance as Settings > Providers shows it: the label alone,
/// since most are OpenAI-compatible and the type adds nothing.
private struct ProviderRowLabel: View {
    let instance: ProviderInstance

    var body: some View {
        Label {
            Text(verbatim: instance.label)
        } icon: {
            NetworkIcon(symbol: "cpu", color: .purple)
        }
    }
}

/// [FEAT-261021-12] Gives several providers the same route in one go. Lists
/// only providers that still follow the default route; the ones already
/// routed are edited in their own rows.
private struct AddProviderRoutesView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var hub = NetworkHub.shared
    @ObservedObject private var providers = ProviderConfigStore.shared
    @State private var selected: Set<String> = []
    @State private var route: NetworkRoute = .tailscale

    private var candidates: [ProviderInstance] {
        providers.instances.filter { hub.settings.providerRoutes[$0.id] == nil }
    }

    var body: some View {
        Form {
            Section {
                Picker(selection: $route) {
                    RouteOptions(includeFollowDefault: false, proxies: hub.settings.proxies)
                } label: {
                    NetworkRowLabel("Route", symbol: "arrow.triangle.turn.up.right.diamond", color: .blue)
                }
            }
            Section {
                ForEach(candidates) { instance in
                    Button {
                        if selected.contains(instance.id) { selected.remove(instance.id) }
                        else { selected.insert(instance.id) }
                    } label: {
                        HStack {
                            ProviderRowLabel(instance: instance)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selected.contains(instance.id) {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .fontWeight(.semibold)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("LLM Providers")
            }
        }
        .navigationTitle("Add Providers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    let ids = selected, raw = route.raw
                    hub.update { s in ids.forEach { s.providerRoutes[$0] = raw } }
                    dismiss()
                }
                .disabled(selected.isEmpty)
            }
        }
    }
}

/// Picker rows for a route.
private struct RouteOptions: View {
    let includeFollowDefault: Bool
    let proxies: [ProxyServer]

    var body: some View {
        if includeFollowDefault {
            Text("Follow Default").tag(NetworkRoute.followDefault)
        }
        Text("Direct").tag(NetworkRoute.direct)
        Text("Tailscale").tag(NetworkRoute.tailscale)
        ForEach(proxies) { p in
            Text(verbatim: p.displayName).tag(NetworkRoute.proxy(p.id))
        }
    }
}

// MARK: - Proxy editor

private struct ProxyEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var hub = NetworkHub.shared
    @ObservedObject private var alerts = NetworkAlertCenter.shared
    @State var proxy: ProxyServer
    @State private var password = ""
    @State private var portText = ""
    @State private var bypassText = ""
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    private var isNew: Bool { !hub.settings.proxies.contains { $0.id == proxy.id } }
    private var valid: Bool { !proxy.host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(Int(portText) ?? 0) }

    /// Routes that send traffic through this proxy.
    private var inUse: Bool {
        let r = "proxy:\(proxy.id)"
        let s = hub.settings
        return s.defaultRoute == r || s.scopes.values.contains(r) || s.providerRoutes.values.contains(r)
    }

    var body: some View {
        Form {
            // [FIX-261019-30] Opened from the "keeps failing" banner: say why,
            // and let the user stop using it without deleting it.
            if !isNew, let e = alerts.failing[.proxy(id: proxy.id)] {
                Section {
                    NetworkFailureNote(event: e)
                    if inUse {
                        Button(role: .destructive) {
                            hub.stopUsingProxy(proxy.id)
                            dismiss()
                        } label: {
                            Text("Stop Using This Proxy")
                        }
                    }
                } footer: {
                    Text(inUse
                         ? "Everything routed through this proxy connects directly instead. The proxy stays in the list; choose it as a route again to use it."
                         : "Nothing is routed through this proxy any more.")
                }
            }
            Section {
                TextField("Name (optional)", text: $proxy.name)
                    .settingsFieldAccessibilityLabel("Name (optional)")
                Picker("Type", selection: $proxy.kind) {
                    ForEach(ProxyServer.Kind.allCases) { Text(verbatim: $0.label).tag($0) }
                }
                TextField("Server", text: $proxy.host)
                    .settingsFieldAccessibilityLabel("Server")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", text: $portText)
                    .settingsFieldAccessibilityLabel("Port")
                    .keyboardType(.numberPad)
            }
            Section("Authentication") {
                TextField("Username", text: $proxy.username)
                    .settingsFieldAccessibilityLabel("Username")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
                    // Same AutoFill opt-out as the other credential fields
                    // (CredentialFieldAutoFillGuardTests): a Username field
                    // above a SecureField reads to iOS as a login to save.
                    .textContentType(.oneTimeCode)
                    .settingsFieldAccessibilityLabel("Password")
            }
            Section {
                SettingsFormField("example.com, *.lan, 10.0.0.0/8", text: $bypassText, axis: .vertical,
                                  name: Text("Bypass"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(1...4)
            } header: {
                Text("Bypass")
            } footer: {
                Text("These hosts connect directly. Separate entries with commas or new lines; “*.example.com” also matches subdomains. Local addresses always bypass the proxy.")
            }
            Section {
                Button {
                    runTest()
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(!valid || testing)
                if let testResult {
                    Text(verbatim: testResult)
                        .font(.footnote)
                        .foregroundStyle(testOK ? .green : .red)
                }
            }
            if !isNew {
                Section {
                    Button("Delete Proxy", role: .destructive) {
                        hub.deleteProxy(proxy.id)
                        dismiss()
                    }
                }
            }
        }
        .settingsSheetForm()
        .navigationTitle(isNew ? "Add Proxy" : "Edit Proxy")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }.disabled(!valid)
            }
        }
        .onAppear {
            portText = String(proxy.port)
            bypassText = proxy.bypass.joined(separator: ", ")
            password = isNew ? "" : NetworkKeychain.password(for: proxy.id)
        }
        .onChange(of: proxy.kind) { kind in
            // Suggest the usual port when the user has not typed one.
            if ["", "1080", "8080", "443"].contains(portText) {
                portText = kind == .socks5 ? "1080" : (kind == .http ? "8080" : "443")
            }
        }
    }

    private func edited() -> ProxyServer {
        var p = proxy
        p.host = p.host.trimmingCharacters(in: .whitespacesAndNewlines)
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        p.port = Int(portText) ?? p.port
        p.bypass = bypassText
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return p
    }

    private func save() {
        hub.saveProxy(edited(), password: password)
        dismiss()
    }

    private func runTest() {
        testing = true
        testResult = nil
        let p = edited()
        let pw = password
        Task {
            do {
                let ms = try await hub.testProxy(p, password: pw)
                testOK = true
                testResult = String(format: AppLocalized("Connected in %d ms"), ms)
            } catch {
                testOK = false
                testResult = error.localizedDescription
            }
            testing = false
        }
    }
}

// MARK: - Tailscale login

/// [FIX-261019-24] Browser login for Tailscale, one tap from start to finish.
///
/// The old flow showed "Log In with Browser" as soon as the node reported
/// NeedsLogin, but disabled it until tsnet had fetched the login URL from the
/// control server, a few seconds later; the first tap usually landed in that
/// window and did nothing. Now the tap is always accepted: it shows a spinner,
/// polls the node until the URL exists, and opens the page itself.
///
/// The page opens in an ASWebAuthenticationSession (not ephemeral), which shares
/// Safari's cookies, so an identity provider the user is already signed in to
/// in Safari (Google, Apple, GitHub, Microsoft) needs no new sign-in. An
/// SFSafariViewController has shared no cookies with Safari since iOS 11 (only
/// AutoFill and passkeys). The session's callback scheme is never reached:
/// the login ends when the node reports Running, which closes the page. Not a
/// WKWebView: Google refuses embedded web views.
///
/// The login URL is a credential-bearing link and is never logged.
@MainActor
final class TailscaleLoginFlow: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case waitingForURL
        case pageOpen
    }

    @Published private(set) var phase: Phase = .idle
    /// The message for the last failed attempt, shown under the login rows.
    @Published private(set) var failure: String?

    /// How long to wait for tsnet to produce a login URL.
    static let urlTimeout: TimeInterval = 20
    /// How long an open page may wait for the user before it is closed.
    static let pageTimeout: TimeInterval = 10 * 60
    /// Never opened: the login ends on the node's state, not on a redirect.
    static let callbackScheme = "minis-tailscale-login"
    /// DEBUG builds only: "safari" opens SFSafariViewController instead, so the
    /// two presenters can be compared on a device.
    static let presenterOverrideKey = "net.ts.loginPresenterOverride"

    private var authSession: ASWebAuthenticationSession?
    #if os(iOS)
    private weak var safariController: SFSafariViewController?
    #endif
    private var pollTask: Task<Void, Never>?
    private var openedAt: Date?

    private var usesSafariViewController: Bool {
        #if DEBUG && os(iOS)
        return UserDefaults.standard.string(forKey: Self.presenterOverrideKey) == "safari"
        #else
        return false
        #endif
    }

    /// Starts a login: waits for the URL if needed, then opens the page.
    func start() {
        guard phase == .idle else { return }
        failure = nil
        phase = .waitingForURL
        let presenter = usesSafariViewController ? "safari-vc" : "web-auth-session"
        tsLoginLogger.info("[Net][TS] login: tapped (presenter=\(presenter) urlReady=\(NetworkHub.shared.tailscale.authURL != nil))")
        pollTask?.cancel()
        pollTask = Task { [weak self] in await self?.run() }
    }

    /// The URL to copy when the page cannot be opened (fallback only).
    var fallbackLink: String? { NetworkHub.shared.tailscale.authURL }

    private func run() async {
        let hub = NetworkHub.shared
        let waitStart = Date()
        // Wait for tsnet's login URL, polling faster than the screen's 2 s.
        while !Task.isCancelled {
            if let url = hub.tailscale.authURL.flatMap(URL.init(string:)) {
                tsLoginLogger.info("[Net][TS] login: URL ready after \(Int(Date().timeIntervalSince(waitStart) * 1000))ms")
                guard open(url) else {
                    finish(failure: String(localized: "Couldn't open the sign-in page. Try again, or copy the link and open it in Safari."))
                    return
                }
                break
            }
            if hub.tailscale.isLoggedIn { finish(failure: nil); return }
            if Date().timeIntervalSince(waitStart) > Self.urlTimeout {
                tsLoginLogger.warning("[Net][TS] login: no URL from tsnet after \(Int(Self.urlTimeout))s (state=\(hub.tailscale.backendState))")
                finish(failure: String(localized: "Tailscale didn't provide a sign-in page. Check the connection and try again."))
                return
            }
            hub.refreshStatus()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // The page is open: watch the node until it is logged in.
        while !Task.isCancelled, phase == .pageOpen {
            if hub.tailscale.isLoggedIn {
                let secs = Int(Date().timeIntervalSince(openedAt ?? waitStart))
                tsLoginLogger.info("[Net][TS] login: authorized (Running) \(secs)s after the page opened; closing it")
                closePage()
                finish(failure: nil)
                return
            }
            if let openedAt, Date().timeIntervalSince(openedAt) > Self.pageTimeout {
                tsLoginLogger.warning("[Net][TS] login: timed out after \(Int(Self.pageTimeout))s; closing the page")
                closePage()
                finish(failure: String(localized: "Sign-in timed out. Tap Log In with Browser to try again."))
                return
            }
            hub.refreshStatus()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func open(_ url: URL) -> Bool {
        openedAt = Date()
        phase = .pageOpen
        #if os(iOS)
        if usesSafariViewController {
            guard let top = Self.topViewController() else {
                tsLoginLogger.error("[Net][TS] login: no view controller to present from")
                return false
            }
            let vc = SFSafariViewController(url: url)
            vc.dismissButtonStyle = .close
            vc.delegate = self
            safariController = vc
            top.present(vc, animated: true)
            tsLoginLogger.info("[Net][TS] login: page opened (safari-vc)")
            return true
        }
        #endif
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { [weak self] _, error in
            Task { @MainActor in self?.sessionEnded(error: error) }
        }
        session.prefersEphemeralWebBrowserSession = false
        session.presentationContextProvider = self
        authSession = session
        guard session.start() else {
            tsLoginLogger.error("[Net][TS] login: ASWebAuthenticationSession.start() returned false")
            authSession = nil
            return false
        }
        tsLoginLogger.info("[Net][TS] login: page opened (web-auth-session)")
        return true
    }

    /// The page went away without the node logging in (the user closed it).
    private func sessionEnded(error: Error?) {
        authSession = nil
        guard phase == .pageOpen else { return }
        if NetworkHub.shared.tailscale.isLoggedIn { finish(failure: nil); return }
        if let err = error as? ASWebAuthenticationSessionError, err.code == .canceledLogin {
            tsLoginLogger.info("[Net][TS] login: user closed the page")
            finish(failure: nil)
        } else {
            tsLoginLogger.error("[Net][TS] login: page ended with error: \(error?.localizedDescription ?? "none")")
            finish(failure: String(localized: "Couldn't open the sign-in page. Try again, or copy the link and open it in Safari."))
        }
        NetworkHub.shared.refreshStatus()
    }

    private func closePage() {
        authSession?.cancel()
        authSession = nil
        #if os(iOS)
        safariController?.dismiss(animated: true)
        safariController = nil
        #endif
    }

    private func finish(failure: String?) {
        pollTask?.cancel()
        pollTask = nil
        openedAt = nil
        phase = .idle
        self.failure = failure
        NetworkHub.shared.refreshStatus()
    }

    /// Leaving the screen ends a wait for the URL; an open page stays until
    /// the login completes or the user closes it.
    func screenDisappeared() {
        guard phase == .waitingForURL else { return }
        tsLoginLogger.info("[Net][TS] login: screen closed while waiting for the URL")
        finish(failure: nil)
    }

    #if os(iOS)
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
    #endif
}

private let tsLoginLogger = AppLogger(category: "Network")

extension TailscaleLoginFlow: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(macOS)
            return NSApp.keyWindow ?? ASPresentationAnchor()
            #else
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
            #endif
        }
    }
}

#if os(iOS)
extension TailscaleLoginFlow: SFSafariViewControllerDelegate {

    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        MainActor.assumeIsolated {
            safariController = nil
            guard phase == .pageOpen else { return }
            if NetworkHub.shared.tailscale.isLoggedIn { finish(failure: nil); return }
            tsLoginLogger.info("[Net][TS] login: user closed the page")
            finish(failure: nil)
        }
    }
}
#endif

private struct AuthKeyView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                SecureField("tskey-auth-…", text: $key)
                    // Not a password to save or fill: the AutoFill opt-out
                    // the other credential fields use.
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                if NetworkHub.shared.settings.controlURL.isEmpty {
                    Text("Create an auth key in the Tailscale admin console under Settings > Keys. It is used once to add this device and is not stored.")
                } else {
                    // [FEAT-261108-01] Self-hosted control server.
                    Text("Create a pre-auth key on your control server (Headscale: headscale preauthkeys create). It is used once to add this device and is not stored.")
                }
            }
        }
        .navigationTitle("Auth Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Log In") {
                    NetworkHub.shared.login(authKey: key)
                    dismiss()
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

/// [FEAT-261108-01] OpenMinis/OpenMinis#508: the Tailscale coordination
/// server. Empty = Tailscale's own. A change signs out and clears this
/// device's Tailscale identity, so it asks first.
private struct TailscaleControlServerView: View {
    @ObservedObject private var hub = NetworkHub.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var problem: String?
    @State private var pending: String?

    var body: some View {
        Form {
            Section {
                TextField("https://headscale.example.com", text: $draft)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: draft) { _ in problem = nil }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.footnote)
                }
            } footer: {
                Text("Leave empty to use Tailscale's own server. Enter the https address of a self-hosted control server, such as Headscale, to join its tailnet. Log in afterwards with the browser or a pre-auth key from that server.")
            }
            if !hub.settings.controlURL.isEmpty {
                Section {
                    Button("Use Tailscale's Server") { draft = "" }
                }
            }
        }
        .navigationTitle("Control Server")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = hub.settings.controlURL }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
            }
        }
        .confirmationDialog("Switch the control server?",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            Button("Sign Out and Switch", role: .destructive) {
                guard let value = pending else { return }
                pending = nil
                do {
                    try hub.setControlServer(value)
                    dismiss()
                } catch {
                    problem = error.localizedDescription
                }
            }
        } message: {
            Text("This device signs out and its Tailscale identity is deleted. It then joins the new server's tailnet as a new machine after you log in again.")
        }
    }

    private func save() {
        switch TailscaleControlServer.normalize(draft) {
        case .failure(let p):
            problem = NetworkHub.ControlServerError(problem: p).errorDescription
        case .success(let v):
            if v == hub.settings.controlURL { dismiss() } else { pending = v }
        }
    }
}

private struct TailscalePeersView: View {
    @ObservedObject private var hub = NetworkHub.shared

    var body: some View {
        List(hub.tailscale.peers) { p in
            HStack {
                Circle()
                    .fill(p.online ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: p.displayName)
                    Text(verbatim: ([p.ips.first(where: { !$0.contains(":") }) ?? ""] + (p.os.isEmpty ? [] : [p.os])).joined(separator: " · "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if p.exitNode {
                    Text("Exit Node").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Devices")
        .onAppear { hub.startPolling() }
    }
}

// MARK: - Provider detail row

/// One row on a provider's detail page: which route its requests use.
/// Stored device-locally in Settings > Network (NetworkSettings.providerRoutes),
/// not in the synced provider record — it names this device's proxies.
struct ProviderNetworkRouteSection: View {
    let instanceId: String
    @ObservedObject private var hub = NetworkHub.shared

    var body: some View {
        Section {
            Picker("Network", selection: Binding(
                get: { hub.providerRoute(instanceId) },
                set: { hub.setProviderRoute($0, for: instanceId) })) {
                RouteOptions(includeFollowDefault: true, proxies: hub.settings.proxies)
            }
        } footer: {
            if #unavailable(iOS 17.0) {
                Text("Routes for model requests need iOS 17 or later; on this device they connect directly.")
            } else {
                Text("How this provider's requests connect. Set up Tailscale and proxies in Settings > Network.")
            }
        }
    }
}


// MARK: - Diagnose

/// Runs NetworkDiagnostics and lists each check; Copy puts the redacted
/// report on the pasteboard.
struct NetworkDiagnoseView: View {
    @State private var report: NetworkDiagnostics.Report?
    @State private var running = false
    @State private var copied = false

    var body: some View {
        List {
            if let report {
                ForEach(report.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(item.status))
                            .foregroundStyle(color(item.status))
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(verbatim: item.name).font(.subheadline.weight(.semibold))
                                Spacer()
                                if item.ms > 0 {
                                    Text(verbatim: "\(item.ms) ms").font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            Text(verbatim: NetworkDiagnostics.redact(item.detail))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            } else if running {
                HStack { ProgressView(); Text("Checking…").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Diagnose Network")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        run()
                    } label: { Label("Run Again", systemImage: "arrow.clockwise") }
                    .disabled(running)
                    Button {
                        if let report {
                            Pasteboard.string = report.text
                            copied = true
                        }
                    } label: { Label(copied ? "Copied" : "Copy Report", systemImage: "doc.on.doc") }
                    .disabled(report == nil)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .onAppear { if report == nil { run() } }
    }

    private func run() {
        running = true
        copied = false
        Task {
            report = await NetworkDiagnostics.run()
            running = false
        }
    }

    private func icon(_ s: String) -> String {
        switch s {
        case "pass": return "checkmark.circle.fill"
        case "fail": return "xmark.octagon.fill"
        case "warn": return "exclamationmark.triangle.fill"
        default: return "minus.circle"
        }
    }

    private func color(_ s: String) -> Color {
        switch s {
        case "pass": return .green
        case "fail": return .red
        case "warn": return .orange
        default: return .secondary
        }
    }
}
