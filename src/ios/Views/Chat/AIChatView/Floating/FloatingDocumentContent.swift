//
//  FloatingDocumentContent.swift
//  MinisApp
//
//  [FEAT-261108-03 G12] A text, code, Markdown or PDF / Office file in a
//  floating window (owner: "previewing a PDF, a file or other content should
//  also collapse and come back as it was, browsing position included").
//
//  Like the other kinds, the window is an icon (the file type's symbol) and a
//  tap opens the file's own preview again:
//    - text / code: MinisTextPreviewView, Markdown: MinisMarkdownPreviewView
//      (sheets). They are new views, so the scroll position is carried over:
//      read from the preview's main scroll view as it floats or closes, set
//      again once the reopened preview has laid its text out
//      (FloatingOriginalHostingController);
//    - PDF / Office / iWork: QuickLook (FloatingQuickLookController). The
//      same capture / restore is tried on its view, but QuickLook draws the
//      document in a remote view whose scroll view this process cannot
//      reach (iOS 26 vphone: nothing found), so a document reopens at its
//      first page.
//  The long-press preview is a picture of the preview taken as it floats or
//  closes (text, Markdown); QuickLook draws nothing readable, so a document
//  shows its symbol and name.
//

import QuickLook
import SwiftUI
import UIKit

private let logger = AppLogger(category: "FloatingWindow")

@MainActor
final class FloatingDocumentContent: FloatingContent {
    enum Form: Equatable { case text, markdown, quickLook }

    let fileURL: URL
    let form: Form
    /// The chat the file belongs to (Markdown resolves its links in it).
    let sessionId: String?
    /// [G12] Where the preview was scrolled to when it last went away.
    var scrollOffset: CGPoint?
    /// [G12] The preview as it last looked (text, Markdown), for the
    /// long-press preview.
    private var picture: UIImage?

    var kind: FloatingContentKind { .document }
    var title: String { fileURL.lastPathComponent }
    /// A page's shape (the long-press preview takes the picture's own).
    var aspectRatio: CGFloat { 0.75 }

    /// The file type's symbol, like everywhere a file is listed.
    var bubbleSymbol: String {
        let ext = fileURL.pathExtension.lowercased()
        switch form {
        case .markdown: return "doc.text"
        case .quickLook: return ext == "pdf" ? "doc.richtext" : "doc"
        case .text: return Self.codeExtensions.contains(ext) ? "chevron.left.forwardslash.chevron.right" : "doc.plaintext"
        }
    }

    private static let codeExtensions: Set<String> = [
        "py", "swift", "js", "ts", "jsx", "tsx", "c", "cpp", "h", "rs", "go",
        "java", "rb", "sh", "bash", "zsh", "css", "sql",
    ]

    /// The form a file of this extension previews in; nil: not a document.
    static func form(forExtension ext: String) -> Form? {
        let ext = ext.lowercased()
        if minisMarkdownExtensions.contains(ext) { return .markdown }
        if minisTextExtensions.contains(ext) { return .text }
        if minisDocumentExtensions.contains(ext) { return .quickLook }
        return nil
    }

    init(fileURL: URL, form: Form, sessionId: String?) {
        self.fileURL = fileURL
        self.form = form
        self.sessionId = sessionId
    }

    convenience init?(fileURL: URL, sessionId: String?) {
        guard let form = Self.form(forExtension: fileURL.pathExtension) else { return nil }
        self.init(fileURL: fileURL, form: form, sessionId: sessionId)
    }

    func makeOriginalPreview() -> FloatingOriginalPreview? {
        switch form {
        case .text:
            return FloatingOriginalPreview(view: AnyView(MinisTextPreviewView(fileURL: fileURL)), style: .sheet,
                                           restoreScrollOffset: scrollOffset)
        case .markdown:
            return FloatingOriginalPreview(view: AnyView(MinisMarkdownPreviewView(fileURL: fileURL, sessionId: sessionId)),
                                           style: .sheet, restoreScrollOffset: scrollOffset)
        case .quickLook:
            let controller = FloatingQuickLookController(fileURL: fileURL)
            controller.restoreScrollOffset = scrollOffset
            return FloatingOriginalPreview(controller: controller)
        }
    }

    func isSameItem(as other: FloatingContent) -> Bool {
        guard let other = other as? FloatingDocumentContent else { return false }
        return other.fileURL.standardizedFileURL == fileURL.standardizedFileURL
    }

    func takeState(from other: FloatingContent) {
        guard let other = other as? FloatingDocumentContent else { return }
        if let offset = other.scrollOffset { scrollOffset = offset }
        if let image = other.picture { picture = image }
    }

    /// [G12] The preview is going away (floated or closed): where it is
    /// scrolled to, and how it looks.
    func captureState(in view: UIView) {
        if let scroll = FloatingScrollState.mainScrollView(in: view) {
            scrollOffset = scroll.contentOffset
            logger.info("[FloatingDoc] captured \(type(of: scroll)) offset=\(Int(scroll.contentOffset.y)) content=\(Int(scroll.contentSize.height))")
        }
        // QuickLook's page is not drawn by this process' layers: no picture.
        if form != .quickLook, view.window != nil, view.bounds.width > 1, view.bounds.height > 1 {
            picture = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
            }
        }
    }

    func snapshot(_ done: @escaping (UIImage?) -> Void) { done(picture) }

    func makePreview(snapshot: UIImage?) -> UIViewController {
        FloatingPreviewController.make(image: picture ?? snapshot, aspect: aspectRatio, symbol: bubbleSymbol, title: title)
    }
}

