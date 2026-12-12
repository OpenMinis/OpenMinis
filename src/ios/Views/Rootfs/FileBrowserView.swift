//
//  FileBrowserView.swift
//  MinisApp
//
//  File browser for exploring and exporting files from the rootfs
//

import SwiftUI
#if os(iOS)
import UIKit
import QuickLook
import WebKit
#endif
import FileProvider

enum FileSortKey: String, CaseIterable, Identifiable {
    case name
    case modified
    case size
    case kind

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        case .size: return "Size"
        case .kind: return "Kind"
        }
    }
}

// The browser's views are iOS's; the Mac draws its own over the same view
// model (src/macos/FileBrowser, task Y2).
#if os(iOS)
struct FileBrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: FileBrowserViewModel
    @AppStorage("fileBrowser.sortKey") private var sortKeyRaw: String = FileSortKey.name.rawValue
    @AppStorage("fileBrowser.sortAscending") private var sortAscending: Bool = true
    @AppStorage("fileBrowser.foldersFirst") private var foldersFirst: Bool = true
    /// Show files whose name starts with `.` (and macOS-flagged hidden
    /// items). Off by default so the listing matches typical Unix `ls`
    /// behaviour; persisted across app launches via UserDefaults.
    /// (T-hidden-files 74b70818)
    @AppStorage("fileBrowser.showHidden") private var showHidden: Bool = false
    @State private var exportingFile: FileItem?
    @State private var showExportSheet = false
    @State private var previewingFile: FileItem?
    @State private var showImportPicker = false
    @State private var itemToDelete: FileItem?
    @State private var moveOrCopyItem: FileItem?
    @State private var moveOrCopyMode: MoveOrCopyMode = .move
    @State private var successMessage = ""
    @State private var showSuccess = false
    /// Lightweight "Copied" toast for Copy Absolute Path. Separate from
    /// `showSuccess` (which drives a blocking .alert for move/copy-to); this
    /// is a self-dismissing capsule. [T-ios-copy-abs-path-copied-toast]
    @State private var copiedToast = false
    /// [T-browser-download-ux-v2] Filename to scroll to and briefly highlight
    /// after the first listing loads (downloads panel "Show in Files").
    private let highlightFileName: String?
    @State private var highlightActive = false
    @State private var didLocateHighlight = false

    enum MoveOrCopyMode { case move, copy }

    init(rootPath: URL? = nil, initialPath: URL? = nil, rootLabel: String? = nil,
         highlightFileName: String? = nil) {
        let path = rootPath ?? RootfsManager.shared.rootfsPath
        self.highlightFileName = highlightFileName
        _viewModel = StateObject(wrappedValue: FileBrowserViewModel(rootPath: path, initialPath: initialPath, rootLabel: rootLabel))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Path breadcrumb [T-file-path-capsules]
            PathBreadcrumbBar(
                components: viewModel.pathComponents,
                canGoUp: viewModel.canGoBack,
                onUp: { viewModel.goBack() },
                onTap: { viewModel.navigateToPathComponent(at: $0) }
            )

            // File list
            if viewModel.isLoading {
                Spacer()
                ProgressView("Loading...")
                Spacer()
            } else if viewModel.items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "folder")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("Empty folder")
                        .foregroundColor(.secondary)
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(viewModel.items) { item in
                            FileBrowserRow(item: item, viewModel: viewModel, itemToDelete: $itemToDelete) {
                                if item.isDirectory {
                                    viewModel.navigateTo(item)
                                } else if item.isRemote {
                                    // [T-netmount-p2] Fetched into a local copy first.
                                    viewModel.fetchRemote(item) { previewingFile = $0 }
                                } else {
                                    previewingFile = item
                                }
                            } onExport: {
                                exportingFile = item
                                showExportSheet = true
                            } onMove: {
                                moveOrCopyItem = item
                                moveOrCopyMode = .move
                            } onCopy: {
                                moveOrCopyItem = item
                                moveOrCopyMode = .copy
                            } onCopiedPath: {
                                showCopiedToast()
                            }
                            .id(item.id)
                            // [T-browser-download-ux-v2] Transient locate
                            // highlight (downloads panel "Show in Files").
                            .listRowBackground(
                                highlightActive && item.name == highlightFileName
                                    ? Color.accentColor.opacity(0.18)
                                    : nil
                            )
                        }
                    }
                    .listStyle(.plain)
                    .onAppear { locateHighlightTarget(proxy: proxy) }
                    .onChange(of: viewModel.items.map(\.name)) { _ in
                        locateHighlightTarget(proxy: proxy)
                    }
                }
            }
        }
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.inline)
        // [T-ios-copy-abs-path-copied-toast] Self-dismissing "Copied" capsule.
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
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("Close") {
                    dismiss()
                }
            }
            // T-hidden-files a3e7f1d0: trailing toolbar collapsed to a
            // single ⋯ menu. Previously surfaced Sort / Import (+) /
            // Parent-dir (up.doc) as three separate buttons; users
            // ignored the menu icon, accidentally tapped Import while
            // trying to switch sort, etc. All functional actions now live
            // under one entry point so the chrome stays consistent with
            // the rest of the app's "... overflow" pattern.
            ToolbarItem(placement: .navigationBarTrailing) {
                moreMenu
            }
        }
        .sheet(isPresented: $showExportSheet) {
            if let file = exportingFile {
                DocumentExportView(fileURL: file.url)
            }
        }
        .alert("Error", isPresented: $viewModel.showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage)
        }
        .alert(
            "Delete \"\(itemToDelete?.name ?? "")\"?",
            isPresented: Binding(
                get: { itemToDelete != nil },
                set: { if !$0 { itemToDelete = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let item = itemToDelete {
                    viewModel.deleteItem(item)
                    itemToDelete = nil
                }
            }
            Button("Cancel", role: .cancel) { itemToDelete = nil }
        } message: {
            Text("\(itemToDelete?.formattedSize ?? "") · This action cannot be undone.")
        }
        .sheet(item: $previewingFile) { file in
            FilePreviewSheet(item: file)
        }
        .sheet(isPresented: $showImportPicker) {
            FileImportPicker { urls in
                viewModel.importFiles(urls)
            }
        }
        .sheet(item: $moveOrCopyItem) { item in
            let minisPath = viewModel.rootPath.appendingPathComponent("var/minis")
            let initial = FileManager.default.fileExists(atPath: minisPath.path) ? minisPath : nil
            NavigationStack {
                DirectoryPickerView(
                    rootPath: viewModel.rootPath,
                    rootLabel: viewModel.rootLabel,
                    initialPath: initial,
                    excludedURL: item.url,
                    title: moveOrCopyMode == .move ? "Move to…" : "Copy to…"
                ) { destinationDir in
                    let destName = viewModel.displayPath(for: destinationDir)
                    if moveOrCopyMode == .move {
                        if viewModel.moveItem(item, to: destinationDir) {
                            successMessage = "Moved \"\(item.name)\" to \(destName)"
                            showSuccess = true
                        }
                    } else {
                        if viewModel.copyItem(item, to: destinationDir) {
                            successMessage = "Copied \"\(item.name)\" to \(destName)"
                            showSuccess = true
                        }
                    }
                    moveOrCopyItem = nil
                    viewModel.loadItems()
                }
            }
        }
        .alert("Done", isPresented: $showSuccess) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(successMessage)
        }
        .modifier(SortSyncModifier(
            sortKeyRaw: sortKeyRaw,
            sortAscending: sortAscending,
            foldersFirst: foldersFirst,
            showHidden: showHidden,
            apply: syncSort
        ))
    }

    private var currentSortKey: FileSortKey {
        FileSortKey(rawValue: sortKeyRaw) ?? .name
    }

    /// Show the "Copied" toast and auto-dismiss it after ~1.5s.
    /// [T-ios-copy-abs-path-copied-toast]
    private func showCopiedToast() {
        copiedToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedToast = false
        }
    }

    /// [T-browser-download-ux-v2] Scroll to `highlightFileName` once the
    /// listing contains it, then flash the row background and let it fade.
    /// One-shot: later listing refreshes (sort changes, edits) don't re-jump.
    private func locateHighlightTarget(proxy: ScrollViewProxy) {
        guard let target = highlightFileName, !didLocateHighlight,
              let item = viewModel.items.first(where: { $0.name == target }) else { return }
        didLocateHighlight = true
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(item.id, anchor: .center)
                highlightActive = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                withAnimation(.easeOut(duration: 0.6)) { highlightActive = false }
            }
        }
    }

    private func syncSort() {
        let listingChanged = viewModel.showHidden != showHidden
        viewModel.showHidden = showHidden
        viewModel.updateSort(key: currentSortKey, ascending: sortAscending, foldersFirst: foldersFirst)
        // Toggling showHidden changes which entries appear in the listing,
        // not just the sort order — reload from disk so newly-included /
        // newly-excluded dotfiles surface immediately.
        if listingChanged {
            viewModel.loadItems()
        }
    }

    /// Trailing-toolbar `⋯` menu. Holds every functional action so the
    /// toolbar stays at one entry point. Order: navigation (go-to-parent
    /// when applicable) → create/import → display options (sort, hidden
    /// files). T-hidden-files a3e7f1d0.
    private var moreMenu: some View {
        Menu {
            if viewModel.canGoBack {
                Button {
                    viewModel.goBack()
                } label: {
                    Label("Go to Parent Folder", systemImage: "arrow.up.doc")
                }
                Divider()
            }
            if viewModel.networkLocation == nil {  // [T-netmount-p2] read-only
                Button {
                    showImportPicker = true
                } label: {
                    Label("Import File", systemImage: "plus")
                }
                Divider()
            }
            Picker(selection: $sortKeyRaw) {
                ForEach(FileSortKey.allCases) { key in
                    Text(key.label).tag(key.rawValue)
                }
            } label: {
                Text("Sort By")
            }
            Button {
                sortAscending.toggle()
            } label: {
                Label(
                    sortAscending ? "Ascending" : "Descending",
                    systemImage: sortAscending ? "arrow.up" : "arrow.down"
                )
            }
            Toggle(isOn: $foldersFirst) {
                Label("Folders First", systemImage: "folder")
            }
            Toggle(isOn: $showHidden) {
                Label(
                    showHidden ? "Hide Hidden Files" : "Show Hidden Files",
                    systemImage: showHidden ? "eye.slash" : "eye"
                )
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }
}

private struct SortSyncModifier: ViewModifier {
    let sortKeyRaw: String
    let sortAscending: Bool
    let foldersFirst: Bool
    let showHidden: Bool
    let apply: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: apply)
            .onChange(of: sortKeyRaw) { _ in apply() }
            .onChange(of: sortAscending) { _ in apply() }
            .onChange(of: foldersFirst) { _ in apply() }
            .onChange(of: showHidden) { _ in apply() }
    }
}

