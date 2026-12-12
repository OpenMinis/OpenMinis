//
//  AOJITSettingsView.swift
//  MinisApp
//
//  [T-ios-aojit] AOJIT: ahead-of-time compiled JIT translations for the Shell
//  Container. The ARM64 JIT's translations of a few guest programs were
//  recorded and assembled into the app (deps/aot, libish_aot.a); with the
//  switch on, the kernel runs that native code instead of emulating those
//  programs instruction by instruction. On by default.
//

import SwiftUI

@MainActor
final class AOJITSettingsModel: ObservableObject {
    @Published var enabled: Bool = ISHKernel.isAOJITEnabled()
    @Published var states: [String: AOJITModuleState] = [:]
    @Published var runtime = AOJITRuntimeStatus(report: "")
    @Published var fixing: String?
    @Published var fixError: String?
    @Published var fixNotice: String?

    func setEnabled(_ on: Bool) {
        ISHKernel.setAOJITEnabled(on)
        enabled = on
        if on { refresh() }
    }

    func refresh() {
        for image in AOJITImage.catalog { states[image.id] = .checking }
        Task.detached(priority: .userInitiated) {
            let result = Dictionary(uniqueKeysWithValues: AOJITImage.catalog.map { ($0.id, AOJITModuleProbe.state(for: $0)) })
            let report = ISHKernel.aojitStatusReport()
            await MainActor.run {
                self.states = result
                self.runtime = AOJITRuntimeStatus(report: report)
            }
        }
    }

    /// Install the build the image was recorded from with apk, then re-check.
    /// Only called from the confirmation dialog (AOJITSettingsSection).
    func fix(_ image: AOJITImage) {
        guard let spec = image.apkSpec, fixing == nil else { return }
        guard ISHKernel.shared.isBooted else {
            fixError = AppLocalized("The Shell Container is not running yet. Open the terminal once, then try again.")
            return
        }
        fixing = image.id
        fixError = nil
        Task.detached(priority: .userInitiated) {
            let result = ISHShellExecutor.executeCommandSync("apk add \(spec) 2>&1", timeout: 600, lineCallback: nil)
            await MainActor.run {
                self.fixing = nil
                if result.exitCode != 0 {
                    let tail = result.output.split(separator: "\n").suffix(3).joined(separator: "\n")
                    self.fixError = AppLocalized("apk add \(spec) failed: \(tail)")
                }
                self.refresh()
            }
        }
    }

    /// [T-aojit-restore] Plan B: put a core package (musl, busybox) back to
    /// the build bundled with the app. Only offered when the installed build
    /// matches none of the recorded images, and only called from the warning
    /// alert (AOJITSettingsSection). The work is done in the guest by
    /// AOJITRestore/restore.sh; see its header for the safety steps.
    func restore(_ image: AOJITImage) {
        guard !image.restorePackages.isEmpty, fixing == nil else { return }
        guard ISHKernel.shared.isBooted else {
            fixError = AppLocalized("The Shell Container is not running yet. Open the terminal once, then try again.")
            return
        }
        guard let bundled = Bundle.main.url(forResource: "AOJITRestore", withExtension: nil) else {
            fixError = AppLocalized("The bundled packages are missing from this build of the app.")
            return
        }
        fixing = image.id
        fixError = nil
        fixNotice = nil
        let target = image.build.package
        let packages = image.restorePackages.joined(separator: " ")
        Task.detached(priority: .userInitiated) {
            let stage = "/var/cache/minis-aojit/bundled"
            var code: Int32 = -1
            var output = ""
            do {
                try RootfsManager.shared.stageFiles(from: bundled, toLinuxDir: stage)
                // rm from inside the guest so meta.db drops the staged files too.
                let result = ISHShellExecutor.executeCommandSync(
                    "sh \(stage)/restore.sh \(stage) \(packages) 2>&1; rc=$?; rm -rf \(stage); exit $rc",
                    timeout: 900, lineCallback: nil)
                code = result.exitCode
                output = result.output
            } catch {
                output = error.localizedDescription
            }
            let tail = output.split(separator: "\n").suffix(3).joined(separator: "\n")
            await MainActor.run {
                self.fixing = nil
                switch code {
                case 0: self.fixNotice = AppLocalized("Restored \(target). Commands started from now on use AOJIT.")
                case 1: self.fixNotice = AppLocalized("\(target) is already installed.")
                case 11: self.fixError = AppLocalized("Nothing was changed: the installed build could not be downloaded as a rollback (offline, or the repository has another build). Try again online.")
                case 12: self.fixError = AppLocalized("Nothing was changed: the dry run would also change other packages.\n\(tail)")
                case 13: self.fixError = AppLocalized("The install failed and was rolled back to the previous build. Nothing else was changed.\n\(tail)")
                case 14: self.fixError = AppLocalized("The install and the rollback both failed. The previous packages are kept: run “apk add /var/cache/minis-aojit/rollback/*.apk” in the terminal.\n\(tail)")
                default: self.fixError = AppLocalized("Restoring \(target) failed: \(tail)")
                }
                self.refresh()
            }
        }
    }
}

