import CryptoKit
import UIKit
import WebKit

private let logger = AppLogger(category: "KaTeXRenderer")

/// [FIX-261101-05] Second math engine: draws what SwiftMath cannot (`\ce`,
/// `\boxed`, CJK, `\textcolor`, ...) with KaTeX + mhchem in an offscreen
/// WKWebView, one formula at a time.
///
/// It is asynchronous, and a formula's first measure must not wait for it
/// (`MathAttachment.attachmentBounds` explains why), so it is used in two steps:
/// `cached(...)` answers synchronously from memory or disk, and on a miss the
/// caller shows the Unicode text version and calls `request(...)`, whose result
/// replaces it through the same path an async image takes. The disk copy is what
/// makes the first measure right the next time a conversation is opened.
final class KaTeXRenderer: NSObject {
    static let shared = KaTeXRenderer()

    private struct Request {
        let id: Int
        let key: String
        let latex: String
        let displayMode: Bool
        let fontSize: CGFloat
        let style: UIUserInterfaceStyle
    }

    /// Fixed so that a render never resizes the page: a resize repaints, and a
    /// snapshot taken before that repaint comes back blank or half drawn. It only
    /// grows, for a formula larger than this.
    private static let pageSize = CGSize(width: 1024, height: 512)
    private static let pageOrigin = CGPoint(x: -4096, y: -4096)

    private var webView: WKWebView?
    private var isReady = false
    private var nextId = 1

    private let memory = NSCache<NSString, SwiftMathRenderResult>()
    /// Formulas KaTeX itself rejected. They stay on the text version, and are
    /// not sent again on every re-parse of a streaming message.
    private var rejected: Set<String> = []
    private var waiters: [String: [(SwiftMathRenderResult?) -> Void]] = [:]
    private var queue: [Request] = []
    private var current: Request?
    private var currentTimeout: DispatchWorkItem?

