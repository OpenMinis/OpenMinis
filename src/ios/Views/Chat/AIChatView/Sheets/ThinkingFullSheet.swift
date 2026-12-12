import SwiftUI
import UIKit

// BEGIN thinking-full-paging (Foundation only; compiled by MinisTests/Standalone/ThinkingFullPagingTests.swift)
/// [FEAT-261019-11 GH#467] Chunking for the "Show full thinking" sheet.
///
/// A chunk ends after `maxLines` lines or once it reaches `maxChars`
/// characters, whichever comes first. The character cap matters because
/// thinking text often has very long paragraphs without a newline: a
/// line-only split (ToolLiveSheet's 40 lines) would put a 20K-character
/// paragraph into one Text and stall layout. A line longer than the cap is
/// cut at Character boundaries, so emoji and CJK are never split. Chunks
/// keep their newlines: joining them gives back the original text exactly.
enum ThinkingFullPaging {
    static let maxLines = 40
    static let maxChars = 2000
    /// Initial render: at most 5 chunks and at most ~10 KB of UTF-8.
    static let initialChunks = 5
    static let initialByteCap = 10 * 1024
    /// Chunks appended per "load more" (scroll to the bottom sentinel).
    static let batchChunks = 5
    /// [watchdog] A batch slower than this to reach the screen drops the
    /// batch size to 1 for the rest of the sheet.
    static let slowBatchSeconds = 0.4
    /// [watchdog] Minimum gap between two automatic loads, so a sentinel that
    /// stays visible cannot chain every batch into one frame burst.
    static let autoLoadMinInterval = 0.3

    static func chunks(_ text: String, maxLines: Int = maxLines, maxChars: Int = maxChars) -> [String] {
        guard !text.isEmpty else { return [] }
        var out: [String] = []
        var current = ""
        var chars = 0
        var lines = 0
        func flush() {
            if !current.isEmpty { out.append(current) }
            current = ""; chars = 0; lines = 0
        }
        for ch in text {
            current.append(ch)
            chars += 1
            if ch.isNewline {
                lines += 1
                if lines >= maxLines || chars >= maxChars { flush() }
            } else if chars >= maxChars {
                flush()
            }
        }
        flush()
        return out
    }

    /// How many chunks to render first: up to `initialChunks`, stopping once
    /// the rendered text reaches `initialByteCap`. Never 0 when there is text.
    static func initialCount(_ chunks: [String]) -> Int {
        guard !chunks.isEmpty else { return 0 }
        var count = 0
        var bytes = 0
        for c in chunks.prefix(initialChunks) {
            bytes += c.utf8.count
            count += 1
            if bytes >= initialByteCap { break }
        }
        return count
    }

    static func nextCount(revealed: Int, total: Int, batch: Int) -> Int {
        min(total, revealed + max(1, batch))
    }

    static func hasMore(revealed: Int, total: Int) -> Bool { revealed < total }

    /// Characters on screen once `revealed` chunks are rendered.
    static func renderedCharacters(_ chunks: [String], revealed: Int) -> Int {
        chunks.prefix(max(0, revealed)).reduce(0) { $0 + $1.count }
    }

    /// [watchdog] Batch size after a batch that took `seconds` to appear.
    static func adaptedBatch(current: Int, lastBatchSeconds: Double) -> Int {
        lastBatchSeconds > slowBatchSeconds ? 1 : current
    }

    /// Text shown for a chunk: one trailing line break is dropped, because
    /// the next chunk starts on its own line anyway.
    static func displayText(_ chunk: String) -> String {
        chunk.last?.isNewline == true ? String(chunk.dropLast()) : chunk
    }
}
// END thinking-full-paging

/// [FEAT-261019-11 GH#467] Full thinking text in a sheet of its own, opened
/// from the "Showing last …" line of a finished thinking block. The chat
/// list keeps its tail window; this sheet renders the text in chunks.
struct ThinkingFullSheet: View {
    /// Snapshot taken when the sheet opened (the block has finished streaming).
    let text: String
    let onClose: () -> Void