/// [G12] The scroll position of a preview this window does not own: its
/// main scroll view (the largest one), read as it goes away and set again
/// once the reopened preview has laid out enough content to scroll there.
@MainActor
enum FloatingScrollState {
    /// The scroll view that scrolls the preview: the one with the largest
    /// on-screen area among those that scroll vertically. (A Markdown page's
    /// text view is a non-scrolling UITextView as tall as the whole text,
    /// inside the SwiftUI ScrollView: by its own bounds it would win.)
    static func mainScrollView(in view: UIView) -> UIScrollView? {
        var best: UIScrollView?
        var bestArea: CGFloat = 0
        var stack = [view]
        while let v = stack.popLast() {
            if let s = v as? UIScrollView, !s.isHidden, s.isScrollEnabled,
               s.contentSize.height > s.bounds.height + 1 {
                let visible = s.convert(s.bounds, to: view).intersection(view.bounds)
                let area = visible.isNull ? 0 : visible.width * visible.height
                if area > bestArea { best = s; bestArea = area }
            }
            stack.append(contentsOf: v.subviews)
        }
        return best
    }

    /// Tries for up to ~2 s: text and Markdown lay out after they appear.
    static func restore(_ offset: CGPoint, in view: UIView, attempt: Int = 0) {
        if let scroll = mainScrollView(in: view) {
            let maxY = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            if maxY >= offset.y - 1 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offset.y), animated: false)
                logger.info("[FloatingDoc] restored \(type(of: scroll)) offset=\(Int(offset.y)) attempt=\(attempt)")
                return
            }
        }
        guard attempt < 14 else {
            logger.info("[FloatingDoc] restore gave up offset=\(Int(offset.y))")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak view] in
            guard let view else { return }
            restore(offset, in: view, attempt: attempt + 1)
        }
    }
}

/// [G12] QuickLook for a document, presented like the chat's
/// `.quickLookPreview` (QuickLook's own Done / share / markup), plus a
/// "Floating Window" button when floating is possible. Opened from a floating
/// window's icon it also reports its dismissal (FloatingWindowStore).
final class FloatingQuickLookController: QLPreviewController, QLPreviewControllerDataSource {
    let fileURL: URL
    var onWillDismiss: ((UIView) -> Void)?
    var onDismissed: (() -> Void)?
    /// Where to scroll the document once QuickLook has laid it out.
    var restoreScrollOffset: CGPoint?
    private var reported = false

    init(fileURL: URL) {
        self.fileURL = fileURL
        super.init(nibName: nil, bundle: nil)
        dataSource = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        fileURL as NSURL
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        addFloatButton()
        if let offset = restoreScrollOffset {
            restoreScrollOffset = nil
            FloatingScrollState.restore(offset, in: view)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed { onWillDismiss?(view) }
    }

    /// QuickLook draws its own chrome (on iOS 26 an overlay - Done top
    /// right, markup / search / share at the bottom - that ignores
    /// navigationItem), so the button sits on its view, top left, in the
    /// same glass style. Added once.
    private func addFloatButton() {
        guard FloatingWindowStore.shared.canFloatInActiveChat,
              !view.subviews.contains(where: { $0.tag == Self.floatTag }) else { return }
        var config: UIButton.Configuration
        if #available(iOS 26.0, *) { config = .glass() } else { config = .gray() }
        config.image = UIImage(systemName: "pip.enter")
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.float() })
        button.tag = Self.floatTag
        button.accessibilityLabel = AppLocalized("Floating Window")
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private static let floatTag = 0x5f10a7

    private func float() {
        let content = FloatingDocumentContent(fileURL: fileURL, form: .quickLook,
                                              sessionId: FloatingWindowStore.shared.activeSessionKey)
        if FloatingWindowStore.shared.openInActiveChat(content, after: 0.3) {
            dismiss(animated: true)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !reported, isBeingDismissed || presentingViewController == nil else { return }
        reported = true
        onDismissed?()
    }

    /// Presents QuickLook for `fileURL` over the app, as the chat does.
    @MainActor
    static func present(_ fileURL: URL) {
        FloatingWindowHost.shared.presentController(FloatingQuickLookController(fileURL: fileURL))
    }
}

/// [G12] The "Floating Window" button of the text and Markdown previews:
/// the file goes into a floating window of the chat on screen (or back to
/// the icon it was opened from), and the preview closes.
struct FloatingDocumentButton: View {
    let fileURL: URL
    let form: FloatingDocumentContent.Form
    let sessionId: String?
    let dismiss: () -> Void

    var body: some View {
        Button {
            let content = FloatingDocumentContent(fileURL: fileURL, form: form,
                                                  sessionId: sessionId ?? FloatingWindowStore.shared.activeSessionKey)
            if FloatingWindowStore.shared.openInActiveChat(content, after: 0.3) { dismiss() }
        } label: {
            Image(systemName: "pip.enter")
        }
        .accessibilityLabel(AppLocalized("Floating Window"))
    }
}