    /// Bump when the page, its styles or the bitmap format change: old bitmaps
    /// on disk would otherwise keep being served.
    private static let formatVersion = 5
    private static let maxDiskEntries = 4000
    private static let diskDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("KaTeX-v\(formatVersion)", isDirectory: true)
    }()
    private let diskQueue = DispatchQueue(label: "katex.diskcache", qos: .utility)

    override private init() {
        memory.countLimit = 1000
        super.init()
    }

    // MARK: - Public API

    /// Pre-create the WKWebView and load KaTeX so the first formula is quick.
    func warmUp() {
        diskQueue.async { Self.prepareDiskCache() }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.webView == nil else { return }
            self.setupWebView()
        }
    }

    /// The finished bitmap, if there is one. Main thread. Reads at most one
    /// small file, and only for a formula SwiftMath could not draw.
    func cached(latex: String, displayMode: Bool, fontSize: CGFloat) -> SwiftMathRenderResult? {
        let key = cacheKey(latex: latex, displayMode: displayMode, fontSize: fontSize,
                           style: SwiftMathRenderer.interfaceStyle)
        if let hit = memory.object(forKey: key as NSString) { return hit }
        if rejected.contains(key) || waiters[key] != nil { return nil }
        guard let result = Self.readFromDisk(key: key) else { return nil }
        memory.setObject(result, forKey: key as NSString)
        return result
    }

    /// Render in the background. `completion` runs on the main thread, with nil
    /// when KaTeX cannot draw the formula; several callers asking for the same
    /// formula share one render. Main thread.
    func request(latex: String, displayMode: Bool, fontSize: CGFloat,
                 completion: @escaping (SwiftMathRenderResult?) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let style = SwiftMathRenderer.interfaceStyle
        let key = cacheKey(latex: latex, displayMode: displayMode, fontSize: fontSize, style: style)
        if rejected.contains(key) { return }
        if waiters[key] != nil {
            waiters[key]?.append(completion)
            return
        }
        waiters[key] = [completion]
        queue.append(Request(id: nextId, key: key, latex: latex, displayMode: displayMode,
                             fontSize: fontSize, style: style))
        nextId += 1
        processNextRequest()
    }

    // MARK: - Internal

    private func processNextRequest() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard current == nil, !queue.isEmpty else { return }
        if webView == nil {
            setupWebView()
            return
        }
        guard isReady else { return }

        let req = queue.removeFirst()
        current = req
        let timeout = DispatchWorkItem { [weak self] in
            logger.warning("render timeout for: \(req.latex.prefix(50))")
            self?.finish(req, result: nil, rejected: false)
        }
        currentTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timeout)

        // Arguments, not a script built from the string: a formula comes from
        // the model and is never spliced into JavaScript source.
        webView?.callAsyncJavaScript(
            "renderMath(latex, displayMode, fontSize, requestId); return true;",
            arguments: ["latex": Self.sourceForPage(req), "displayMode": req.displayMode,
                        "fontSize": Double(req.fontSize), "requestId": req.id],
            in: nil, in: .page
        ) { result in
            if case .failure(let error) = result { logger.error("JS error: \(error.localizedDescription)") }
        }
    }

    /// KaTeX has no metrics for CJK and takes them from a Latin box. At the small
    /// size an inline fraction uses, the glyphs cover the fraction bar, so a
    /// fraction with CJK in it is set at full size, as in display math.
    private static func sourceForPage(_ req: Request) -> String {
        guard !req.displayMode, req.latex.contains("\\frac"),
              req.latex.unicodeScalars.contains(where: { $0.value > 0x2FFF }) else { return req.latex }
        return "\\displaystyle " + req.latex
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        contentController.add(WeakScriptHandler(self), name: "mathRendered")
        config.userContentController = contentController
        // [T-ios-mac-uncaught-nsexception] Undocumented WKPreferences KVC key —
        // NSUnknownKeyException if a WebKit release drops it, and Swift cannot catch an
        // ObjC exception, so it would take the process down. This site is the riskiest of
        // the two: `warmUp()` dispatches it onto the main queue from MinisApp.init(), so
        // it runs during startup on a plain runloop turn — exactly the shape of the two
        // macOS 27 crashes (NSApplicationMain → -[NSApplication run], no frame of ours).
        // If the key is gone, KaTeX simply loses local-file access (the text version
        // still shows); losing the app is not an acceptable alternative.
        SafeKVCSetTrue.apply(config.preferences, key: "allowFileAccessFromFileURLs")

        // WKWebView must be part of a visible view hierarchy for takeSnapshot to produce
        // non-blank images on iOS 16+, and iOS skips compositing for near-invisible views.
        // So it hangs off the window, positioned outside the screen.
        let wv = WKWebView(frame: CGRect(origin: Self.pageOrigin, size: Self.pageSize), configuration: config)
        // A page in a window gets the safe area as a scroll inset, which moves all of
        // it down by the status bar's height: the snapshot rect then misses the top
        // of the formula, and a short formula altogether (34pt measured on iPad).
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        self.webView = wv

        // Attach to the key window so takeSnapshot has a live rendering context.
        attachToWindow(wv)

        guard let htmlURL = Bundle.main.url(forResource: "katex-render", withExtension: "html", subdirectory: "KaTeX") else {
            logger.error("katex-render.html not found in bundle")
            drainQueue()
            return
        }
        wv.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
    }

    private func finish(_ req: Request, result: SwiftMathRenderResult?, rejected wasRejected: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        // A late answer for a request that already timed out.
        guard current?.id == req.id else { return }
        currentTimeout?.cancel()
        currentTimeout = nil
        current = nil
        if wasRejected { rejected.insert(req.key) }
        if let result {
            memory.setObject(result, forKey: req.key as NSString)
            let key = req.key
            diskQueue.async { Self.writeToDisk(result, key: key) }
        }
        let callbacks = waiters.removeValue(forKey: req.key) ?? []
        callbacks.forEach { $0(result) }
        processNextRequest()
    }

    /// The bitmap's look is fixed by the text colour it bakes in, so the
    /// interface style is part of its identity.
    private func cacheKey(latex: String, displayMode: Bool, fontSize: CGFloat, style: UIUserInterfaceStyle) -> String {
        (style == .dark ? "dk:" : "lt:") + (displayMode ? "D:" : "I:")
            + String(format: "%.2f:", fontSize) + "\(SceneMetrics.displayScale):" + latex
    }

    /// Attach the WKWebView to the app's key window. If no window is available yet
    /// (e.g. during app launch), retry after a short delay.
    private func attachToWindow(_ wv: WKWebView, retries: Int = 10) {
        if let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
           let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first {
            keyWindow.insertSubview(wv, at: 0)
            logger.info("WKWebView attached to window")
        } else if retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak wv] in
                guard let wv else { return }
                self?.attachToWindow(wv, retries: retries - 1)
            }
        } else {
            logger.warning("no window available for WKWebView — snapshots may fail")
        }
    }

    /// Nothing can render any more: everyone waiting keeps the text version.
    private func drainQueue() {
        queue.removeAll()
        let callbacks = waiters.values.flatMap { $0 }
        waiters.removeAll()
        callbacks.forEach { $0(nil) }
    }

    /// The web content process is gone (memory pressure, usually while in the
    /// background). The next request builds a new one.
    private func resetWebView() {
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
        currentTimeout?.cancel()
        currentTimeout = nil
        current = nil
        drainQueue()
    }

    // MARK: - Disk cache

    /// One file per formula: the baseline as a little-endian Float64, then a PNG.
    private static func diskURL(key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent(digest)
    }

    private static func readFromDisk(key: String) -> SwiftMathRenderResult? {
        guard let data = try? Data(contentsOf: diskURL(key: key)), data.count > 8,
              let image = UIImage(data: data.dropFirst(8), scale: SceneMetrics.displayScale) else { return nil }
        let bits = data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return SwiftMathRenderResult(image: image, size: image.size,
                                     baselineFromBottom: CGFloat(Double(bitPattern: bits)))
    }

    private static func writeToDisk(_ result: SwiftMathRenderResult, key: String) {
        guard let png = result.image.pngData() else { return }
        let bits = Double(result.baselineFromBottom).bitPattern
        var data = Data((0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - $0 * 8)) })
        data.append(png)
        try? data.write(to: diskURL(key: key), options: .atomic)
    }

    /// Creates the directory, and starts it over when it has grown past the
    /// limit: every entry can be rendered again.
    private static func prepareDiskCache() {
        let fm = FileManager.default
        let count = (try? fm.contentsOfDirectory(atPath: diskDirectory.path).count) ?? 0
        if count > maxDiskEntries { try? fm.removeItem(at: diskDirectory) }
        try? fm.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }
}