/// Section shown in Rootfs Management (the Shell Container screen).
struct AOJITSettingsSection: View {
    @StateObject private var model = AOJITSettingsModel()
    /// The module whose Fix is waiting for the user to confirm it.
    @State private var pendingFix: AOJITImage?
    /// The core module whose restore is waiting for the user to confirm it.
    @State private var pendingRestore: AOJITImage?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) })) {
                Label("AOJIT Optimization", systemImage: "bolt.horizontal.circle")
            }
            if model.enabled {
                ForEach(AOJITImage.catalog) { image in
                    row(image)
                }
                if let error = model.fixError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if let notice = model.fixNotice {
                    Text(notice).font(.caption).foregroundStyle(.green)
                }
            }
        } header: {
            Text("AOJIT")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Runs JIT code recorded and compiled ahead of time for the libraries below, instead of emulating them instruction by instruction. Shell pipelines typically run 2–4× faster. Applies to commands started after switching.")
                // [T-aojit-family]
                Text("Each library has one image, recorded from the build listed: that build runs at full speed. Other versions of the same library still run the code that did not change from the image and emulate the rest, so they get part of the gain.")
                if !model.enabled {
                    Text("Covers: \(AOJITImage.catalog.map(\.name).joined(separator: ", "))")
                }
            }
        }
        .onAppear { if model.enabled { model.refresh() } }
        // [T-aojit-fix-confirm] Fix runs `apk add <pkg>=<version>` in the
        // user's container, which can replace (even downgrade) an installed
        // package. Say exactly what will be installed and let the user confirm.
        .confirmationDialog(
            pendingFix.map { AppLocalized("Install \($0.build.package)?") } ?? "",
            isPresented: Binding(get: { pendingFix != nil }, set: { if !$0 { pendingFix = nil } }),
            titleVisibility: .visible,
            presenting: pendingFix
        ) { image in
            Button("Install \(image.build.package)") { model.fix(image) }
            Button("Cancel", role: .cancel) {}
        } message: { image in
            Text("Runs “apk add \(image.apkSpec ?? "")” in the Shell Container. If another version of \(image.name) is installed, it is replaced with this one, which may be older. Other packages are not changed.")
        }
        // [T-aojit-restore] Plan B for a core package: a warning, not a plain
        // confirmation. The destructive button is the only way to start it.
        .alert(
            pendingRestore.map { AppLocalized("Restore \($0.build.package)?") } ?? "",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            presenting: pendingRestore
        ) { image in
            Button("Restore", role: .destructive) { model.restore(image) }
            Button("Cancel", role: .cancel) {}
        } message: { image in
            Text(image.coreRole ?? "") + Text(verbatim: "\n\n")
                + Text("This is a core system package: if it breaks, no program in the Shell Container can start. Minis first downloads the installed build for a rollback and does a dry run, stops without changing anything if other packages would be affected, and rolls back if the install fails. Back up files you cannot lose before continuing. The next apk upgrade may replace the restored build again.")
        }
    }

    @ViewBuilder
    private func row(_ image: AOJITImage) -> some View {
        let state = model.states[image.id] ?? .checking
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: image.name).font(.subheadline.weight(.semibold))
                Spacer()
                stateBadge(image)
            }
            Text(image.binaries).font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(image.affects).font(.caption).foregroundStyle(.secondary)
            Text("Image recorded from \(image.build.package)").font(.caption2).foregroundStyle(.tertiary)
            // [T-aojit-family] What the installed file gets from the image.
            switch state {
            case .matched:
                Text("Full speed: this is the recorded build.").font(.caption2).foregroundStyle(.secondary)
            case .family(let file):
                Text("Another version is installed (\(file)): code unchanged since \(image.build.package) runs from the image, the rest is emulated.")
                    .font(.caption2).foregroundStyle(.secondary)
            case .mismatch:
                Text("The installed file is not a version this image can serve, so it runs without AOJIT.")
                    .font(.caption2).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
            if let c = model.runtime.coverage(for: image), c.blocks > 0 {
                Text("AOT coverage: \(Self.percent(c.hits, of: c.blocks)) of \(c.blocks) blocks").font(.caption2).foregroundStyle(.tertiary)
                if c.moved > 0 {
                    Text("\(c.moved) of them reused from another version by content").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            // Plan B only when the installed file is not in the family at all.
            if !image.restorePackages.isEmpty, case .mismatch = state {
                Text("You can put back the build bundled with Minis.")
                    .font(.caption2).foregroundStyle(.secondary)
                Button(role: .destructive) {
                    pendingRestore = image
                } label: {
                    if model.fixing == image.id {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Restoring…") }
                    } else {
                        Text("Restore bundled \(image.build.package)")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.fixing != nil)
            }
            if image.apkSpec != nil, needsFix(image) {
                Button {
                    pendingFix = image
                } label: {
                    if model.fixing == image.id {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Installing…") }
                    } else if case .family = state {
                        Text("Install \(image.build.package) for full speed")
                    } else {
                        Text("Fix: install \(image.build.package)")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.fixing != nil)
            }
        }
        .padding(.vertical, 2)
    }

    /// "87%", never "100%" unless every block hit, never "0%" if any did.
    static func percent(_ part: Int, of whole: Int) -> String {
        guard whole > 0 else { return "0%" }
        var p = Int((Double(part) / Double(whole) * 100).rounded())
        if part < whole { p = min(p, 99) }
        if part > 0 { p = max(p, 1) }
        return "\(p)%"
    }

    private func needsFix(_ image: AOJITImage) -> Bool {
        switch model.states[image.id] {
        case .notInstalled, .mismatch, .family: return true
        default: return false
        }
    }

    @ViewBuilder
    private func stateBadge(_ image: AOJITImage) -> some View {
        if model.runtime.rejected.contains(image.recordedPath) {
            badge("Rejected", color: .red)
        } else {
            switch model.states[image.id] ?? .checking {
            case .checking: ProgressView().controlSize(.mini)
            case .matched: badge("Ready", color: .green)
            case .family: badge("Partial", color: .blue)
            case .notInstalled: badge("Not installed", color: .secondary)
            case .mismatch: badge("No image", color: .orange)
            }
        }
    }

    private func badge(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}
