//
//  MCPFormSheet.swift
//  MinisApp
//
//  Add / edit form for a single MCP server. Transport picker switches between
//  HTTP (URL + custom headers) and STDIO (command + args + env). SSE is treated
//  as an HTTP-family URL transport (the CLI's HTTP transport parses SSE replies).
//

import SwiftUI

struct MCPFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = MCPStore.shared
    @ObservedObject private var envVarStore = EnvVarStore.shared

    /// nil = add mode; non-nil = edit the existing server (id locked).
    let server: MCPServerConfig?

    private enum Transport: String, CaseIterable, Identifiable {
        case http = "HTTP"
        case sse = "SSE"
        case stdio = "STDIO"
        var id: String { rawValue }
    }

    @State private var name: String = ""
    @State private var transport: Transport = .http
    @State private var note: String = ""

    // HTTP
    @State private var url: String = ""
    @State private var headers: [KeyValue] = []

    // [T-mcp-static-oauth] Authorization (HTTP transport only)
    private enum AuthMode: String, CaseIterable, Identifiable {
        case none = "None"
        // [T-mcp-oauth-dcr] The zero-configuration path (issue #315): discover
        // the authorization server from the MCP server's own 401 and register
        // this app automatically, so the user never sees a Client ID.
        case oauthBrowser = "Sign in with browser"
        case oauthStatic = "OAuth (Client ID + Secret)"
        var id: String { rawValue }
    }
    @State private var authMode: AuthMode = .none
    @State private var oauthClientId: String = ""
    @State private var oauthClientSecret: String = ""
    @State private var oauthAuthEndpoint: String = ""
    @State private var oauthTokenEndpoint: String = ""
    @State private var oauthScopes: String = ""
    @State private var oauthRedirectURI: String = ""
    @State private var isAuthorized = false
    @State private var isAuthorizing = false
    @State private var oauthError: String?
    // [T-mcp-oauth-signin] Browser sign-in state (GitHub #432). The sign-in
    // is one action now: `signInPhase` is where it is while it runs, and
    // `browserOAuth` is what the last sign-in discovered - the `oauth` block
    // this entry is saved with. `discoveryNote` is a calm line (cancelled,
    // declined, "enter the Client ID yourself"); `oauthError` is a failure.
    @State private var signInPhase: MCPOAuthController.SignInPhase?
    @State private var browserOAuth: MCPOAuthConfig?
    @State private var needsSignInAgain = false
    @State private var confirmResetSignIn = false
    @State private var discoveryNote: String?
    /// Why the form left the browser sign-in for the manual fields. Drawn
    /// right under the picker: at the bottom of the section it was below the
    /// fold, under the six fields it tells the user to fill in.
    @State private var manualFallbackNote: String?

    // STDIO
    @State private var command: String = ""
    @State private var argsText: String = ""
    @State private var env: [KeyValue] = []
    /// Optional per-server startup/handshake timeout (seconds). Empty = daemon
    /// default (60s). Kept as text so it round-trips even values the daemon will
    /// warn about; parsed to Int on save. [T-mcp-startup-timeout]
    @State private var startupTimeoutText: String = ""

    /// Row (by id) awaiting delete confirmation because it has content. Row ids
    /// are globally-unique UUIDs, so this single field unambiguously targets one
    /// row across both the headers and env editors.
    @State private var pendingDeleteId: KeyValue.ID?

    private struct KeyValue: Identifiable, Hashable {
        let id = UUID()
        var key: String = ""
        var value: String = ""
    }

    // Export: transient "Copied" toast + the temp .json file URL to share.
    @State private var copiedToast = false
    @State private var shareURL: URL?

    private var isEditing: Bool { server != nil }

    private static let logger = AppLogger(category: "MCPOAuth")

    private var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch transport {
        case .http, .sse: return !url.trimmingCharacters(in: .whitespaces).isEmpty
        case .stdio: return !command.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// Copy / Share the server's JSON config.
    private var exportMenu: some View {
        Menu {
            Button {
                // Defer the side effect to the next runloop tick: on
                // iPad the toolbar Menu's own dismissal otherwise races
                // the pasteboard write / sheet present and swallows it,
                // so the tap appeared to do nothing.
                DispatchQueue.main.async { copyJSON() }
            } label: {
                Label(AppLocalized("Copy JSON"), systemImage: "doc.on.doc")
            }
            Button {
                DispatchQueue.main.async { shareJSON() }
            } label: {
                Label(AppLocalized("Share JSON"), systemImage: "square.and.arrow.up")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .disabled(!canSave)   // need a name + a transport to export anything
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SettingsFormField(AppLocalized("Server name"), text: $name)
                        .disabled(isEditing)   // id is the key; renaming = delete+add
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Picker(AppLocalized("Transport"), selection: $transport) {
                        ForEach(Transport.allCases) { t in
                            Text(t.rawValue).tag(t)
                        }
                    }
                }

                if transport == .stdio {
                    stdioSection
                } else {
                    httpSection
                }

                Section(AppLocalized("Note (shown to the agent)")) {
                    SettingsFormField(AppLocalized("Optional description"), text: $note, axis: .vertical,
                                      name: Text(AppLocalized("Note (shown to the agent)")))
                        .lineLimit(1...4)
                }
            }
            .navigationTitle(Text(isEditing ? "Edit Server" : "Add Server"))
            .navigationBarTitleDisplayMode(.inline)
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    exportMenu
                }
            }
            // Full-width primary Save pinned to the bottom, above the keyboard.
            .safeAreaInset(edge: .bottom) {
                Button(action: save) {
                    Text("Save")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canSave)
                .padding(.horizontal)
                .padding(.vertical, 12)
                .background(.bar)
            }
            #else
            // The Mac sheet's toolbar shows one view per bottom-bar placement:
            // a ToolbarItemGroup drew only its first item, and a .primaryAction
            // item vanished once a confirm button was there. So the sheet draws
            // its own bar - More leading, Cancel and the default Save trailing,
            // with Esc and Return as in any Mac dialog.
            .safeAreaInset(edge: .bottom) {
                HStack {
                    exportMenu
                        .fixedSize()
                    Spacer()
                    Button(AppLocalized("Cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
            }
            #endif
            // Self-dismissing "Copied" capsule, mirroring FileBrowserView.
            .overlay(alignment: .bottom) {
                if copiedToast {
                    Label(AppLocalized("Copied"), systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.8), in: Capsule())
                        .padding(.bottom, 32)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.3), value: copiedToast)
            .sheet(item: $shareURL) { url in
                MCPConfigShareSheet(url: url)
            }
            .onAppear(perform: populate)
            .task { await checkSignInStillWorks() }
        }
        .settingsSheetForm()
    }

    private var httpSection: some View {
        Group {
            Section(AppLocalized("Server URL")) {
                HStack {
                    SettingsFormField("https://…", text: $url, name: Text(AppLocalized("Server URL")))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    // URL references join with no separator (a URL is a base +
                    // token segment); header/env values join with a space.
                    envReferenceMenu(into: $url, separator: "")
                }
            }
            Section {
                keyValueEditor($headers, keyPlaceholder: AppLocalized("Header"),
                               valuePlaceholder: AppLocalized("Value"),
                               showEnvPicker: true)
            } header: {
                Text(AppLocalized("Custom Headers"))
            } footer: {
                disabledReferenceWarning(in: [url] + headers.map(\.value))
            }
            oauthSection
        }
    }

    // [T-mcp-static-oauth] Static OAuth (user-supplied Client ID + optional
    // Secret, PKCE Authorization Code flow). Secrets go to the Keychain, never
    // into servers.json; the in-guest transport reads tokens from the bridge
    // file MCPOAuthController materializes.
    @ViewBuilder
    private var oauthSection: some View {
        Section {
            Picker(AppLocalized("Authorization"), selection: $authMode) {
                ForEach(AuthMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            // [T-mcp-oauth-dcr] Browser path: nothing to fill in. Everything
            // below the button is discovered from the server.
            if authMode == .oauthBrowser {
                browserAuthRows
            }
            if authMode == .oauthStatic {
                if let manualFallbackNote {
                    Label(manualFallbackNote, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                SettingsFormField(AppLocalized("Client ID"), text: $oauthClientId)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField(AppLocalized("Client Secret (optional)"), text: $oauthClientSecret)
                    // [T-provider-label-keyboard] Same AutoFill opt-out as the
                    // provider form. This is the textbook trigger shape: a
                    // "Client ID" TextField directly above a SecureField reads
                    // to iOS as a username/password pair, so AutoFill hangs the
                    // password bar on the Client ID field. Unreported so far,
                    // but structurally identical to the provider-Label report.
                    .textContentType(.oneTimeCode)
                    .settingsFieldAccessibilityLabel(AppLocalized("Client Secret (optional)"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SettingsFormField(AppLocalized("Authorization Endpoint (https://…/authorize)"), text: $oauthAuthEndpoint)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                SettingsFormField(AppLocalized("Token Endpoint (https://…/token)"), text: $oauthTokenEndpoint)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                SettingsFormField(AppLocalized("Scopes (space-separated)"), text: $oauthScopes)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                // [T-mcp-oauth-loopback] Default is the standardized loopback
                // address — shown as the placeholder; leave empty to use it.
                // Editable for providers that need a different port/path or a
                // custom-scheme redirect (auto-falls back to
                // ASWebAuthenticationSession for non-localhost schemes).
                SettingsFormField(MCPOAuthController.defaultRedirectURI, text: $oauthRedirectURI,
                                  name: Text(AppLocalized("Redirect URI")))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)

                HStack {
                    if isAuthorized {
                        Label(AppLocalized("Authorized"), systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.subheadline)
                    } else {
                        Label(AppLocalized("Not authorized"), systemImage: "xmark.seal")
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                    }
                    Spacer()
                    if isAuthorized {
                        Button(AppLocalized("Sign Out"), role: .destructive) {
                            MCPOAuthController.signOut(server: name.trimmingCharacters(in: .whitespaces))
                            isAuthorized = false
                        }
                        .font(.subheadline)
                    }
                    Button {
                        Task { await runAuthorize() }
                    } label: {
                        if isAuthorizing {
                            ProgressView()
                        } else {
                            Text(isAuthorized ? AppLocalized("Re-authorize") : AppLocalized("Authorize…"))
                        }
                    }
                    .disabled(isAuthorizing || !canSave || oauthClientId.trimmingCharacters(in: .whitespaces).isEmpty)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            // [T-mcp-oauth-signin] Shown under either mode: the note that sent
            // the user from the browser sign-in to the manual form used to sit
            // in the browser rows, which that very switch had just hidden.
            if authMode != .none {
                if let discoveryNote {
                    Text(discoveryNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let oauthError {
                    Text(oauthError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Authentication")
        } footer: {
            if authMode == .oauthStatic {
                Text("Standard OAuth Authorization Code + PKCE with your own app credentials. Register \(MCPOAuthController.defaultRedirectURI) as the Redirect URI in your OAuth client (Google: create a \"Web application\" or \"Desktop\" client — localhost redirects are accepted). Client Secret and tokens are stored in the device Keychain only — they never sync to iCloud, so other devices authorize separately.")
            }
        }
    }

    // [T-mcp-oauth-signin] The browser path's rows: one line of explanation,
    // the state, and ONE button that finds the service, registers this app,
    // opens the sign-in page and stores the result. The card that used to
    // stand between "found" and "sign in" is gone: its Continue button did
    // nothing (GitHub #432), and no other client asks for that second tap.
    @ViewBuilder
    private var browserAuthRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppLocalized("Minis will find this service's sign-in page automatically. No Client ID needed."))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if isAuthorized {
                    Label(AppLocalized("Signed in"), systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.subheadline)
                } else if needsSignInAgain {
                    Label(AppLocalized("Sign-in expired"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.subheadline)
                } else {
                    Label(AppLocalized("Not signed in"), systemImage: "xmark.seal")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                Spacer()
                Button {
                    Task { await runBrowserSignIn() }
                } label: {
                    if isAuthorizing {
                        ProgressView()
                    } else {
                        Text(isAuthorized || needsSignInAgain ? AppLocalized("Sign In Again") : AppLocalized("Sign In"))
                    }
                }
                .disabled(!MCPOAuthSignInLogic.canSignIn(name: name, url: url, busy: isAuthorizing))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            if let signInPhase {
                Text(Self.phaseText(signInPhase))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        // Each button is its own row: two buttons in one Form row share the
        // row's tap.
        if isAuthorized && !isAuthorizing {
            Button(AppLocalized("Sign Out"), role: .destructive) {
                MCPOAuthController.signOut(server: name.trimmingCharacters(in: .whitespaces))
                isAuthorized = false
                discoveryNote = nil
            }
            .font(.subheadline)
        }
        if (isAuthorized || needsSignInAgain || !(browserOAuth?.clientId.isEmpty ?? true)) && !isAuthorizing {
            Button(AppLocalized("Reset Sign-In…"), role: .destructive) {
                confirmResetSignIn = true
            }
            .font(.subheadline)
            .confirmationDialog(
                AppLocalized("Reset the sign-in for this service?"),
                isPresented: $confirmResetSignIn,
                titleVisibility: .visible
            ) {
                Button(AppLocalized("Reset"), role: .destructive) { resetBrowserSignIn() }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("You are signed out and Minis forgets its registration with the service. The next sign-in registers again."))
            }
        }
    }

    private static func phaseText(_ phase: MCPOAuthController.SignInPhase) -> String {
        switch phase {
        case .discovering: return AppLocalized("Finding the sign-in page…")
        case .registeringAgain: return AppLocalized("The service no longer knew this app. Registering again…")
        case .waitingForBrowser: return AppLocalized("Waiting for you to sign in in the browser…")
        case .finishing: return AppLocalized("Finishing sign-in…")
        }
    }

    /// [T-mcp-oauth-signin] The one sign-in action. Every way out of it leaves
    /// something on screen: a state, a calm note, or an error (and a log line).
    private func runBrowserSignIn() async {
        oauthError = nil
        discoveryNote = nil
        manualFallbackNote = nil
        let serverName = name.trimmingCharacters(in: .whitespaces)
        let serverURL = url.trimmingCharacters(in: .whitespaces)
        guard !serverName.isEmpty, !serverURL.isEmpty else {
            Self.logger.error("[SignIn] started without a name or a URL")
            oauthError = AppLocalized("Enter a server name and URL first.")
            return
        }
        isAuthorizing = true
        defer {
            isAuthorizing = false
            signInPhase = nil
        }
        do {
            try await MCPOAuthController.shared.signIn(
                server: serverName, serverURL: serverURL,
                persist: { discovered in
                    // Saved before the page opens: the sandbox and the
                    // `resource` parameter read the stored entry.
                    browserOAuth = discovered
                    store.add(buildConfig())
                },
                progress: { signInPhase = $0 })
            isAuthorized = true
            needsSignInAgain = false
        } catch let err as MCPOAuthDiscovery.DiscoveryError {
            if case .dcrUnsupported = err {
                // The documented fallback (TC-08): switch the user to the
                // manual form and say why, rather than reporting a failure.
                authMode = .oauthStatic
                manualFallbackNote = AppLocalized("This service does not support automatic registration. Enter its Client ID below.")
            } else {
                Self.logger.error("[SignIn] '\(serverName)' discovery failed: \(err.localizedDescription)")
                oauthError = err.localizedDescription
            }
        } catch MCPOAuthController.OAuthError.cancelled {
            // Quiet on cancel (TC-16): closing the page is a decision, not an
            // error to shout about — the row simply stays "not signed in".
            discoveryNote = AppLocalized("Sign-in was not completed. You can try again.")
        } catch MCPOAuthController.OAuthError.denied {
            // TC-17: pressing Deny gets the same calm treatment, worded for a
            // person rather than echoing `access_denied`.
            discoveryNote = AppLocalized("Access was not granted. You can try again.")
        } catch MCPOAuthController.OAuthError.timedOut {
            discoveryNote = AppLocalized("Sign-in timed out. You can try again.")
        } catch MCPOAuthController.OAuthError.grantRejected {
            isAuthorized = false
            needsSignInAgain = true
            oauthError = MCPOAuthController.OAuthError.grantRejected.localizedDescription
        } catch MCPOAuthController.OAuthError.clientRejected {
            // Registered again once already; the service still says no.
            Self.logger.error("[SignIn] '\(serverName)' the service rejected a fresh registration")
            oauthError = AppLocalized("The service did not accept this app's registration. Try again later, or enter a Client ID yourself.")
        } catch {
            Self.logger.error("[SignIn] '\(serverName)' failed: \(error.localizedDescription)")
            oauthError = error.localizedDescription
        }
        // A sign-in that failed after an earlier one succeeded has not signed
        // the user out, unless the tokens were cleared on the way.
        isAuthorized = MCPOAuthController.isAuthorized(server: serverName)
    }

    private func resetBrowserSignIn() {
        let serverName = name.trimmingCharacters(in: .whitespaces)
        MCPOAuthController.resetSignIn(server: serverName, clientId: browserOAuth?.clientId ?? "")
        browserOAuth = nil
        isAuthorized = false
        needsSignInAgain = false
        oauthError = nil
        discoveryNote = AppLocalized("Signed out. The next sign-in registers this app again.")
        // The entry keeps its mode, without the client that was just forgotten.
        if isEditing || store.servers.contains(where: { $0.id == serverName }) {
            store.add(buildConfig())
        }
    }

    /// [T-mcp-oauth-signin] A saved sign-in the service has dropped shows as
    /// "Sign-in expired", not as "Signed in": an expired token is renewed
    /// here, and a refused renewal signs the entry out.
    private func checkSignInStillWorks() async {
        // Not `isAuthorized`: this may run before `populate` has set it.
        guard let server, let oauth = server.oauth, !oauth.tokenEndpoint.isEmpty,
              MCPOAuthController.isAuthorized(server: server.id) else { return }
        if await MCPOAuthController.shared.freshness(server: server.id, oauth: oauth) == .needsSignIn {
            isAuthorized = false
            needsSignInAgain = true
        }
    }

    private func runAuthorize() async {
        oauthError = nil
        discoveryNote = nil
        isAuthorizing = true
        defer { isAuthorizing = false }
        let config = buildConfig()
        store.add(config)
        MCPOAuthController.setClientSecret(oauthClientSecret, server: config.id)
        guard let oauth = config.oauth else {
            // Cannot happen while this button only shows in the manual mode;
            // said out loud in case that ever changes (#432 was this guard,
            // silent, in the browser mode).
            Self.logger.error("[Authorize] '\(config.id)' has no oauth settings to authorize with")
            oauthError = AppLocalized("Enter the Client ID and both endpoints first.")
            return
        }
        do {
            try await MCPOAuthController.shared.authorize(server: config.id, oauth: oauth)
            isAuthorized = true
            needsSignInAgain = false
        } catch MCPOAuthController.OAuthError.cancelled {
            discoveryNote = AppLocalized("Sign-in was not completed. You can try again.")
        } catch MCPOAuthController.OAuthError.denied {
            discoveryNote = AppLocalized("Access was not granted. You can try again.")
        } catch MCPOAuthController.OAuthError.timedOut {
            discoveryNote = AppLocalized("Sign-in timed out. You can try again.")
        } catch {
            Self.logger.error("[Authorize] '\(config.id)' failed: \(error.localizedDescription)")
            oauthError = error.localizedDescription
        }
        isAuthorized = MCPOAuthController.isAuthorized(server: config.id)
    }

    private var stdioSection: some View {
        Group {
            Section(AppLocalized("Command")) {
                SettingsFormField("npx", text: $command, name: Text(AppLocalized("Command")))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SettingsFormField(AppLocalized("Arguments (space-separated)"), text: $argsText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            Section {
                keyValueEditor($env, keyPlaceholder: AppLocalized("Name"),
                               valuePlaceholder: AppLocalized("Value"),
                               showEnvPicker: true)
            } header: {
                Text("Environment Variables")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Use the braces button to insert a reference to an App environment variable as $$NAME. Its value is filled in at runtime.")
                    disabledReferenceWarning(in: env.map(\.value))
                }
            }
            Section {
                SettingsFormField(AppLocalized("Default 60"), text: $startupTimeoutText,
                                  name: Text("Startup timeout (seconds)"))
                    .keyboardType(.numberPad)
            } header: {
                Text("Startup timeout (seconds)")
            } footer: {
                Text("How long to wait for this server's first initialize. Raise it for slow-starting servers (e.g. uvx). Leave blank for the default (60s). Minis setting, not part of the MCP protocol.")
            }
        }
    }

    /// Names of the App-level environment variables the user can reference.
    private var appEnvKeys: [String] {
        envVarStore.entries.map(\.key)
    }

    /// [T-envvar-disable] Warn when a value references a disabled variable:
    /// at runtime it expands to an empty value (the variable is not in the
    /// environment), which is easy to miss in a saved config.
    @ViewBuilder
    private func disabledReferenceWarning(in values: [String]) -> some View {
        let names = MCPEnvReferences.names(in: values).filter { disabledEnvKeys.contains($0) }
        if !names.isEmpty {
            Label(AppLocalized("\(names.map { "$$" + $0 }.joined(separator: ", ")) refers to a disabled environment variable and resolves to an empty value."),
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    /// [T-envvar-disable] Names whose every entry is disabled.
    private var disabledEnvKeys: Set<String> {
        let enabled = Set(envVarStore.entries.filter { envVarStore.isEnabled(id: $0.id) }.map(\.key))
        return Set(envVarStore.entries.map(\.key)).subtracting(enabled)
    }

    /// [T-mcp-envrow-delete-index-crash] A binding to ONE row, addressed by its
    /// stable `id` rather than by its position.
    ///
    /// `ForEach(pairs) { $pair in … }` looks equivalent but is not: it hands
    /// each row `pairs[i]`, a POSITIONAL binding. Deleting a row while one of
    /// its `TextField`s still holds focus makes UIKit read that binding back
    /// during teardown — `-[UICollectionView _resignOrRebaseFirstResponderView…]`
    /// resigns first responder from inside the batch update that removes the
    /// row, so `textFieldDidEndEditing` fires with the array ALREADY shortened.
    /// The stale index then trips `Array._checkSubscript` and the app dies with
    /// a SIGTRAP (crash reports 2026-09-17 07:03 / 07:04, 1.14 (20)); the delete
    /// button sits in the same row as the field, so the focused row is exactly
    /// the one being removed and the last row crashes every time.
    ///
    /// Looking the row up by id makes that read harmless: a removed row simply
    /// isn't found, and the binding falls back to a detached value that the
    /// setter drops. Writes still go to the real element while it exists.
    private func rowBinding(_ pairs: Binding<[KeyValue]>, id: KeyValue.ID) -> Binding<KeyValue> {
        Binding(
            get: { pairs.wrappedValue.first { $0.id == id } ?? KeyValue() },
            set: { newValue in
                guard let idx = pairs.wrappedValue.firstIndex(where: { $0.id == id }) else { return }
                pairs.wrappedValue[idx] = newValue
            }
        )
    }

    private func keyValueEditor(_ pairs: Binding<[KeyValue]>, keyPlaceholder: String,
                                valuePlaceholder: String, showEnvPicker: Bool = false) -> some View {
        Group {
            // Iterate identities, not elements: the body below must not capture
            // a positional binding. See `rowBinding` above.
            ForEach(pairs.wrappedValue.map(\.id), id: \.self) { id in
                let pair = rowBinding(pairs, id: id)
                HStack {
                    SettingsFormField(keyPlaceholder, text: pair.key)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Divider()
                    SettingsFormField(valuePlaceholder, text: pair.value)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if showEnvPicker {
                        envReferenceMenu(into: pair.value)
                    }
                    // Explicit per-row delete: empty rows go immediately; rows
                    // with content ask first (swipe-to-delete still works too).
                    Button {
                        requestDelete(pair.wrappedValue, in: pairs)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)   // keep it tap-isolated inside the row
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .accessibilityLabel(Text("Delete row"))
                }
            }
            .onDelete { offsets in
                pairs.wrappedValue.remove(atOffsets: offsets)
            }
            Button {
                pairs.wrappedValue.append(KeyValue())
            } label: {
                Label(AppLocalized("Add"), systemImage: "plus.circle")
            }
        }
        .confirmationDialog(
            Text("Delete this environment variable?"),
            isPresented: deleteConfirmBinding(for: pairs),
            titleVisibility: .visible
        ) {
            Button(AppLocalized("Delete"), role: .destructive) {
                confirmDelete(in: pairs)
            }
            Button(AppLocalized("Cancel"), role: .cancel) {
                pendingDeleteId = nil
            }
        }
    }

    /// Delete `pair` from `pairs`: immediately if blank, otherwise stage it for
    /// the confirmation dialog.
    private func requestDelete(_ pair: KeyValue, in pairs: Binding<[KeyValue]>) {
        let hasContent = !pair.key.trimmingCharacters(in: .whitespaces).isEmpty
            || !pair.value.trimmingCharacters(in: .whitespaces).isEmpty
        if hasContent {
            pendingDeleteId = pair.id
        } else {
            pairs.wrappedValue.removeAll { $0.id == pair.id }
        }
    }

    /// A presentation binding that is true only while the pending-delete row
    /// belongs to this editor's `pairs`, so the dialog fires on the right list.
    private func deleteConfirmBinding(for pairs: Binding<[KeyValue]>) -> Binding<Bool> {
        Binding(
            get: {
                guard let id = pendingDeleteId else { return false }
                return pairs.wrappedValue.contains { $0.id == id }
            },
            set: { presented in
                if !presented { pendingDeleteId = nil }
            }
        )
    }

    private func confirmDelete(in pairs: Binding<[KeyValue]>) {
        guard let id = pendingDeleteId else { return }
        pairs.wrappedValue.removeAll { $0.id == id }
        pendingDeleteId = nil
    }

    /// Per-field menu that inserts a `$$NAME` reference to an App environment
    /// variable into the target value. The `$$` form is the explicit
    /// "reference" syntax the CLI expander resolves at runtime (same value as
    /// `$NAME`); inserting it here keeps the literal/reference distinction visible.
    /// `separator` joins onto existing non-empty content — a space for header /
    /// env values (so refs/literals don't fuse into one token), empty for the URL
    /// (a base + token segment is contiguous).
    private func envReferenceMenu(into value: Binding<String>, separator: String = " ") -> some View {
        Menu {
            if appEnvKeys.isEmpty {
                Text("No App environment variables — add them in Settings → Environment Variables")
            } else {
                ForEach(appEnvKeys, id: \.self) { key in
                    // [T-envvar-disable] A disabled variable can still be
                    // referenced (the user may enable it later) but is marked:
                    // until then it resolves to nothing.
                    if disabledEnvKeys.contains(key) {
                        Button {
                            insertEnvReference(key, into: value, separator: separator)
                        } label: {
                            Label(AppLocalized("$$\(key) (disabled)"), systemImage: "nosign")
                        }
                    } else {
                        Button("$$\(key)") {
                            insertEnvReference(key, into: value, separator: separator)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "curlybraces")
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel(Text("Insert App environment variable reference"))
    }

    /// Append the `$$KEY` reference to the field, never overwriting existing
    /// content, so the user can insert several variables in a row. A non-empty
    /// `separator` is added before the reference only when the field already has
    /// content that doesn't end in whitespace, so two refs (or a literal + ref)
    /// don't fuse into one unreadable token.
    private func insertEnvReference(_ key: String, into value: Binding<String>, separator: String = " ") {
        let reference = "$$\(key)"
        let current = value.wrappedValue
        if current.isEmpty || separator.isEmpty || current.last?.isWhitespace == true {
            value.wrappedValue = current + reference
        } else {
            value.wrappedValue = current + separator + reference
        }
    }

    private func populate() {
        guard let server, name.isEmpty, url.isEmpty, command.isEmpty else { return }
        name = server.id
        note = server.note ?? ""
        if server.isSTDIO {
            transport = .stdio
            command = server.command ?? ""
            argsText = (server.args ?? []).joined(separator: " ")
            env = (server.env ?? [:]).map { KeyValue(key: $0.key, value: $0.value) }
            startupTimeoutText = server.startupTimeoutSeconds.map(String.init) ?? ""
        } else {
            transport = .http
            url = server.url ?? ""
            headers = (server.headers ?? [:]).map { KeyValue(key: $0.key, value: $0.value) }
            // [T-mcp-static-oauth]
            // [T-mcp-oauth-signin] A browser sign-in is saved as
            // `mode: "dynamic"` and opens as one. Everything else with an
            // `oauth` block is the manual form, as before. An entry the old
            // build saved in the browser mode has no block at all (#432) and
            // opens as "None": nothing in it tells it apart from one that
            // never asked for a sign-in.
            switch MCPOAuthSignInLogic.authKind(hasOAuthBlock: server.oauth != nil, mode: server.oauth?.mode) {
            case .none:
                break
            case .browser:
                authMode = .oauthBrowser
                browserOAuth = server.oauth
                isAuthorized = MCPOAuthController.isAuthorized(server: server.id)
            case .manual:
                guard let oauth = server.oauth else { break }
                authMode = .oauthStatic
                oauthClientId = oauth.clientId
                oauthAuthEndpoint = oauth.authorizationEndpoint
                oauthTokenEndpoint = oauth.tokenEndpoint
                oauthScopes = oauth.scopes ?? ""
                oauthRedirectURI = oauth.redirectURI ?? ""
                // [T-mcp-cli-oauth-flags] Pull in a CLI-seeded secret before
                // reading the Keychain, so `minis-mcp-cli add
                // --oauth-client-secret` shows up pre-filled here.
                MCPOAuthController.importPendingSecretIfAny(server: server.id)
                oauthClientSecret = MCPOAuthController.clientSecret(server: server.id) ?? ""
                isAuthorized = MCPOAuthController.isAuthorized(server: server.id)
            }
        }
    }

    /// Build an MCPServerConfig from the form's CURRENT values, so both Save and
    /// Export reflect unsaved edits (what you see is what you copy).
    private func buildConfig() -> MCPServerConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        var config = MCPServerConfig(id: trimmedName, enabled: server?.enabled ?? true)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        config.note = trimmedNote.isEmpty ? nil : trimmedNote

        switch transport {
        case .http, .sse:
            config.url = url.trimmingCharacters(in: .whitespaces)
            let hdrs = dict(from: headers)
            config.headers = hdrs.isEmpty ? nil : hdrs
            // [T-mcp-static-oauth] Non-secret oauth config rides servers.json;
            // the secret is Keychain-only (written on Save/Authorize).
            // [T-mcp-oauth-signin] The browser mode is saved too: the block
            // the last sign-in discovered, or the bare mode before the first
            // one. Without it the entry reopened as "None" and the sandbox,
            // which sends a token only for an entry with an `oauth` block,
            // stopped sending it (#432).
            if authMode == .oauthBrowser {
                let b = MCPOAuthSignInLogic.browserBlock(discovered: browserOAuth.map {
                    ($0.clientId, $0.authorizationEndpoint, $0.tokenEndpoint, $0.scopes, $0.redirectURI)
                })
                var oauth = MCPOAuthConfig()
                oauth.mode = b.mode
                oauth.clientId = b.clientId
                oauth.authorizationEndpoint = b.authorizationEndpoint
                oauth.tokenEndpoint = b.tokenEndpoint
                oauth.scopes = b.scopes
                oauth.redirectURI = b.redirectURI
                config.oauth = oauth
            }
            if authMode == .oauthStatic {
                var oauth = MCPOAuthConfig()
                oauth.clientId = oauthClientId.trimmingCharacters(in: .whitespaces)
                oauth.authorizationEndpoint = oauthAuthEndpoint.trimmingCharacters(in: .whitespaces)
                oauth.tokenEndpoint = oauthTokenEndpoint.trimmingCharacters(in: .whitespaces)
                let scopes = oauthScopes.trimmingCharacters(in: .whitespaces)
                oauth.scopes = scopes.isEmpty ? nil : scopes
                let redirect = oauthRedirectURI.trimmingCharacters(in: .whitespaces)
                oauth.redirectURI = redirect.isEmpty ? nil : redirect
                config.oauth = oauth
            }
        case .stdio:
            config.command = command.trimmingCharacters(in: .whitespaces)
            let parsedArgs = argsText.split(separator: " ").map(String.init)
            config.args = parsedArgs.isEmpty ? nil : parsedArgs
            let envDict = dict(from: env)
            config.env = envDict.isEmpty ? nil : envDict
            let trimmedTimeout = startupTimeoutText.trimmingCharacters(in: .whitespaces)
            config.startupTimeoutSeconds = trimmedTimeout.isEmpty ? nil : Int(trimmedTimeout)
        }
        return config
    }

    private func save() {
        let config = store_addAndSyncSecret()
        _ = config
        dismiss()
    }

    /// Persist the config, keep the Keychain secret in lockstep, and refresh
    /// the guest token bridge if this server is already authorized (so an
    /// edited secret/endpoint reaches the daemon's refresh path).
    @discardableResult
    private func store_addAndSyncSecret() -> MCPServerConfig {
        let config = buildConfig()
        store.add(config)
        if authMode == .oauthStatic {
            MCPOAuthController.setClientSecret(oauthClientSecret, server: config.id)
            if let oauth = config.oauth {
                MCPOAuthController.refreshBridgeIfAuthorized(server: config.id, oauth: oauth)
            }
        }
        // [T-mcp-oauth-signin] A browser sign-in keeps its own secret (the
        // registration's, if any); only the sandbox's copy is brought up to
        // date with an edited URL.
        if authMode == .oauthBrowser, let oauth = config.oauth, !oauth.clientId.isEmpty {
            MCPOAuthController.refreshBridgeIfAuthorized(server: config.id, oauth: oauth)
        }
        return config
    }

    // MARK: - Export

    /// Copy the current form's config as standard mcpServers JSON to the clipboard.
    private func copyJSON() {
        guard let json = store.exportServerJSON(buildConfig()) else { return }
        Pasteboard.string = json
        copiedToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedToast = false }
    }

    /// Write the config to a temp `<id>.json` file and present the share sheet.
    private func shareJSON() {
        let config = buildConfig()
        guard let json = store.exportServerJSON(config) else { return }
        let safeName = config.id.isEmpty ? "mcp-server" : config.id
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName).json")
        do {
            try json.data(using: .utf8)?.write(to: fileURL, options: .atomic)
            shareURL = fileURL
        } catch {
            AppLogger(category: "MCPFormSheet").error("Failed to write export temp file: \(error.localizedDescription)")
        }
    }

    private func dict(from pairs: [KeyValue]) -> [String: String] {
        var out: [String: String] = [:]
        for p in pairs {
            let k = p.key.trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty else { continue }
            out[k] = p.value
        }
        return out
    }
}

// The Mac's share sheet: src/macos/Settings/Pages/ProviderPageShims.swift.
#if os(iOS)
/// Share sheet for the exported `<id>.json` config file. Mirrors ContentView's
/// ShareSheet, including the Mac Catalyst UTI sanitization guard.
private struct MCPConfigShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let safeURL = MinisShareSheet.sanitizedShareURL(url) ?? url
        return UIActivityViewController(activityItems: [safeURL], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#endif

// BEGIN MCPEnvReferences
/// [T-envvar-disable] The `$$NAME` / `$${NAME}` references in MCP config
/// values (the in-guest transport also expands `$NAME`, but only `$$` is the
/// documented App-variable form the picker inserts), in first-seen order.
enum MCPEnvReferences {
    static func names(in values: [String]) -> [String] {
        var seen: Set<String> = [], out: [String] = []
        let re = try! NSRegularExpression(pattern: #"\$\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"#)
        for v in values {
            let ns = v as NSString
            for m in re.matches(in: v, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                if seen.insert(name).inserted { out.append(name) }
            }
        }
        return out
    }
}
// END MCPEnvReferences