// MARK: - WKNavigationDelegate

extension KaTeXRenderer: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isReady = true
        processNextRequest()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        logger.error("webView didFail: \(error.localizedDescription)")
        resetWebView()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        logger.warning("web content process terminated")
        resetWebView()
    }
}

// MARK: - WKScriptMessageHandler

/// WKUserContentController keeps its handler alive; this keeps that from being
/// the renderer's only reference cycle to think about.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: KaTeXRenderer?
    init(_ target: KaTeXRenderer) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.didReceive(message)
    }
}

extension KaTeXRenderer {
    fileprivate func didReceive(_ message: WKScriptMessage) {
        guard message.name == "mathRendered", let body = message.body as? [String: Any],
              let req = current, (body["requestId"] as? NSNumber)?.intValue == req.id else { return }

        if let errorMsg = body["error"] as? String {
            logger.info("KaTeX rejected '\(req.latex.prefix(50))': \(errorMsg.prefix(80))")
            finish(req, result: nil, rejected: true)
            return
        }

        let cssWidth = CGFloat((body["width"] as? NSNumber)?.doubleValue ?? 0)
        let cssHeight = CGFloat((body["height"] as? NSNumber)?.doubleValue ?? 0)
        let baseline = CGFloat((body["baselineFromBottom"] as? NSNumber)?.doubleValue ?? 0)
        guard cssWidth > 0, cssHeight > 0, let wv = webView else {
            finish(req, result: nil, rejected: true)
            return
        }

        // Bigger than the page: grow it. The next render paints at the new size,
        // so this one is sent again rather than captured half painted.
        if cssWidth > wv.bounds.width || cssHeight > wv.bounds.height {
            wv.frame.size = CGSize(width: max(cssWidth, wv.bounds.width), height: max(cssHeight, wv.bounds.height))
            currentTimeout?.cancel()
            currentTimeout = nil
            current = nil
            queue.insert(req, at: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.processNextRequest() }
            return
        }

        let scale = SceneMetrics.displayScale
        let snapshotConfig = WKSnapshotConfiguration()
        snapshotConfig.rect = CGRect(origin: .zero, size: CGSize(width: cssWidth, height: cssHeight))
        snapshotConfig.afterScreenUpdates = true

        wv.takeSnapshot(with: snapshotConfig) { [weak self] snapshot, error in
            guard let self else { return }
            if let error { logger.error("snapshot error: \(error.localizedDescription)") }
            guard let cg = snapshot?.cgImage,
                  let image = Self.transparentImage(cg, scale: scale, style: req.style) else {
                self.finish(req, result: nil, rejected: false)
                return
            }
            let result = SwiftMathRenderResult(image: image, size: CGSize(width: cssWidth, height: cssHeight),
                                               baselineFromBottom: baseline)
            self.finish(req, result: result, rejected: false)
        }
    }

    // MARK: - Image Processing

    /// Recover each pixel's coverage as alpha, so the formula sits on any
    /// background. Black ink becomes the label colour of `style`; coloured ink
    /// (`\textcolor`) keeps its colour. The snapshot's own alpha cannot be used:
    /// whether a transparent page comes back clear or white depends on the OS, so
    /// it is flattened onto white first, which makes both cases the same.
    private static func transparentImage(_ cgImage: CGImage, scale: CGFloat, style: UIUserInterfaceStyle) -> UIImage? {
        let w = cgImage.width, h = cgImage.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }

        var labelR: CGFloat = 0, labelG: CGFloat = 0, labelB: CGFloat = 0
        UIColor.label.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            .getRed(&labelR, green: &labelG, blue: &labelB, alpha: nil)
        let label = (Int(labelR * 255), Int(labelG * 255), Int(labelB * 255))

        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            let least = min(r, g, b), most = max(r, g, b)
            let alpha = 255 - least
            if most - least <= 16 {
                // Grey: antialiased black ink.
                pixels[i] = UInt8(label.0 * alpha / 255)
                pixels[i + 1] = UInt8(label.1 * alpha / 255)
                pixels[i + 2] = UInt8(label.2 * alpha / 255)
            } else {
                // Premultiplied: what remains once the white behind it is removed.
                pixels[i] = UInt8(r - least)
                pixels[i + 1] = UInt8(g - least)
                pixels[i + 2] = UInt8(b - least)
            }
            pixels[i + 3] = UInt8(alpha)
        }
        guard let result = ctx.makeImage() else { return nil }
        return UIImage(cgImage: result, scale: scale, orientation: .up)
    }
}