    @State private var chunks: [String]?
    @State private var revealed = 0
    @State private var batch = ThinkingFullPaging.batchChunks
    @State private var batchStartedAt: Date?
    @State private var lastAutoLoad: Date = .distantPast
    @State private var copied = false

    private static let logger = AppLogger(category: "ThinkingFull")

    var body: some View {
        NavigationStack {
            Group {
                if let chunks {
                    content(chunks)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Full Thinking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { onClose() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(Text("Close"))
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = text
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Label(copied ? "Copied" : "Copy All",
                              systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(copied ? .green : .accentColor)
                    }
                }
            }
        }
        // Chunking is O(n) but a 1M-character thought should not hold the
        // main thread while the sheet animates in.
        .task {
            guard chunks == nil else { return }
            let t = text
            let started = Date()
            let made = await Task.detached(priority: .userInitiated) { ThinkingFullPaging.chunks(t) }.value
            chunks = made
            revealed = ThinkingFullPaging.initialCount(made)
            batchStartedAt = Date()
            Self.logger.info("[ThinkingFull] open chars=\(t.count) chunks=\(made.count) initial=\(revealed) chunkedIn=\(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
    }

    private func content(_ chunks: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("\(text.count) characters in total")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
                ForEach(0..<min(revealed, chunks.count), id: \.self) { i in
                    Text(ThinkingFullPaging.displayText(chunks[i]))
                        .font(.system(size: 14))
                        .foregroundStyle(ChatColors.tertiaryText)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onAppear { if i == revealed - 1 { batchAppeared() } }
                }
                if ThinkingFullPaging.hasMore(revealed: revealed, total: chunks.count) {
                    loadMoreFooter(chunks)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func loadMoreFooter(_ chunks: [String]) -> some View {
        let shown = ThinkingFullPaging.renderedCharacters(chunks, revealed: revealed)
        return Button {
            loadMore(chunks, auto: false)
        } label: {
            Label("Showing \(shown) of \(text.count) characters - load more", systemImage: "chevron.down")
                .font(.system(size: 13, weight: .medium))
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        // Scrolling the footer into view loads the next batch.
        .onAppear { loadMore(chunks, auto: true) }
    }

    private func loadMore(_ chunks: [String], auto: Bool) {
        guard ThinkingFullPaging.hasMore(revealed: revealed, total: chunks.count) else { return }
        if auto {
            let since = Date().timeIntervalSince(lastAutoLoad)
            guard since >= ThinkingFullPaging.autoLoadMinInterval else {
                // Try again once the gap has passed, if the footer is still there.
                DispatchQueue.main.asyncAfter(deadline: .now() + ThinkingFullPaging.autoLoadMinInterval - since) {
                    loadMore(chunks, auto: true)
                }
                return
            }
            lastAutoLoad = Date()
        }
        revealed = ThinkingFullPaging.nextCount(revealed: revealed, total: chunks.count, batch: batch)
        batchStartedAt = Date()
    }

    /// The last chunk of a batch reached the screen: time the batch.
    private func batchAppeared() {
        guard let started = batchStartedAt else { return }
        batchStartedAt = nil
        let seconds = Date().timeIntervalSince(started)
        let next = ThinkingFullPaging.adaptedBatch(current: batch, lastBatchSeconds: seconds)
        if next != batch {
            Self.logger.warning("[ThinkingFull] batch took \(Int(seconds * 1000))ms - loading 1 chunk at a time from now on")
            batch = next
        }
    }

    /// Presents the sheet from the top view controller, not from the chat
    /// cell: a cell can be reused while the sheet is open, and a SwiftUI
    /// .sheet attached to it would then close or show another block.
    @MainActor
    static func present(text: String) {
        guard let top = topViewController() else { return }
        weak var hostRef: UIViewController?
        let host = UIHostingController(rootView: ThinkingFullSheet(text: text, onClose: {
            guard let host = hostRef, host.presentingViewController != nil, !host.isBeingDismissed else { return }
            host.presentingViewController?.dismiss(animated: true)
        }))
        hostRef = host
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        logger.info("[ThinkingFull] present chars=\(text.count)")
        top.present(host, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}