// MARK: - File Preview

private enum RichPreviewKind {
    case markdown
    case html
    case text
    case quickLook
    case info
}

private func richPreviewKind(for item: FileItem) -> RichPreviewKind {
    if item.isDirectory { return .info }
    let url = item.isSymlink ? item.url.resolvingSymlinksInPath() : item.url
    let ext = url.pathExtension.lowercased()
    switch ext {
    case "md", "markdown", "mdown", "mkd":
        return .markdown
    case "html", "htm", "xhtml":
        return .html
    case "txt", "log", "json", "xml", "yaml", "yml", "toml", "ini", "conf", "cfg",
         "sh", "bash", "zsh", "fish", "py", "rb", "js", "mjs", "cjs", "ts", "tsx",
         "jsx", "swift", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm",
         "go", "rs", "java", "kt", "kts", "gradle", "groovy", "scala", "clj",
         "php", "pl", "lua", "r", "sql", "css", "scss", "less", "vue", "svelte",
         "dart", "ex", "exs", "erl", "hs", "ml", "fs", "fsx", "csv", "tsv",
         "env", "dockerfile", "makefile", "mk", "cmake", "patch", "diff":
        return .text
    default:
        // Files with no extension often are text (Dockerfile, Makefile, README, LICENSE).
        if ext.isEmpty {
            let name = url.lastPathComponent.lowercased()
            if ["dockerfile", "makefile", "readme", "license", "licence",
                "changelog", "authors", "copying", "notice", "todo"].contains(name) {
                return .text
            }
        }
        if QLPreviewController.canPreview(url as NSURL) {
            return .quickLook
        }
        return .info
    }
}

private struct FilePreviewSheet: View {
    let item: FileItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        let resolved = item.isSymlink ? item.url.resolvingSymlinksInPath() : item.url
        switch richPreviewKind(for: item) {
        case .markdown:
            MarkdownFilePreview(url: resolved, item: item)
        case .html:
            HTMLFilePreview(url: resolved)
        case .text:
            TextFilePreview(url: resolved, item: item)
        case .quickLook:
            QuickLookPreview(url: resolved)
        case .info:
            FileInfoView(item: item)
        }
    }
}

// MARK: - Markdown preview (reuses Chat's SelectableMarkdownView)

private struct MarkdownFilePreview: View {
    let url: URL
    let item: FileItem
    @State private var loadState: LoadState = .loading
    @State private var renderMode: Mode = .rendered

    enum Mode { case rendered, source }
    enum LoadState {
        case loading
        case loaded(String)
        case failed(String)
    }

