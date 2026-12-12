import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Views

struct CrashDiagnosticsView: View {
    @State private var items: [CrashDiagnostics.Item] = []
    @State private var exporting = false
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var noCrashReport = false
    /// [FEAT-261107-03] Read by ISHKernel once per run (next launch).
    @AppStorage("diagDisableShellRuntime") private var shellRuntimeOff = false
    /// [FEAT-261107-04] Read by CrashSignalHandler at install (next launch).
    @AppStorage("diagGuardPagesDisabled") private var guardPagesOff = false
    /// [FEAT-261107-07] Set once the guard page crash record was cleared here.
    @State private var guardAutoOffCleared = false

    var body: some View {
        SettingsList {
            Section {
                Button {
                    export()
                } label: {
                    HStack {
                        Label("Export Diagnostics", systemImage: "square.and.arrow.up")
                        Spacer()
                        if exporting { ProgressView() }
                    }
                }
                .disabled(exporting)
                // [INV-261110-02] G: the newest crash in one short text, for
                // the user to send wherever they choose.
                Button {
                    if let url = CrashDiagnostics.latestCrashSummary() { exportURL = url } else { noCrashReport = true }
                } label: {
                    Label("Share Latest Crash Summary", systemImage: "doc.text")
                }
            } footer: {
                Text("A zip of the breadcrumbs, crash contexts, MetricKit reports and the last 2 MB of the log. Keys, tokens, URL parameters, e-mail addresses and request bodies are removed first.")
            }
            section("Earlier Runs", kinds: [.breadcrumbs])
            section("Crash Contexts", kinds: [.context])
            section("MetricKit Reports", kinds: [.metricKit])
            // [FEAT-261108-04] The Mac's own .ips crash and hang reports (M-27);
            // never any on iOS, where the section is left out.
            if items.contains(where: { $0.kind == .systemReport }) {
                section("System Crash Reports", kinds: [.systemReport])
            }
            // [FEAT-261108-05] The Mac's main-thread hang records (M-27).
            if items.contains(where: { $0.kind == .hang }) {
                section("Main Thread Hangs", kinds: [.hang])
            }
            section("This Run", kinds: [.currentRun])
            shellRuntimeSection
            #if os(iOS)
            PlistProbeDiagnosticsSection()   // [INV-261110-02]
            #endif
        }
        .navigationTitle("Crash Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { items = CrashDiagnostics.items() }
        .sheet(item: Binding(get: { exportURL.map(ExportedFile.init) }, set: { exportURL = $0?.url })) { file in
            CrashDiagnosticsShareSheet(url: file.url)
        }
        .alert("No Crash Report Yet", isPresented: $noCrashReport) {
            Button("OK", role: .cancel) {}
        }
        .alert("Export Failed", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    /// [FEAT-261107-03] For a crash investigation (INV-261107-03): run Minis
    /// without its local shell to see whether a crash still happens.
    @ViewBuilder
    private var shellRuntimeSection: some View {
        Section {
            Toggle("Do Not Start the Shell Runtime", isOn: $shellRuntimeOff)
            if ISHKernel.isShellRuntimeDisabledForDiagnostics() {
                Label("Off in this run", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text("For crash testing only. When on, Minis does not start its local shell the next time it opens. Chats still work, but shell commands, the terminal and anything else that runs in the shell report that this switch is on. Restart Minis after changing it.")
        }
        // [FEAT-261107-04] The read-only guard pages, on by default.
        Section {
            Toggle("Guard Pages", isOn: Binding(get: { !guardPagesOff }, set: { guardPagesOff = !$0 }))
            // [FEAT-261107-07] Off automatically for this run (the user's
            // switch is left as it is; it still wins when it is off).
            if CrashSignalHandler.guardPagesMode() == 2 && !guardPagesOff {
                Label("Turned off automatically: Minis crashed on a guard page", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                if guardAutoOffCleared {
                    Text("Guard pages turn back on the next time Minis opens.")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Turn Guard Pages Back On") {
                        CrashSignalHandler.resetGuardPagesAutoOff()
                        guardAutoOffCleared = true
                    }
                }
            }
        } footer: {
            Text("On by default. A few read-only pages in Minis's memory stop a stray write the moment it happens and record which code made it, so a crash report names the culprit. If Minis keeps crashing right after it opens, turn this off and restart Minis.")
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, kinds: Set<CrashDiagnostics.Item.Kind>) -> some View {
        let rows = items.filter { kinds.contains($0.kind) }
        Section(title) {
            if rows.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                ForEach(rows) { item in
                    NavigationLink {
                        CrashDiagnosticTextView(id: item.id, title: item.title)
                    } label: {
                        HStack {
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func export() {
        exporting = true
        Task.detached(priority: .userInitiated) {
            let result = Result { try CrashDiagnostics.exportZip() }
            await MainActor.run {
                exporting = false
                switch result {
                case .success(let url): exportURL = url
                case .failure(let error): exportError = error.localizedDescription
                }
            }
        }
    }
}

private struct ExportedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct CrashDiagnosticTextView: View {
    let id: String
    let title: String
    @State private var text: String = ""

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let id = self.id
            text = await Task.detached { CrashDiagnostics.read(id: id) ?? "" }.value
        }
    }
}

#if os(iOS)
private struct CrashDiagnosticsShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        // [T-share-sheet-uti] Same sanitising as the log share sheet.
        UIActivityViewController(activityItems: [MinisShareSheet.sanitizedShareURL(url) ?? url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#else
/// The Mac's share menu and Show in Finder (src/macos/Settings/Pages/ProviderPageShims.swift).
private typealias CrashDiagnosticsShareSheet = ProviderShareSheet
#endif