    var body: some View {
        Group {
            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let msg):
                FileLoadErrorView(item: item, message: msg)
            case .loaded(let text):
                ScrollView {
                    Group {
                        if renderMode == .rendered {
                            SelectableMarkdownView(markdown: text)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        } else {
                            Text(text)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                        }
                    }
                }
            }
        }
        .toolbar {
            if case .loaded = loadState {
                ToolbarItem(placement: .topBarLeading) {
                    // Single toggle button, NOT a segmented Picker.
                    //
                    // A `.segmented` Picker asks for the width of all its
                    // segments, but a toolbar item on iOS 26's Liquid Glass
                    // bar is laid out as one round glass button. The control
                    // got squeezed into that circular slot and drew both
                    // segments on top of each other — the reported "two
                    // overlapping, distorted icons" (screenshot
                    // /tmp/md_preview_toggle_bug.jpg), not an animation stuck
                    // mid-transition.
                    //
                    // A plain Button showing ONE icon is what a toolbar slot
                    // is shaped for, and it matches the icon-swap toggles
                    // used elsewhere in the app. The icon shows the mode you
                    // will switch TO, which is the convention for a toggle
                    // that has no separate label.
                    Button {
                        renderMode = (renderMode == .rendered) ? .source : .rendered
                    } label: {
                        Image(systemName: renderMode == .rendered
                              ? "chevron.left.forwardslash.chevron.right"
                              : "doc.richtext")
                    }
                    .accessibilityLabel(renderMode == .rendered
                                        ? Text("Show Source")
                                        : Text("Show Rendered"))
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        let url = self.url
        let result: LoadState = await Task.detached(priority: .userInitiated) {
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
                    ?? ""
                return .loaded(text)
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
        if case .loaded(let text) = result {
            // Rough pre-render formula count so we can correlate the
            // MathRenderScheduler burst log below with a specific file
            // when triaging slow previews.
            let inlineDollars = text.reduce(0) { $0 + ($1 == "$" ? 1 : 0) }
            let blockMarkers = text.components(separatedBy: "$$").count / 2
            let inlineApprox = max(0, inlineDollars - blockMarkers * 2) / 2
            AppLogger(category: "MdFilePreview").info("[MdPreview] open file=\(url.lastPathComponent) bytes=\(text.utf8.count) ~inline=\(inlineApprox) ~block=\(blockMarkers)")
        }
        await MainActor.run { self.loadState = result }
    }
}

// MARK: - HTML preview (WKWebView loading the local file)

private struct HTMLFilePreview: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.setURLSchemeHandler(BrowserUseManager.sharedMinisSchemeHandler, forURLScheme: "minis")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Plain text / source code preview

private struct TextFilePreview: View {
    let url: URL
    let item: FileItem
    @State private var loadState: MarkdownFilePreview.LoadState = .loading

    var body: some View {
        Group {
            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let msg):
                FileLoadErrorView(item: item, message: msg)
            case .loaded(let text):
                ScrollView(.vertical) {
                    Text(text.isEmpty ? " " : text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        let url = self.url
        // Cap at 2 MB for safety — large files fall through to QuickLook elsewhere.
        let result: MarkdownFilePreview.LoadState = await Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 2 * 1024 * 1024) ?? Data()
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
                    ?? ""
                return .loaded(text)
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
        await MainActor.run { self.loadState = result }
    }
}

private struct FileLoadErrorView: View {
    let item: FileItem
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("Could not read file")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

private struct FileInfoView: View {
    let item: FileItem

    private var fileAttributes: [(String, String)] {
        let fm = FileManager.default
        var rows: [(String, String)] = []
        rows.append(("Name", item.name))
        rows.append(("Size", item.formattedSize))

        let ext = item.url.pathExtension
        if !ext.isEmpty {
            rows.append(("Type", ext.uppercased()))
        }

        if let attrs = try? fm.attributesOfItem(atPath: item.url.path) {
            if let created = attrs[.creationDate] as? Date {
                rows.append(("Created", Self.dateFormatter.string(from: created)))
            }
            if let modified = attrs[.modificationDate] as? Date {
                rows.append(("Modified", Self.dateFormatter.string(from: modified)))
            }
        }

        rows.append(("Path", item.url.path))
        return rows
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: item.iconName)
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("Preview not available")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }

            Section("File Info") {
                ForEach(fileAttributes, id: \.0) { key, value in
                    HStack(alignment: .top) {
                        Text(key)
                            .foregroundStyle(.secondary)
                            .frame(width: 80, alignment: .leading)
                        Text(value)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - File Browser Row (with per-row delete confirmation)

private struct FileBrowserRow: View {
    let item: FileItem
    @ObservedObject var viewModel: FileBrowserViewModel
    @Binding var itemToDelete: FileItem?
    let onTap: () -> Void
    let onExport: () -> Void
    let onMove: () -> Void
    let onCopy: () -> Void
    /// Called after the guest path is placed on the clipboard, so the parent
    /// can show the "Copied" toast. [T-ios-copy-abs-path-copied-toast]
    var onCopiedPath: () -> Void = {}

    @State private var showAddWebApp = false

    private var isHTML: Bool {
        guard !item.isDirectory else { return false }
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    var body: some View {
        FileItemRow(item: item, onTap: onTap, onExport: onExport) { actions }
            .contextMenu { actions }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !item.isRemote {
                    Button(role: .destructive) {
                        itemToDelete = item
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            .sheet(isPresented: $showAddWebApp) {
                // The browser exposes already-resolved host URLs via
                // FileItem.url, so we hand the URL straight to the sheet
                // without going through minis:// resolution.
                WebAppAddToHomeSheet(htmlURL: item.url, sourceSessionId: nil)
            }
    }

    /// The row's actions: the long-press menu, and the same list behind the
    /// row's "More" (ellipsis) button. [T-file-row-polish]
    @ViewBuilder
    private var actions: some View {
        Button {
            // [T-ios-file-context-copy-abs-path] Copy the file's guest
            // absolute path (e.g. /var/minis/workspace/.../L3_0001.png)
            // to the system clipboard. displayPath() is the same
            // host-URL → guest-path mapping the breadcrumb uses, so we
            // reuse it instead of reconstructing the path by hand.
            UIPasteboard.general.string = viewModel.displayPath(for: item.url)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onCopiedPath()
        } label: {
            Label(AppLocalized("Copy Absolute Path"), systemImage: "document.on.clipboard")
        }
        // [T-netmount-p2] A network disk is read-only, and its files
        // have no local URL to copy, move, export or open as a WebApp.
        if !item.isRemote {
            Button { onCopy() } label: {
                Label("Copy to…", systemImage: "doc.on.doc")
            }
            Button { onMove() } label: {
                Label("Move to…", systemImage: "folder")
            }
            Divider()
            if !item.isDirectory {
                Button { onExport() } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                if isHTML {
                    // WebApp entry point — file browser surfaces both
                    // shared and mounted folders, so this single hook
                    // covers two of the three required entry points.
                    Button {
                        showAddWebApp = true
                    } label: {
                        Label("Add to Home Screen", systemImage: "rectangle.stack.badge.plus")
                    }
                }
            }
            Button(role: .destructive) {
                itemToDelete = item
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

// MARK: - File Item Row

/// One row of the file browser. [T-file-row-polish] Laid out like Minis's
/// other lists: a tinted rounded-square icon in the file type's color, the
/// name over a caption line, and on the trailing edge either a chevron
/// (folders) or two round buttons (files) - "More", the same actions as the
/// long-press menu made discoverable, and Export.
struct FileItemRow<Actions: View>: View {
    let item: FileItem
    let onTap: () -> Void
    let onExport: () -> Void
    @ViewBuilder let actions: () -> Actions

    /// Icon tile edge (pt) and the hit size of each trailing button.
    static var iconSize: CGFloat { 34 }
    static var buttonHitSize: CGFloat { 44 }

    var body: some View {
        HStack(spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    if !item.isDirectory {
                        Text(item.formattedSize)
                    }
                    if item.modificationDate != nil {
                        if !item.isDirectory {
                            Text("·")
                        }
                        Text(item.formattedDate)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            // The separator starts under the name, not under the icon.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }

            Spacer(minLength: 8)

            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            } else {
                HStack(spacing: 0) {
                    Menu { actions() } label: {
                        roundButtonLabel("ellipsis")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .accessibilityLabel(AppLocalized("More"))

                    // A network-disk file has no local copy to export (the
                    // long-press menu leaves Export out for it too).
                    if !item.isRemote {
                        Button(action: onExport) {
                            roundButtonLabel("square.and.arrow.up")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(AppLocalized("Export"))
                    }
                }
                // Pull the 44pt hit areas into the row's trailing inset so the
                // visible circles line up with the folders' chevrons.
                .padding(.trailing, -7)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
    }

    private var icon: some View {
        let kind = item.iconKind
        return Image(systemName: kind.symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(kind.tint)
            .frame(width: Self.iconSize, height: Self.iconSize)
            .background(
                kind.tint.opacity(0.15),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(alignment: .bottomTrailing) {
                if item.isSymlink {
                    Image(systemName: "arrow.turn.right.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 15, height: 15)
                        .background(Color.orange, in: Circle())
                        .overlay(Circle().stroke(Color(UIColor.systemBackground), lineWidth: 1.5))
                        .offset(x: 4, y: 4)
                }
            }
    }

    /// A round, lightly filled button face; the hit area stays 44x44.
    private func roundButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.subheadline.weight(.medium))
            // Color.secondary, not the hierarchical `.secondary`: inside a
            // borderless button the latter resolves against the button's
            // tint and the glyph comes out accent-blue.
            .foregroundStyle(Color.secondary)
            .frame(width: 30, height: 30)
            .background(Color(UIColor.tertiarySystemFill), in: Circle())
            .frame(width: Self.buttonHitSize, height: Self.buttonHitSize)
            .contentShape(Rectangle())
    }
}

// MARK: - Document Export View

/// [T-file-browser-export-share-sheet] Presents the SYSTEM share sheet for a
/// file, so the user chooses what to do (Save to Files, AirDrop, open in
/// another app, …) rather than being forced straight into the Files "save to"
/// picker. Previously this used `UIDocumentPickerViewController(forExporting:)`,
/// which can ONLY save to Files — the reported "分享按钮实际是保存" behavior.
///
/// The source lives on the rootfs/fakefs, which isn't a stable URL the share
/// extensions can read, so we stage a copy in tmp first (mirrors the old
/// export path), then hand it to `UIActivityViewController` (reusing
/// `MinisShareSheet.sanitizedShareURL` for the ShareKit UTI crash mitigation).
struct DocumentExportView: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Stage a stable copy in tmp so the share target can read it.
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileURL.lastPathComponent)
        try? FileManager.default.removeItem(at: staged)
        try? FileManager.default.copyItem(at: fileURL, to: staged)
        let shareURL = MinisShareSheet.sanitizedShareURL(staged) ?? staged
        return UIActivityViewController(activityItems: [shareURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#endif

// MARK: - View Model

class FileBrowserViewModel: ObservableObject {
    @Published var items: [FileItem] = []
    @Published var isLoading = false
    @Published var showError = false
    @Published var errorMessage = ""
    @Published var pathComponents: [String] = []

    var sortKey: FileSortKey = .name
    var sortAscending: Bool = true
    var foldersFirst: Bool = true
    /// When false, entries whose name starts with `.` are hidden from the
    /// listing (Unix convention). Toggled by the Settings entry in the
    /// sort menu; persisted by the SwiftUI side via `@AppStorage`.
    var showHidden: Bool = false
    private var rawItems: [FileItem] = []

    let rootPath: URL
    let rootLabel: String
    private var currentPath: URL
    private var pathHistory: [URL] = []

    var canGoBack: Bool {
        currentPath.path != rootPath.path
    }

    init(rootPath: URL, initialPath: URL? = nil, rootLabel: String? = nil) {
        // Use standardized (not resolvingSymlinks) to normalize trailing slashes etc.
        self.rootPath = rootPath.standardized
        self.rootLabel = rootLabel ?? rootPath.lastPathComponent
        if let initialPath = initialPath?.standardized,
           initialPath.path.hasPrefix(self.rootPath.path) {
            self.currentPath = initialPath
        } else {
            self.currentPath = self.rootPath
        }
        updatePathComponents()
        loadItems()
    }

    // MARK: Network disks [T-netmount-p2]

    /// The network disk (and the path inside it) being browsed, if any. Its
    /// folder in the rootfs is only an empty mount point, so it is listed
    /// through the mount's Go object instead of FileManager.
    var networkLocation: (entry: NetworkMountEntry, path: String)? {
        Self.networkLocation(forHostURL: currentPath)
    }

    static func networkLocation(forHostURL url: URL) -> (entry: NetworkMountEntry, path: String)? {
        let base = RootfsManager.shared.dataPath.standardized.path + "/var/minis/mounts/"
        let p = url.standardized.path
        guard p.hasPrefix(base) else { return nil }
        guard case .remote(let entry, let inner) = NetworkMountRoute.route(forGuestPath: "/var/minis/mounts/" + p.dropFirst(base.count)) else {
            return nil
        }
        return (entry, inner)
    }

    private func loadNetworkItems(_ loc: (entry: NetworkMountEntry, path: String)) {
        let dir = currentPath
        let showHiddenLocal = showHidden
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = NetworkMountIO.list(loc.entry, path: loc.path)
            let status = NetworkMountIO.status(loc.entry)
            DispatchQueue.main.async {
                guard let self, self.currentPath == dir else { return }
                switch result {
                case .success(let list):
                    self.rawItems = list.compactMap { it in
                        if !showHiddenLocal && it.name.hasPrefix(".") { return nil }
                        return FileItem(remoteURL: dir.appendingPathComponent(it.name), isDirectory: it.isDir,
                                        size: it.size, modificationDate: it.mtime)
                    }
                    self.applySort()
                case .failure(let f):
                    self.rawItems = []
                    self.applySort()
                    self.errorMessage = Self.networkErrorMessage(loc.entry, f, status)
                    self.showError = true
                }
                self.isLoading = false
            }
        }
    }

    static func networkErrorMessage(_ entry: NetworkMountEntry, _ f: NetworkMountFailure, _ status: NetworkMountStatus?) -> String {
        let detail = (status?.lastError.isEmpty == false ? status?.lastError : nil) ?? f.message
        let base: String
        switch (status?.state, f.cause) {
        case ("auth-failed", _), (_, "auth"):
            base = String(format: AppLocalized("“%@” rejected the login. Update it in Settings › Mount External Folders."), entry.name)
        case (_, "certificate"):
            base = String(format: AppLocalized("“%@” presented a certificate that isn't trusted. Check it in Settings › Mount External Folders."), entry.name)
        case ("offline", _):
            base = String(format: AppLocalized("“%@” is offline."), entry.name)
        default:
            base = String(format: AppLocalized("“%@” couldn't be read."), entry.name)
        }
        return detail.isEmpty ? base : base + "\n" + detail
    }

    /// Opens a network file: copies it into the cache, then hands back a
    /// local item to preview.
    func fetchRemote(_ item: FileItem, completion: @escaping (FileItem) -> Void) {
        guard let loc = Self.networkLocation(forHostURL: item.url) else { return }
        isLoading = true
        Task { @MainActor [weak self] in
            let copy = await AIChatViewModel.localCopyOfNetworkFile(loc.entry, path: loc.path,
                                                                   toolPath: "/var/minis/mounts/\(loc.entry.name)\(loc.path)",
                                                                   limit: Self.networkPreviewLimit)
            guard let self else { return }
            self.isLoading = false
            if let url = copy.url, let local = FileItem(url: url) {
                completion(local)
            } else {
                self.errorMessage = copy.error.map { $0.replacingOccurrences(of: "Error: ", with: "") }
                    ?? AppLocalized("The file couldn't be opened.")
                self.showError = true
            }
        }
    }

    static let networkPreviewLimit = 64 << 20

    func loadItems() {
        isLoading = true
        if let loc = networkLocation {
            loadNetworkItems(loc)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            do {
                // Resolve symlinks so contentsOfDirectory works on bind-mounted dirs
                // (e.g. /var/minis/attachments -> Library/MinisChat/...)
                let resolvedPath = self.currentPath.resolvingSymlinksInPath()
                // Note: we deliberately do NOT bulk-prefetch iCloud placeholder
                // files here. A large iCloud folder could contain thousands of
                // files, and kicking off that many simultaneous downloads just
                // to display file sizes is a bandwidth/storage hazard. Files
                // are downloaded on demand when the user opens them.
                // Drop FileManager's `.skipsHiddenFiles` option: it filters by
                // the macOS hidden flag AND dotfiles together, with no
                // user-toggleable override. The "Show Hidden Files" toggle
                // owns this decision now — we pull the full directory and
                // filter dotfiles ourselves when `showHidden == false`.
                let contents = try FileManager.default.contentsOfDirectory(
                    at: resolvedPath,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: []
                )

                let showHiddenLocal = self.showHidden
                let fileItems = contents.compactMap { url -> FileItem? in
                    if !showHiddenLocal && url.lastPathComponent.hasPrefix(".") {
                        return nil
                    }
                    return FileItem(url: url)
                }

                DispatchQueue.main.async {
                    self.rawItems = fileItems
                    self.applySort()
                    self.isLoading = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = error.localizedDescription
                    self.showError = true
                    self.isLoading = false
                }
            }
        }
    }

    func updateSort(key: FileSortKey, ascending: Bool, foldersFirst: Bool) {
        self.sortKey = key
        self.sortAscending = ascending
        self.foldersFirst = foldersFirst
        applySort()
    }

    func applySort() {
        let key = sortKey
        let ascending = sortAscending
        let foldersFirst = self.foldersFirst
        items = rawItems.sorted { a, b in
            if foldersFirst, a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let order: ComparisonResult
            switch key {
            case .name:
                order = a.name.localizedCaseInsensitiveCompare(b.name)
            case .modified:
                let da = a.modificationDate ?? .distantPast
                let db = b.modificationDate ?? .distantPast
                order = da == db ? a.name.localizedCaseInsensitiveCompare(b.name)
                                 : (da < db ? .orderedAscending : .orderedDescending)
            case .size:
                if a.size == b.size {
                    order = a.name.localizedCaseInsensitiveCompare(b.name)
                } else {
                    order = a.size < b.size ? .orderedAscending : .orderedDescending
                }
            case .kind:
                let ka = a.isDirectory ? "" : a.url.pathExtension.lowercased()
                let kb = b.isDirectory ? "" : b.url.pathExtension.lowercased()
                if ka == kb {
                    order = a.name.localizedCaseInsensitiveCompare(b.name)
                } else {
                    order = ka.localizedCaseInsensitiveCompare(kb)
                }
            }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    func deleteItem(_ item: FileItem) {
        let fm = FileManager.default
        // Use the path relative to currentPath to ensure we hit the right file
        // in case the URL was resolved differently.
        let logicalURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
        let logicalLinux = linuxPath(for: logicalURL)
        // [T-filebrowser-delete-symlink-target] Deleting a symlink used to also
        // delete what it pointed to. Every bind mount is a symlink in data/, so
        // deleting the row of a writable external mount under
        // /var/minis/mounts erased the user's real folder in the Files app
        // (and /var/minis/shared etc. the same way). A symlink now loses only
        // the link, and the mount points themselves cannot be deleted here.
        let action = FileBrowserDeletePolicy.action(linuxPath: logicalLinux, isSymlink: item.isSymlink)
        if action == .refuseMountPoint {
            errorMessage = String(format: String(localized: "\"%@\" is a folder Minis mounts here, so it can't be deleted from the file browser. Nothing was deleted. To remove an external folder, use Settings › Mount External Folders."), item.name)
            showError = true
            return
        }
        do {
            let removedURL: URL
            if action == .deleteLinkOnly {
                // removeItem does not follow the final symlink, so this removes
                // the link itself. MountedFolderCoordinator is not used: its
                // mount checks resolve the path, i.e. would look at the target.
                // A link that lives inside an external mount still honours that
                // mount's read-only flag, checked on its (real) parent folder.
                if logicalLinux == nil {
                    try MountedFolderCoordinator.requireWritable(logicalURL.deletingLastPathComponent())
                }
                try fm.removeItem(at: logicalURL)
                removedURL = logicalURL
            } else if fm.fileExists(atPath: logicalURL.path) {
                try MountedFolderCoordinator.remove(at: logicalURL)
                removedURL = logicalURL
            } else {
                try MountedFolderCoordinator.remove(at: item.url)
                removedURL = item.url
            }
            if let linux = linuxPath(for: removedURL) {
                RootfsManager.shared.removeFakefsPath(linux)
                // If the deleted file lived under one of the FileProvider-exposed
                // trees (/var/minis/{shared,skills,memory}/...), the Files app has
                // a cached enumeration of the parent folder that is now stale.
                // The underlying storage is a bind mount into the App Group
                // container, so the file is already gone from disk — we just need
                // to tell the FileProvider to re-enumerate the parent.
                Self.signalFileProviderParent(forLinuxPath: linux)
            }
            // iCloud Sync: if the removed file lives under a session's
            // workspace tree (Library/MinisChat/minis/<sid>/...), queue
            // a SessionFile cloud-delete so peers stop seeing it.
            Self.queueSessionFileCloudDelete(forRemovedURL: removedURL)
            loadItems()
        } catch {
            errorMessage = "Cannot delete \"\(item.name)\": \(error.localizedDescription)"
            showError = true
        }
    }

    /// Maps a Linux path under `/var/minis/{shared,skills,memory}/...` to the
    /// parent-folder identifier used by the FileProvider extension, and asks the
    /// system to re-enumerate that folder so the Files app drops the stale entry.
    /// Linux paths outside those three trees are not exposed by the FileProvider
    /// and are skipped.
    private static let fileProviderExposedRoots: [String: NSFileProviderItemIdentifier] = [
        "/var/minis/shared":  NSFileProviderItemIdentifier("shared"),
        "/var/minis/skills":  NSFileProviderItemIdentifier("skills"),
        "/var/minis/memory":  NSFileProviderItemIdentifier("memory"),
    ]

    private static func signalFileProviderParent(forLinuxPath linux: String) {
        var parentID: NSFileProviderItemIdentifier? = nil
        for (linuxRoot, rootID) in fileProviderExposedRoots {
            // Exact match: deleting the top-level folder itself signals the root.
            if linux == linuxRoot {
                parentID = .rootContainer
                break
            }
            let prefix = linuxRoot + "/"
            guard linux.hasPrefix(prefix) else { continue }
            let relative = String(linux.dropFirst(prefix.count))
            // Derive the parent directory inside the exposed tree.
            let parentRelative = (relative as NSString).deletingLastPathComponent
            if parentRelative.isEmpty {
                // File sits directly under the exposed root (e.g. shared/foo.txt)
                parentID = rootID
            } else {
                // File sits in a nested folder (e.g. shared/sub/foo.txt)
                parentID = NSFileProviderItemIdentifier("\(rootID.rawValue)/\(parentRelative)")
            }
            break
        }
        guard let targetID = parentID else { return }

        let domainIdentifier = NSFileProviderDomainIdentifier("com.openminis.app.files")
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            guard let domain = domains.first(where: { $0.identifier == domainIdentifier }) else {
                return
            }
            NSFileProviderManager(for: domain)?.signalEnumerator(for: targetID) { _ in }
        }
    }

    /// If `removedURL` lives inside a session's per-session minis directory
    /// (`Library/MinisChat/minis/<sid>/<subdir>/<rel>`), queue a SessionFile
    /// cloud-delete so peer devices stop seeing the file. Silent when the URL
    /// is outside any session tree (e.g. shared/skills/memory deletes — those
    /// are not SessionFile-scoped) or when sync isn't configured.
    private static func queueSessionFileCloudDelete(forRemovedURL removedURL: URL) {
        let baseURL = ChatStore.shared.minisBaseURL
            .resolvingSymlinksInPath().standardized
        let removed = removedURL.resolvingSymlinksInPath().standardized
        let basePath = baseURL.path
        let removedPath = removed.path
        let prefix = basePath + "/"
        guard removedPath.hasPrefix(prefix) else { return }

        let after = String(removedPath.dropFirst(prefix.count))
        // Layout: "<sid>/<subdir>/<rest>". Need at least sid + subdir + 1
        // path component to constitute a SessionFile recordId.
        let parts = after.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return }
        let sid = String(parts[0])
        let rel = String(parts[1])
        guard !sid.isEmpty, !rel.isEmpty else { return }

        // Only the session-scoped subdirs are SessionFiles. Filter early
        // so global trees (memory/skills/shared) and stray dirs don't
        // produce phantom cloud deletes.
        let firstSlash = rel.firstIndex(of: "/")
        let subdir: String = firstSlash.map { String(rel[..<$0]) } ?? rel
        let scoped: Set<String> = ["workspace", "attachments", "browser", "offloads"]
        guard scoped.contains(subdir) else { return }

        let traceLogger = AppLogger(category: "SessionFileTracker")
        traceLogger.info("[SessionFileTracker] FileBrowser delete → cloud delete queued: sid=\(sid.prefix(8)) rel=\(rel.prefix(80))")
        Task.detached(priority: .utility) {
            await ChatStore.shared.markSessionFileForCloudDeletion(
                sessionId: sid, relPath: rel)
            // Drain any tracker entry for the same path so a stale
            // upsert event recorded just before the user-driven delete
            // doesn't race the explicit op=delete row we just queued.
            _ = await SessionFileChangeTracker.shared.drainSession(sid)
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend() }
            }
        }
    }

    /// Emit an `[FPSyncTrace]` line describing a host-filesystem write/copy/move
    /// that lands inside one of the three FileProvider-exposed roots
    /// (shared/skills/memory). Stays silent for writes outside those trees so
    /// the log doesn't get noisy when the user is just browsing the rootfs.
    /// Filenames are deliberately omitted — only structural info is logged.
    static func tracePotentialFPWrite(op: String, destURL: URL, srcURL: URL? = nil) {
        let fm = FileManager.default
        let dest = destURL.resolvingSymlinksInPath().standardized.path
        let roots: [(String, URL)] = [
            ("shared", AIChatViewModel.minisSharedPersistentDir),
            ("skills", AIChatViewModel.minisSkillsPersistentDir),
            ("memory", AIChatViewModel.minisMemoryPersistentDir),
        ]
        for (key, rootURL) in roots {
            let rootPath = rootURL.resolvingSymlinksInPath().standardized.path
            guard dest == rootPath || dest.hasPrefix(rootPath + "/") else { continue }
            let depth: Int = {
                if dest == rootPath { return 0 }
                let rel = String(dest.dropFirst(rootPath.count + 1))
                return rel.split(separator: "/").count
            }()
            let exists = fm.fileExists(atPath: dest)
            let size = (try? fm.attributesOfItem(atPath: dest)[.size] as? UInt64) ?? 0
            AppLogger(category: "FPSyncTrace").info("[FPSyncTrace] FileBrowser op=\(op) root=\(key) depth=\(depth) bytes=\(size) exists=\(exists)")
            return
        }
    }

    @discardableResult
    func moveItem(_ item: FileItem, to destinationDir: URL) -> Bool {
        let fm = FileManager.default
        let resolvedDest = destinationDir.resolvingSymlinksInPath()
        let destURL = resolvedDest.appendingPathComponent(item.name)
        do {
            if fm.fileExists(atPath: destURL.path) {
                errorMessage = "A file named \"\(item.name)\" already exists in the destination."
                showError = true
                return false
            }
            let srcURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
            try MountedFolderCoordinator.move(from: srcURL, to: destURL)
            if let srcLinux = linuxPath(for: srcURL) {
                RootfsManager.shared.removeFakefsPath(srcLinux)
            }
            RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
            Self.tracePotentialFPWrite(op: "move", destURL: destURL, srcURL: srcURL)
            loadItems()
            return true
        } catch {
            errorMessage = "Cannot move \"\(item.name)\": \(error.localizedDescription)"
            showError = true
            return false
        }
    }

    @discardableResult
    func copyItem(_ item: FileItem, to destinationDir: URL) -> Bool {
        let fm = FileManager.default
        let resolvedDest = destinationDir.resolvingSymlinksInPath()
        let destURL = resolvedDest.appendingPathComponent(item.name)
        do {
            if fm.fileExists(atPath: destURL.path) {
                errorMessage = "A file named \"\(item.name)\" already exists in the destination."
                showError = true
                return false
            }
            let srcURL = currentPath.resolvingSymlinksInPath().appendingPathComponent(item.name)
            try MountedFolderCoordinator.copy(from: srcURL, to: destURL)
            RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
            Self.tracePotentialFPWrite(op: "copy", destURL: destURL, srcURL: srcURL)
            loadItems()
            return true
        } catch {
            errorMessage = "Cannot copy \"\(item.name)\": \(error.localizedDescription)"
            showError = true
            return false
        }
    }

    func displayPath(for url: URL) -> String {
        // [T-ios-copy-abs-path-varminis-rooted] Primary path: reconstruct the
        // guest path from `currentPath` (the LOGICAL, un-symlink-resolved
        // directory we're browsing, e.g. `.../data/var/minis/browser`) + the
        // item's filename, relative to `rootPath`.
        //
        // Why this is the reliable source: `loadItems()` lists
        // `currentPath.resolvingSymlinksInPath()`, so each `item.url` is already
        // symlink-RESOLVED. For a bind-mounted subdir like `/var/minis/browser`
        // (an APFS symlink → `.../Library/MinisChat/minis/<sid>/browser`) the
        // resolved item URL lands OUTSIDE the rootfs `data/` tree, so BOTH the
        // resolved-prefix and raw-prefix checks below miss and the function fell
        // through to `url.lastPathComponent` — copying just the filename
        // (`0419….jpg`) instead of `/var/minis/browser/0419….jpg`.
        // `currentPath` is never symlink-resolved (init standardizes; navigateTo
        // appends names), so `currentPath` relative to `rootPath` is always the
        // true guest directory regardless of bind mounts.
        let rawRootEarly = rootPath.standardized.path
        let curStd = currentPath.standardized.path
        if curStd == rawRootEarly || curStd.hasPrefix(rawRootEarly + "/") {
            let relDir = String(curStd.dropFirst(rawRootEarly.count))   // "" or "/var/minis/browser"
            let full = join(rootLabel, relDir)
            return join(full, url.lastPathComponent)
        }
        // [T-ios-copy-abs-path-fullpath] Fallbacks (kept for any item URL not
        // under currentPath). `item.url` is symlink-RESOLVED; compare in the
        // resolved namespace so the prefix matches.
        let rootStd = rootPath.resolvingSymlinksInPath().standardized.path
        let urlStd = url.resolvingSymlinksInPath().standardized.path
        if urlStd.hasPrefix(rootStd) {
            return join(rootLabel, String(urlStd.dropFirst(rootStd.count)))
        }
        // [T-ios-copy-abs-path-fullpath] Bind-mounted subtrees (attachments →
        // MinisChat container) resolve OUTSIDE the rootfs `data/` tree, so the
        // resolved prefix check above won't match them. Fall back to the
        // UN-resolved namespace: the listing keeps the logical `/var/minis/…`
        // path on the URL before symlink resolution would diverge.
        let rawRoot = rootPath.standardized.path
        let rawURL = url.standardized.path
        if rawURL.hasPrefix(rawRoot) {
            return join(rootLabel, String(rawURL.dropFirst(rawRoot.count)))
        }
        // Last resort: at least keep the filename rather than returning an
        // empty string. This should be unreachable for files listed here.
        return url.lastPathComponent
    }

    /// [T-ios-copy-abs-path-fullpath] Join the guest `rootLabel` with a
    /// relative remainder, collapsing the slash seam so a `rootLabel` of "/"
    /// plus a rel of "/var/minis/x" yields "/var/minis/x" (not "//var/minis/x")
    /// — important now that the result is copied to the clipboard as a real
    /// path, not just shown as a cosmetic breadcrumb.
    private func join(_ label: String, _ rel: String) -> String {
        if rel.isEmpty { return label }
        if label.hasSuffix("/") && rel.hasPrefix("/") {
            return label + rel.dropFirst()
        }
        if !label.hasSuffix("/") && !rel.hasPrefix("/") {
            return label + "/" + rel
        }
        return label + rel
    }

    func importFiles(_ urls: [URL]) {
        let fm = FileManager.default
        let destDir = currentPath.resolvingSymlinksInPath()
        var failCount = 0
        for url in urls {
            guard url.startAccessingSecurityScopedResource() else { failCount += 1; continue }
            defer { url.stopAccessingSecurityScopedResource() }
            let destURL = destDir.appendingPathComponent(url.lastPathComponent)
            do {
                if fm.fileExists(atPath: destURL.path) {
                    try MountedFolderCoordinator.remove(at: destURL)
                    if let destLinux = linuxPath(for: destURL) {
                        RootfsManager.shared.removeFakefsPath(destLinux)
                    }
                }
                try MountedFolderCoordinator.copy(from: url, to: destURL)
                RootfsManager.shared.registerSubtreeInMetaDB(hostRoot: destURL)
                Self.tracePotentialFPWrite(op: "import", destURL: destURL, srcURL: url)
            } catch {
                failCount += 1
            }
        }
        if failCount > 0 {
            errorMessage = "Failed to import \(failCount) file(s)."
            showError = true
        }
        loadItems()
    }

    /// Convert a host-filesystem URL under `rootPath` to its corresponding Linux
    /// path inside the fakefs (e.g. `.../alpine-rootfs/data/root/foo` → `/root/foo`).
    /// Returns nil when the URL is not under the fakefs `data/` tree — callers
    /// should skip meta.db updates in that case (e.g. when browsing the rootfs
    /// container directory itself, or mounted iCloud folders).
    private func linuxPath(for hostURL: URL) -> String? {
        let dataPrefix = RootfsManager.shared.dataPath.standardized.path
        let std = hostURL.standardized.path
        if std == dataPrefix { return "/" }
        guard std.hasPrefix(dataPrefix + "/") else { return nil }
        return String(std.dropFirst(dataPrefix.count))
    }

    func navigateTo(_ item: FileItem) {
        guard item.isDirectory else { return }
        pathHistory.append(currentPath)
        // Use appendingPathComponent instead of item.url directly to preserve
        // the logical path within rootPath. Using item.url.standardizedFileURL
        // would resolve symlinks, breaking path prefix checks when bind-mounted
        // directories point outside the rootfs.
        currentPath = currentPath.appendingPathComponent(item.name)
        updatePathComponents()
        loadItems()
    }

    func goBack() {
        guard canGoBack else { return }
        currentPath = currentPath.deletingLastPathComponent()
        if currentPath.path.count < rootPath.path.count {
            currentPath = rootPath
        }
        pathHistory.removeAll { $0 == currentPath }
        updatePathComponents()
        loadItems()
    }

    func navigateToPathComponent(at index: Int) {
        guard index >= 0 else { return }

        var targetPath = rootPath
        if index > 0 {
            for i in 1...index {
                if i < pathComponents.count {
                    targetPath = targetPath.appendingPathComponent(pathComponents[i])
                }
            }
        }
        currentPath = targetPath
        updatePathComponents()
        loadItems()
    }

    private func updatePathComponents() {
        let rootStd = rootPath.path
        let currentStd = currentPath.path
        let relativePath: String
        if currentStd.hasPrefix(rootStd) {
            relativePath = String(currentStd.dropFirst(rootStd.count))
        } else {
            relativePath = ""
        }
        var components = [rootLabel]
        if !relativePath.isEmpty {
            components += relativePath.split(separator: "/").map(String.init)
        }
        pathComponents = components
    }
}

// MARK: - File Item Model

struct FileItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let modificationDate: Date?
    /// Lowercased extension of the symlink *target* (or of `url` itself when
    /// not a link). Precomputed in `init?` so `iconName` — evaluated in `body`
    /// for every visible row — never has to resolve the link again.
    let resolvedPathExtension: String
    /// [T-netmount-p2] On a network disk: `url` names its place under the
    /// mount point (for paths and navigation), not a readable local file.
    var isRemote = false

    init(remoteURL: URL, isDirectory: Bool, size: Int64, modificationDate: Date) {
        self.url = remoteURL
        self.name = remoteURL.lastPathComponent
        self.isDirectory = isDirectory
        self.isSymlink = false
        self.size = size
        self.modificationDate = modificationDate
        self.resolvedPathExtension = remoteURL.pathExtension.lowercased()
        self.isRemote = true
    }

    init?(url: URL) {
        self.url = url
        self.name = url.lastPathComponent

        // Single combined resourceValues call covers both symlink detection and
        // file metadata in one syscall per entry. For directories with 10k+
        // items, halving the per-entry work noticeably speeds up listing.
        let allKeys: Set<URLResourceKey> = [
            .isSymbolicLinkKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        let values = try? url.resourceValues(forKeys: allKeys)
        let isLink = values?.isSymbolicLink ?? false
        self.isSymlink = isLink

        if isLink {
            // For symlinks, `.isDirectoryKey`/`.fileSizeKey` from the link URL
            // refer to the link itself. Follow the link to get real target info.
            let resolved = url.resolvingSymlinksInPath()
            let targetValues = try? resolved.resourceValues(forKeys: [
                .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
            ])
            self.isDirectory = targetValues?.isDirectory ?? false
            self.size = Int64(targetValues?.fileSize ?? 0)
            self.modificationDate = targetValues?.contentModificationDate
            // Capture the target's extension now, while we're already off the
            // main thread and have the resolved URL in hand. `iconName` is read
            // from `body` for every visible row; re-resolving the symlink there
            // meant a `getattrlist(2)` per row per body pass, which blocks the
            // main thread when the link points into a slow or unreachable
            // mounted volume.
            self.resolvedPathExtension = resolved.pathExtension.lowercased()
        } else {
            guard let values else { return nil }
            self.isDirectory = values.isDirectory ?? false
            self.size = Int64(values.fileSize ?? 0)
            self.modificationDate = values.contentModificationDate
            self.resolvedPathExtension = url.pathExtension.lowercased()
        }
    }

    /// [T-file-row-polish] What the row's icon shows; `iconName` is its glyph.
    var iconKind: FileIconKind {
        FileIconKind.of(pathExtension: resolvedPathExtension, isDirectory: isDirectory)
    }

    var iconName: String { iconKind.symbol }

    var formattedSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    var formattedDate: String {
        guard let date = modificationDate else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else if let daysAgo = calendar.dateComponents([.day], from: date, to: Date()).day, daysAgo < 7 {
            return Self.weekdayFormatter.string(from: date)
        } else {
            return Self.shortDateFormatter.string(from: date)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE"
        return f
    }()

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()
}

// MARK: - File Import Picker

#if os(iOS)

private struct FileImportPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

// MARK: - Directory Picker

private struct DirectoryPickerView: View {
    let rootPath: URL
    let rootLabel: String
    let excludedURL: URL
    let title: String
    let onSelect: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentDir: URL
    @State private var items: [FileItem] = []
    @State private var pathComponents: [String] = []
    /// Monotonic id for the in-flight `loadDirectories` task, so a slow
    /// enumeration that finishes after the user has already navigated
    /// elsewhere doesn't overwrite the newer listing.
    @State private var loadToken: UInt64 = 0

    init(rootPath: URL, rootLabel: String, initialPath: URL? = nil, excludedURL: URL, title: String, onSelect: @escaping (URL) -> Void) {
        self.rootPath = rootPath
        self.rootLabel = rootLabel
        self.excludedURL = excludedURL
        self.title = title
        self.onSelect = onSelect
        let start: URL
        if let initialPath, initialPath.path.hasPrefix(rootPath.path) {
            start = initialPath
        } else {
            start = rootPath
        }
        _currentDir = State(initialValue: start)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Breadcrumb [T-file-path-capsules] - the same bar as the browser.
            PathBreadcrumbBar(
                components: pathComponents,
                canGoUp: pathComponents.count > 1,
                onUp: { navigateTo(index: pathComponents.count - 2) },
                onTap: { navigateTo(index: $0) }
            )

            // Directory list
            if items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "folder")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("Empty folder")
                        .foregroundColor(.secondary)
                }
                Spacer()
            } else {
                List {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .font(.title2)
                                .foregroundColor(.blue)
                            Text(item.name)
                                .font(.body)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            currentDir = currentDir.appendingPathComponent(item.name)
                            loadDirectories()
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Select") {
                    onSelect(currentDir)
                }
            }
        }
        .onAppear { loadDirectories() }
    }

    /// Enumerate `currentDir`'s subdirectories on a background queue.
    ///
    /// Every call here is a filesystem touch — `resolvingSymlinksInPath()`,
    /// `contentsOfDirectory`, and `FileItem.init?`'s per-child
    /// `resourceValues(forKeys:)` — and `currentDir` can be inside a mounted
    /// external folder backed by a network share or another app's
    /// FileProvider. On such a volume each of those is a synchronous XPC
    /// round-trip to the provider, so running this loop inline from
    /// `.onAppear` (as it used to) blocked the main thread for as long as the
    /// volume took to answer, tripping the 10s scene-update watchdog. Hop off
    /// the main actor and publish results back when done.
    private func loadDirectories() {
        updatePathComponents()
        let dir = currentDir
        let excluded = excludedURL
        loadToken &+= 1
        let token = loadToken
        Task.detached(priority: .userInitiated) {
            let resolved = dir.resolvingSymlinksInPath()
            let fm = FileManager.default
            let contents = (try? fm.contentsOfDirectory(
                at: resolved,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            // Resolve the exclusion once, not once per child.
            let excludedPath = excluded.resolvingSymlinksInPath().path
            let loaded = contents.compactMap { url -> FileItem? in
                let item = FileItem(url: url)
                guard let item, item.isDirectory else { return nil }
                // Exclude the source item's directory to prevent moving into itself
                if url.resolvingSymlinksInPath().path == excludedPath { return nil }
                return item
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            await MainActor.run {
                // Drop results from a superseded load (user navigated again
                // while a slow volume was still enumerating).
                guard token == loadToken else { return }
                items = loaded
            }
        }
    }

    private func navigateTo(index: Int) {
        var target = rootPath
        if index > 0 {
            for i in 1...index where i < pathComponents.count {
                target = target.appendingPathComponent(pathComponents[i])
            }
        }
        currentDir = target
        loadDirectories()
    }

    private func updatePathComponents() {
        let rootStd = rootPath.path
        let currentStd = currentDir.path
        var components = [rootLabel]
        if currentStd.hasPrefix(rootStd) {
            let rel = String(currentStd.dropFirst(rootStd.count))
            if !rel.isEmpty {
                components += rel.split(separator: "/").map(String.init)
            }
        }
        pathComponents = components
    }
}

#Preview {
    NavigationStack {
        FileBrowserView()
    }
}
#endif

// BEGIN FileBrowserDeletePolicy
/// [T-filebrowser-delete-symlink-target] What deleting a row in the file
/// browser may do, decided from the row's path in the Linux view of the rootfs
/// (nil when the row lives outside it, e.g. inside an external folder).
enum FileBrowserDeletePolicy {
    enum Action: Equatable {
        /// A regular file or folder: delete it.
        case deleteItem
        /// A symlink: delete the link only, never what it points to.
        case deleteLinkOnly
        /// A mount point Minis manages (a bind mount is a symlink in data/
        /// pointing at real storage). Removing the link would only unmount it
        /// until the next refresh, and the old behaviour deleted the storage.
        case refuseMountPoint
    }

    /// Bind mounts set up at every boot (ISHExecutionCoordinator.performMount
    /// and ISHKernel's resolv.conf bind).
    static let fixedMountPoints: Set<String> = [
        "/var/minis/memory",
        "/var/minis/skills",
        "/var/minis/shared",
        "/var/minis/mcp-servers",
        "/etc/resolv.conf",
    ]

    static func action(linuxPath: String?, isSymlink: Bool) -> Action {
        if let path = linuxPath, isMountPoint(path) { return .refuseMountPoint }
        return isSymlink ? .deleteLinkOnly : .deleteItem
    }

    /// A fixed bind, or an external folder's root: /var/minis/mounts/<name>.
    static func isMountPoint(_ linuxPath: String) -> Bool {
        let parts = linuxPath.split(separator: "/", omittingEmptySubsequences: true)
        let normalized = "/" + parts.joined(separator: "/")
        if fixedMountPoints.contains(normalized) { return true }
        return parts.count == 4 && parts[0] == "var" && parts[1] == "minis" && parts[2] == "mounts"
    }
}
// END FileBrowserDeletePolicy

// MARK: - Path breadcrumb bar [T-file-path-capsules] (Issue #451)

#if os(iOS)

/// The path bar above a folder listing, shared by the file browser and the
/// Move / Copy folder picker. The old bar was caption-size text buttons: about
/// 16pt tall and as wide as the name, so a short folder name ("a", "/") was
/// nearly impossible to hit.
///
/// - Each component is a capsule whose hit area is at least 44x44pt (Apple's
///   minimum); the visible capsule stays smaller.
/// - The last component is the current folder: bold, tinted, not a button.
/// - A leading "↑ Up" capsule goes to the parent folder (the menu's "Go to
///   Parent Folder", now on the surface); disabled at the root.
/// - The bar scrolls itself to the end whenever the path changes, so the
///   current folder is always visible.
/// - A deep path (more than `maxFullCount` components) folds its middle:
///   root › ··· › parent › current, where "···" is a menu listing the folded
///   folders in order, each one a jump straight there. [T-path-ellipsis]
///
/// No swipe-to-go-up: in the push presentation (Storage → files) the left-edge
/// swipe is the system's back gesture, and the list's own drag recognizers
/// would compete with a custom drag (see the Issue #451 analysis).
struct PathBreadcrumbBar: View {
    let components: [String]
    let canGoUp: Bool
    let onUp: () -> Void
    let onTap: (Int) -> Void

    /// Minimum hit size (pt) of every capsule.
    static let minHitSize: CGFloat = 44
    /// Widest a single component's capsule may grow before its name is cut.
    static let maxComponentWidth: CGFloat = 180

    static func isCurrent(_ index: Int, count: Int) -> Bool { index == count - 1 }

    // BEGIN path-breadcrumb-slots
    /// One position in the bar: a path component, or the "···" capsule that
    /// stands for the folded components (indices into `components`, in order).
    enum Slot: Hashable {
        case component(Int)
        case folded([Int])
    }

    /// Paths up to this many components are shown in full.
    static let maxFullCount = 4

    /// The bar's layout for a path of `count` components: every component up
    /// to `maxFullCount`; beyond that, root, "···" (everything between root
    /// and the parent), parent, current.
    static func slots(count: Int) -> [Slot] {
        guard count > maxFullCount else { return (0..<max(count, 0)).map { .component($0) } }
        return [.component(0), .folded(Array(1..<(count - 2))), .component(count - 2), .component(count - 1)]
    }
    // END path-breadcrumb-slots

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    Button(action: onUp) {
                        Label(AppLocalized("Up"), systemImage: "arrow.up")
                            .labelStyle(.titleAndIcon)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(canGoUp ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                            .frame(minWidth: Self.minHitSize, minHeight: Self.minHitSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canGoUp)
                    .accessibilityLabel(AppLocalized("Go to Parent Folder"))

                    Divider().frame(height: 20).padding(.horizontal, 4)

                    let slots = Self.slots(count: components.count)
                    ForEach(slots, id: \.self) { slot in
                        switch slot {
                        case .component(let index):
                            componentCapsule(index)
                        case .folded(let indices):
                            foldedCapsule(indices)
                        }
                        if slot != slots.last {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .onAppear { scrollToEnd(proxy, animated: false) }
            .onChange(of: components) { _ in scrollToEnd(proxy, animated: true) }
        }
        .background(Color(UIColor.secondarySystemBackground))
    }

    /// A path component's capsule; the current folder is tinted and inert.
    private func componentCapsule(_ index: Int) -> some View {
        let current = Self.isCurrent(index, count: components.count)
        return Button { onTap(index) } label: {
            // [T-path-capsule-long-name] A horizontal ScrollView proposes no
            // width, so `.frame(maxWidth:)` never reached the Text: a long
            // name (a session's UUID folder, a long mount name) drew at full
            // width and spilled over its neighbours. CappedWidth gives the
            // Text a real width, so the middle truncation happens.
            CappedWidth(maxWidth: Self.maxComponentWidth - 20) {
                Text(components[index])
                    .font(.subheadline.weight(current ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(current ? Color.primary : Color.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                current ? Color.accentColor.opacity(0.15) : Color(UIColor.tertiarySystemFill),
                in: Capsule()
            )
            .frame(minWidth: Self.minHitSize, minHeight: Self.minHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(current)
        .accessibilityAddTraits(current ? .isHeader : [])
        .id(index)
    }

    /// The "···" capsule: a menu of the folded folders, root side first.
    /// [T-path-ellipsis]
    private func foldedCapsule(_ indices: [Int]) -> some View {
        Menu {
            ForEach(indices, id: \.self) { index in
                Button { onTap(index) } label: {
                    Label(components[index], systemImage: "folder")
                }
            }
        } label: {
            // A hidden subheadline glyph gives the capsule the text capsules'
            // line height (Dynamic Type included); the ellipsis alone is
            // only a few points tall.
            Text(verbatim: "M")
                .font(.subheadline)
                .hidden()
                .overlay {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                .frame(minWidth: Self.minHitSize, minHeight: Self.minHitSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalized("More"))
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = components.indices.last else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .trailing) }
        } else {
            proxy.scrollTo(last, anchor: .trailing)
        }
    }
}

/// Lays its one child out at its natural width, but never wider than
/// `maxWidth` - also where the parent proposes no width at all (a horizontal
/// ScrollView), which `.frame(maxWidth:)` cannot do. [T-path-capsule-long-name]
struct CappedWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(.unspecified)
        let width = min(natural.width, maxWidth, proposal.width ?? .infinity)
        return child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

#endif

// MARK: - File type icons [T-file-row-polish]

// BEGIN file-icon-kind
/// The kind of icon a file browser row shows, from the file's extension (the
/// symlink target's, for a link). Each kind has one filled glyph; its color is
/// `FileIconKind.tint` (SwiftUI, outside this block so the Standalone test can
/// compile the mapping alone).
enum FileIconKind: Equatable, CaseIterable {
    case folder, code, shell, image, audio, video, text, pdf, archive, other

    static func of(pathExtension ext: String, isDirectory: Bool) -> FileIconKind {
        if isDirectory { return .folder }
        switch ext.lowercased() {
        case "swift", "py", "js", "mjs", "ts", "tsx", "jsx", "c", "cc", "cpp", "h", "hpp", "m", "mm",
             "go", "rs", "java", "kt", "rb", "php", "lua", "html", "htm", "css",
             "json", "xml", "yaml", "yml", "toml":
            return .code
        case "sh", "bash", "zsh", "fish":
            return .shell
        case "png", "jpg", "jpeg", "gif", "bmp", "svg", "webp", "heic", "tiff", "ico":
            return .image
        case "mp3", "wav", "aac", "flac", "m4a", "ogg", "opus":
            return .audio
        case "mp4", "mov", "avi", "mkv", "webm", "m4v":
            return .video
        case "txt", "md", "markdown", "log", "csv", "rtf":
            return .text
        case "pdf":
            return .pdf
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst":
            return .archive
        default:
            return .other
        }
    }

    /// SF Symbol, the filled variant where one exists.
    var symbol: String {
        switch self {
        case .folder: return "folder.fill"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .shell: return "terminal.fill"
        case .image: return "photo.fill"
        case .audio: return "music.note"
        case .video: return "film.fill"
        case .text: return "doc.text.fill"
        case .pdf: return "doc.richtext.fill"
        case .archive: return "doc.zipper"
        case .other: return "doc.fill"
        }
    }
}
// END file-icon-kind

extension FileIconKind {
    /// The kind's color: folders take the app accent, files a semantic color.
    var tint: Color {
        switch self {
        case .folder: return .accentColor
        case .code: return .purple
        case .shell: return .green
        case .image: return .orange
        case .audio: return .pink
        case .video: return .red
        case .text, .pdf: return .blue
        case .archive: return .brown
        case .other: return .gray
        }
    }
}
