//
//  WebPreviewSheet.swift
//  MinisApp
//
//  Safari-style full-screen web preview + half-sheet link preview,
//  plus the shared WKWebView holder that is re-parented between the
//  sheet and fullscreen presentations so the page isn't reloaded.
//  Extracted from AIChatView.swift.
//

import SwiftUI
import UIKit
import WebKit

private let webPreviewLogger = AppLogger(category: "WebPreview")

// MARK: - Shared WebView Holder (reused across sheet ↔ fullscreen)

/// Owns a single WKWebView and publishes its navigation state.
/// Both the sheet preview and the fullscreen Safari-style view share this instance
/// so the webview is re-parented rather than re-created on mode switch.
final class WebViewHolder: NSObject, ObservableObject {
    let webView: WKWebView
    @Published var pageTitle: String = ""
    @Published var currentURL: String = ""
    @Published var isLoading: Bool = false
    /// [T-ios-webview-error-ui] Non-nil when the current navigation failed
    /// (DNS/host/offline/timeout/TLS). The hosting view shows a Safari-style
    /// error overlay + Retry. Cleared when a load starts or finishes.
    @Published var loadError: WebLoadError?

    /// [FIX-261102-06] The page handles its own touches (see
    /// `WebPreviewPageScript`). Read synchronously by the sheet's dismiss
    /// arbitration, so not @Published.
    private(set) var pageOwnsGestures = false
    /// [FEAT-261102-02] For the current touch: whether it landed in an inner
    /// scroller that is not at its top. nil until the page answers; each
    /// touch starts unknown, so a late answer is never the last touch's.
    /// Read synchronously by the dismiss arbitration, so not @Published.
    private(set) var touchInScrolledContainer: Bool?

    /// [FEAT-261102-02] UIKit has a new touch; the page's answer follows.
    func noteTouchBegan() { touchInScrolledContainer = nil }

    private var observations: [NSKeyValueObservation] = []
    /// [FEAT-261108-03] Whether `setDesktopMode(true)` is in effect, so a
    /// floating window can go back to the mobile site when it shrinks.
    private(set) var desktopModeActive = false

    /// Pending navigation request — deferred until `startIfNeeded()` is
    /// called by the hosting SwiftUI view in `.onAppear`. See the comment
    /// inside `startIfNeeded()` for why we can't load at init-time.
    private var pendingURL: URL?
    private var pendingLocalFile: Bool = false
    private var didStart: Bool = false
    private var windowWaitRetries: Int = 0

    init(url: URL, localFile: Bool) {
        let config = WKWebViewConfiguration()
        // Match BrowserUseManager verbatim: shared process pool, default
        // data store, JS on, fullscreen enabled. This keeps the in-chat
        // preview in the same session (cookies, localStorage, HSTS state)
        // as the right-toolbar Open Browser and every agent tab.
        config.processPool = BrowserUseManager.sharedProcessPool
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.isElementFullscreenEnabled = true
        config.setURLSchemeHandler(BrowserUseManager.sharedMinisSchemeHandler, forURLScheme: "minis")

        // Bridge JS window.print() to the native print dialog, matching
        // BrowserUseManager so minis:// HTML opened from chat (which routes
        // through this holder, not the agent browser) can print too.
        config.userContentController.addUserScript(BrowserUseManager.printBridgeScript())
        config.userContentController.addUserScript(
            WKUserScript(source: WebPreviewPageScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false))

        if localFile {
            let prefs = config.preferences
            // [T-ios-mac-uncaught-nsexception] Both keys are UNDOCUMENTED WKPreferences
            // KVC keys. A raw setValue:forKey: throws NSUnknownKeyException the moment a
            // WebKit release stops backing one — uncatchable from Swift, so it terminates
            // the process. The sibling key below was already routed through the guard;
            // this one was not, which is the whole hazard (same object, same risk, one
            // line apart). Same treatment for both: keep the behaviour, survive removal.
            SafeKVCSetTrue.apply(prefs, key: "allowFileAccessFromFileURLs")
            SafeKVCSetTrue.apply(prefs, key: "allowUniversalAccessFromFileURLs")
        }

        webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = true

        super.init()

        // [T-ios-webview-error-ui] The holder is its own navigation delegate so
        // it can both keep the existing non-http scheme hand-off AND capture
        // load failures into `loadError` for the error overlay.
        webView.navigationDelegate = self

        // [T-ios-js-dialogs-256] Without a uiDelegate WebKit silently discards
        // alert()/confirm()/prompt(): confirm() returns false and prompt()
        // returns null with nothing shown. This is a user-driven preview, so
        // the dialogs are presented for real and the page waits for the answer.
        // (The agent browser deliberately does NOT do this — see
        // BrowserUseManager's WKUIDelegate.)
        webView.uiDelegate = self

        // Receive the window.print() bridge message. Weak proxy avoids a
        // retain cycle (controller → holder → webView → configuration → controller).
        config.userContentController.add(
            WeakScriptMessageHandler(self),
            name: BrowserUseManager.printMessageHandlerName
        )
        config.userContentController.add(WeakScriptMessageHandler(self), name: WebPreviewPageScript.handlerName)

        // Follow whatever the user picked in Browser Settings, using the
        // same UserDefaults keys as `BrowserTabPool.init`. Without this
        // the preview uses the default Mac Catalyst desktop UA, which
        // fingerprints as a different client than the agent/toolbar
        // browser and produces inconsistent cookie state across sessions.
        if !localFile {
            let defaults = UserDefaults.standard
            let profile: UserAgentProfile = {
                if let raw = defaults.string(forKey: "BrowserUserAgentProfile"),
                   let p = UserAgentProfile(rawValue: raw) { return p }
                return .mobileSafari
            }()
            let ua: String? = {
                if profile == .custom {
                    let custom = defaults.string(forKey: "BrowserCustomUserAgentString") ?? ""
                    return custom.isEmpty ? nil : custom
                }
                return profile.userAgentString
            }()
            if let ua {
                webView.customUserAgent = ua
            }
        }

        observations = [
            webView.observe(\.title) { [weak self] wv, _ in
                DispatchQueue.main.async {
                    if let t = wv.title, !t.isEmpty { self?.pageTitle = t }
                }
            },
            webView.observe(\.url) { [weak self] wv, _ in
                DispatchQueue.main.async {
                    self?.currentURL = wv.url?.absoluteString ?? ""
                }
            },
            webView.observe(\.isLoading) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.isLoading = wv.isLoading }
            }
        ]

        // Stash the URL. Deliberately do NOT call webView.load here — see
        // startIfNeeded() for the rationale.
        pendingURL = url
        pendingLocalFile = localFile
    }

    /// Start the deferred navigation. Must be called from the hosting
    /// view's `.onAppear`. The load itself is further delayed (polling
    /// every 50ms, up to ~2s) until `webView.window != nil`.
    ///
    /// Rationale: when the preview is presented via `.sheet(item:)` from
    /// inside a `.fullScreenCover` (the iSH terminal → `minis-open` flow
    /// on Mac Catalyst), SwiftUI attaches the webview to a superview
    /// before attaching it to a window. A WKWebView that calls `load()`
    /// while detached from a window enters a pathological state: WebKit
    /// fires `didFinish` on a stub page and then keeps re-issuing the
    /// original `http://…` request in a ~20ms loop, which users see as
    /// the sheet being stuck on a perpetual spinner. Waiting for window
    /// attachment avoids that branch and works identically on regular
    /// sheets (where `window` is already non-nil at `onAppear` time).
    func startIfNeeded() {
        guard !didStart, let url = pendingURL else { return }
        if webView.window != nil {
            didStart = true
            performLoad(url: url)
            return
        }
        windowWaitRetries += 1
        if windowWaitRetries > 40 { // ~2s
            didStart = true
            performLoad(url: url)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.startIfNeeded()
        }
    }

    private func performLoad(url: URL) {
        loadError = nil  // [T-ios-webview-error-ui] clear stale error on (re)load
        if pendingLocalFile {
            loadLocalFileBypassingCache(url)
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// [T-ios-webview-error-ui] Retry the URL that failed (or reload current).
    /// Used by the error overlay's "Try Again".
    func retryFailedLoad() {
        loadError = nil
        if let failed = pendingURL {
            performLoad(url: failed)
        } else {
            webView.reload()
        }
    }

    /// Load a local file while bypassing WebKit's cache.
    ///
    /// [T-ios-file-preview-stale-cache] When the agent rewrites a file in place
    /// (e.g. `pull_exec.py`, or an HTML report regenerated several times), the
    /// on-disk bytes change but the file:// URL string does not. WKWebView with a
    /// shared process pool + the persistent `.default()` website data store
    /// (see init) serves the previously cached body for that same file:// URL, so
    /// re-opening the preview shows an earlier version. `loadFileURL` offers no
    /// cache-policy control, so use `loadFileRequest` with
    /// `.reloadIgnoringLocalCacheData` to force WebKit to re-read the file from
    /// disk every time the preview is presented. Available iOS 15+.
    private func loadLocalFileBypassingCache(_ url: URL) {
        let readAccess = url.deletingLastPathComponent()
        if #available(iOS 15.0, *) {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            webView.loadFileRequest(req, allowingReadAccessTo: readAccess)
        } else {
            webView.loadFileURL(url, allowingReadAccessTo: readAccess)
        }
    }

    func reload() { loadError = nil; webView.reload() }
    func stopLoading() { webView.stopLoading() }

    /// Toggle desktop-mode UA for this preview session only. Does not touch
    /// UserDefaults — the next time the preview is opened it returns to the
    /// user's configured Browser Settings profile. Reloads the page so the
    /// server-side UA sniffing actually re-runs.
    func setDesktopMode(_ enabled: Bool) {
        desktopModeActive = enabled
        if enabled {
            webView.customUserAgent = UserAgentProfile.desktopSafari.userAgentString
        } else {
            let defaults = UserDefaults.standard
            let profile: UserAgentProfile = {
                if let raw = defaults.string(forKey: "BrowserUserAgentProfile"),
                   let p = UserAgentProfile(rawValue: raw) { return p }
                return .mobileSafari
            }()
            if profile == .custom {
                let custom = defaults.string(forKey: "BrowserCustomUserAgentString") ?? ""
                webView.customUserAgent = custom.isEmpty ? nil : custom
            } else {
                webView.customUserAgent = profile.userAgentString
            }
        }
        webView.reload()
    }
}

// MARK: - window.print() bridge

extension WebViewHolder {
    /// Present the system print dialog for the current page. Called both by
    /// the JS `window.print()` bridge and the preview "More" menu's Print item.
    func printPage() {
        PrintHelper.printWebView(webView, jobName: pageTitle)
    }
}

extension WebViewHolder: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == WebPreviewPageScript.handlerName {
            handlePageMessage(message.body)
            return
        }
        guard message.name == BrowserUseManager.printMessageHandlerName else { return }
        printPage()
    }

    /// [FIX-261102-06] Page errors reach the app log (a page that failed to
    /// run was otherwise silent), and a page that takes over touches gets them.
    private func handlePageMessage(_ body: Any) {
        guard let m = body as? [String: Any], let kind = m["kind"] as? String else { return }
        switch kind {
        case "log":
            let level = m["level"] as? String ?? "?"
            webPreviewLogger.warning("[WebPage] \(level): \(m["text"] as? String ?? "")")
        case "gestures":
            webPreviewLogger.info("[WebPage] page owns its gestures (\(m["why"] as? String ?? "?"))")
            setPageOwnsGestures(true)
        case "touch":
            touchInScrolledContainer = m["innerScrolled"] as? Bool
        default:
            break
        }
    }

    /// A swipe from the edge of a page that drags must stay the page's.
    private func setPageOwnsGestures(_ owns: Bool) {
        pageOwnsGestures = owns
        webView.allowsBackForwardNavigationGestures = !owns
    }
}

// BEGIN WebPreviewPageScript
/// [FIX-261102-06] Runs in every preview page before the page's own scripts.
///
/// Reports errors, and whether the page handles touches itself, so the native
/// gestures can step aside. A page counts when it says so in a way the browser
/// honours: `touch-action: none`, a touch listener that can cancel, or a
/// `gesturechange` listener. A pointer listener alone does not: without
/// `touch-action: none` the browser takes the drag from it anyway, and buttons
/// use them. The claim is per page: a new navigation starts unclaimed.
enum WebPreviewPageScript {
    static let handlerName = "minisPreviewPage"
    static let source = #"""
(function () {
    var handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.minisPreviewPage;
    if (!handler || window.__minisPreviewPage) { return; }
    window.__minisPreviewPage = true;
    function post(m) { try { handler.postMessage(m); } catch (e) {} }

    var logged = 0;
    function log(level, text) {
        if (logged >= 50) { return; }
        logged += 1;
        post({ kind: 'log', level: level, text: String(text).slice(0, 500) });
    }
    var consoleError = console.error;
    console.error = function () {
        try { log('console.error', Array.prototype.map.call(arguments, String).join(' ')); } catch (e) {}
        return consoleError.apply(this, arguments);
    };
    // Capturing: a script or image that fails to load does not bubble.
    addEventListener('error', function (e) {
        var t = e.target;
        log('error', e.message ? e.message + ' (' + e.filename + ':' + e.lineno + ')'
                               : 'failed to load ' + ((t && (t.src || t.href)) || 'a resource'));
    }, true);
    addEventListener('unhandledrejection', function (e) {
        log('rejection', (e.reason && e.reason.message) || e.reason);
    });

    var claimed = false;
    function claim(why) {
        if (claimed) { return; }
        claimed = true;
        post({ kind: 'gestures', why: why });
    }
    function ownsTouches(el) {
        return el && el.nodeType === 1 && getComputedStyle(el).touchAction === 'none';
    }
    var add = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function (type, listener, options) {
        try {
            var passive = options && typeof options === 'object' ? options.passive : undefined;
            // On window and document Safari makes touch listeners passive unless told otherwise.
            var root = this === window || this === document;
            var active = passive === false || (passive === undefined && !root);
            if ((type === 'touchmove' || type === 'touchstart') && active) { claim(type + ' listener'); }
            if (type === 'gesturechange') { claim('gesturechange listener'); }
        } catch (e) {}
        return add.apply(this, arguments);
    };
    function scan() {
        var all = document.getElementsByTagName('*');
        for (var i = 0; i < all.length && i < 3000; i++) {
            if (ownsTouches(all[i])) { claim('touch-action: none'); return; }
        }
    }
    add.call(window, 'load', function () { scan(); setTimeout(scan, 1000); });
    // Set later, from script: seen at the first touch on it, for the next drag.
    add.call(window, 'pointerdown', function (e) {
        for (var el = e.target; el && !claimed; el = el.parentElement) {
            if (ownsTouches(el)) { claim('touch-action: none'); }
        }
    }, true);

    // Whether a touch landed in something that scrolls by itself and is not
    // at its top, for the sheet's pull-down. The top document's own scroller
    // is the web view's scroll view, which the app reads directly; in a frame
    // it is an inner scroller like any other.
    function inScrolledContainer(target) {
        var page = window === window.top ? document.scrollingElement : null;
        for (var el = target; el && el.nodeType === 1; el = el.parentElement) {
            if (el === page || el.scrollTop <= 0 || el.scrollHeight <= el.clientHeight) { continue; }
            var y = getComputedStyle(el).overflowY;
            if (y === 'auto' || y === 'scroll') { return true; }
        }
        return false;
    }
    function reportTouch(e) {
        var inner = false;
        try { inner = inScrolledContainer(e.target); } catch (err) {}
        post({ kind: 'touch', innerScrolled: inner });
    }
    add.call(window, 'touchstart', reportTouch, { capture: true, passive: true });
    add.call(window, 'pointerdown', reportTouch, { capture: true, passive: true });
})();
"""#
}
// END WebPreviewPageScript

// MARK: - Shared "More" menu

/// The "..." menu shared between the sheet and fullscreen previews.
/// `url` is the original tap target (used for share / open-in-Safari /
/// copy-link). `desktopMode` is a per-preview toggle; flipping it calls
/// `holder.setDesktopMode(...)` and reloads.
struct WebPreviewMoreMenu: View {
    let url: URL
    @ObservedObject var holder: WebViewHolder
    let allowOpenInSafari: Bool
    @Binding var desktopMode: Bool
    @Binding var showShareSheet: Bool
    /// When non-nil, the menu shows an "Expand" entry that calls this. Sheet
    /// preview wires it up; fullscreen passes nil so the entry is hidden.
    var onExpand: (() -> Void)? = nil
    /// Inverse of `onExpand` — fullscreen preview wires it up to return to
    /// the sheet presentation. Sheet preview passes nil.
    var onCollapse: (() -> Void)? = nil
    /// Only the minis:// HTML preview wires this up — it triggers the
    /// existing `WebAppAddToHomeSheet` flow. http(s) previews pass nil so
    /// the entry is hidden (Safari shortcut sheets aren't reachable from
    /// inside our app anyway).
    var onAddToHomeScreen: (() -> Void)? = nil
    /// [FEAT-261108-03] Moves the page into a floating window; nil hides it.
    var onFloat: (() -> Void)? = nil

    var body: some View {
        Menu {
            if holder.isLoading {
                Button {
                    holder.stopLoading()
                } label: {
                    Label(AppLocalized("Stop"), systemImage: "xmark.circle")
                }
            } else {
                Button {
                    holder.reload()
                } label: {
                    Label(AppLocalized("Reload"), systemImage: "arrow.clockwise")
                }
            }
            if let onExpand {
                Button {
                    onExpand()
                } label: {
                    Label(AppLocalized("Fullscreen"), systemImage: "arrow.up.left.and.arrow.down.right")
                }
            }
            if let onCollapse {
                Button {
                    onCollapse()
                } label: {
                    Label(AppLocalized("Exit Fullscreen"), systemImage: "arrow.down.right.and.arrow.up.left")
                }
            }
            if let onFloat {
                Button {
                    onFloat()
                } label: {
                    Label(AppLocalized("Floating Window"), systemImage: "pip.enter")
                }
            }
            if let onAddToHomeScreen {
                Button {
                    onAddToHomeScreen()
                } label: {
                    Label(AppLocalized("Add to Home Screen"), systemImage: "rectangle.stack.badge.plus")
                }
            }
            Button {
                desktopMode.toggle()
                holder.setDesktopMode(desktopMode)
            } label: {
                if desktopMode {
                    Label(AppLocalized("Request Mobile Site"), systemImage: "iphone")
                } else {
                    Label(AppLocalized("Request Desktop Site"), systemImage: "desktopcomputer")
                }
            }
            if allowOpenInSafari {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Label(AppLocalized("Open in Safari"), systemImage: "safari")
                }
            }
            Button {
                holder.printPage()
            } label: {
                Label(AppLocalized("Print"), systemImage: "printer")
            }
            Button {
                showShareSheet = true
            } label: {
                Label(AppLocalized("Share"), systemImage: "square.and.arrow.up")
            }
            Button {
                UIPasteboard.general.string = url.absoluteString
            } label: {
                Label(AppLocalized("Copy Link"), systemImage: "doc.on.doc")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }
}

// MARK: - Navigation delegate (scheme hand-off + error capture)

extension WebViewHolder: WKNavigationDelegate {
    /// Prevents non-http schemes from loading inside the webview.
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "blob", "file"].contains(scheme) {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // [T-ios-webview-error-ui] Surface load failures as a Safari-style overlay
    // instead of a blank page. `didFailProvisionalNavigation` covers the
    // common ones the user reported (DNS not found, host unreachable, offline,
    // timeout — the server response never arrives); `didFail` covers failures
    // after a response started. A real load starting/finishing clears it.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if loadError != nil { loadError = nil }
        // [FIX-261102-06] The next page says for itself.
        if pageOwnsGestures { setPageOwnsGestures(false) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadError = nil
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        loadError = WebLoadError(error: error, failedURL: pendingURL)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadError = WebLoadError(error: error, failedURL: pendingURL)
    }
}

// MARK: - JS dialogs (alert / confirm / prompt)

/// [T-ios-js-dialogs-256] Presents real system dialogs for the page's
/// `alert()` / `confirm()` / `prompt()`.
///
/// Two rules govern every method here, because breaking either is worse than
/// the bug being fixed:
///
///  1. **The completion handler must be called exactly once.** WebKit traps on
///     a second call, and never calling it leaves the page's JS suspended
///     forever. Each handler is therefore wrapped in `DialogReply`, which
///     collapses repeat calls — a real hazard, since a UIAlertController can
///     be dismissed out from under us (sheet closing, scene backgrounding)
///     while its actions are still live.
///  2. **A dialog that cannot be presented must still answer.** If there is no
///     view controller to present from, we reply with the same default the
///     no-delegate behaviour used, rather than stranding the page.
extension WebViewHolder: WKUIDelegate {
    /// Single-shot wrapper around a WebKit completion handler.
    private final class DialogReply<T> {
        private let lock = NSLock()
        private var handler: ((T) -> Void)?
        init(_ handler: @escaping (T) -> Void) { self.handler = handler }
        func send(_ value: T) {
            lock.lock()
            let h = handler
            handler = nil
            lock.unlock()
            h?(value)
        }
    }

    /// The controller to present from: the one actually hosting this webview,
    /// walked up to its topmost presented descendant. Anchoring on the webview
    /// (rather than the key window's root) keeps the dialog attached to the
    /// preview that raised it, which matters while the preview is itself a
    /// sheet presented over the chat.
    private func dialogPresenter() -> UIViewController? {
        var responder: UIResponder? = webView
        var owner: UIViewController?
        while let r = responder {
            if let vc = r as? UIViewController { owner = vc; break }
            responder = r.next
        }
        if owner == nil {
            owner = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first?.rootViewController
        }
        guard var top = owner else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// Dialog title: the page title when there is one, else the host. Mirrors
    /// what Safari shows, and tells the user which page is asking.
    private var dialogTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        if let host = webView.url?.host, !host.isEmpty { return host }
        return ""
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let reply = DialogReply<Void> { completionHandler() }
        guard let presenter = dialogPresenter() else { reply.send(()); return }

        let alert = UIAlertController(title: dialogTitle, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
            reply.send(())
        })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let reply = DialogReply<Bool>(completionHandler)
        guard let presenter = dialogPresenter() else { reply.send(false); return }

        let alert = UIAlertController(title: dialogTitle, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            reply.send(false)
        })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
            reply.send(true)
        })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let reply = DialogReply<String?>(completionHandler)
        guard let presenter = dialogPresenter() else { reply.send(nil); return }

        let alert = UIAlertController(title: dialogTitle, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = defaultText
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            reply.send(nil)
        })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
            // JS distinguishes "" (user confirmed an empty box) from nil
            // (cancelled), so an empty field must still come back as "".
            reply.send(alert?.textFields?.first?.text ?? "")
        })
        presenter.present(alert, animated: true)
    }
}

/// Thin representable that places an existing WKWebView into SwiftUI without re-creating it.
/// [FEAT-261108-05] A slot of WebViewPlacement, the one owner of web view
/// moves, so a preview, its full-screen form and a floating window never
/// fight over the same WKWebView.
struct ReusableWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WebViewSlotView {
        let slot = WebViewSlotView(kind: .sheet, webView: webView)
        WebViewPlacement.shared.claim(slot)
        return slot
    }
    func updateUIView(_ uiView: WebViewSlotView, context: Context) {
        WebViewPlacement.shared.claim(uiView)
    }
    static func dismantleUIView(_ uiView: WebViewSlotView, coordinator: ()) {
        WebViewPlacement.shared.release(uiView)
    }
}

// MARK: - Sheet dismiss arbitration (gesture layer, synchronous)

/// [T-webview-preview-swipe-dismiss] Arbitrates the system sheet's
/// interactive-dismiss pan against the WKWebView's page content AT THE GESTURE
/// RECOGNITION LAYER — synchronously, in the same runloop, with no SwiftUI
/// round-trip.
///
/// The earlier approach flipped `.interactiveDismissDisabled` through a
/// `UILongPressGestureRecognizer → DispatchQueue.main.async → @State → SwiftUI
/// diff → UISheetPresentationController` chain. That chain adds ≥1–2 runloop
/// ticks of latency: on a FAST flick, the system dismiss pan crosses its
/// recognition threshold and `.began`s before the flag reaches the sheet, and
/// `interactiveDismissDisabled` cannot roll back an already-begun gesture — so
/// the preview dismissed mid-drag. Slow drags happened to work only because the
/// chain had time to settle first.
///
/// Instead: locate the sheet's dismiss pan and install ourselves as its
/// delegate (chaining the original so system behavior is untouched for the
/// cases we don't veto). In `gestureRecognizerShouldBegin(dismissPan)` we
/// synchronously return `false` when the touch is inside the web content — the
/// dismiss pan then fails to begin and the page owns the gesture. This decision
/// happens the instant UIKit evaluates the pan, so a flick can't outrun it.
///
/// A pull-down that STARTS on the nav bar (outside the web view) is left to the
/// original delegate → the sheet still dismisses there; the toolbar xmark and
/// the "…" menu Close are unaffected.
///
/// [FEAT-261102-02] A touch on the page no longer always stays with the page:
/// see `SheetPullRules`.
final class SheetDismissArbiter: NSObject, UIGestureRecognizerDelegate {
    private weak var webView: WKWebView?
    private weak var dismissPan: UIPanGestureRecognizer?
    private weak var originalDelegate: UIGestureRecognizerDelegate?
    private var retries = 0
    /// What the page says about its touches, for `SheetPullRules`.
    weak var holder: WebViewHolder?

    func attach(to webView: WKWebView) {
        self.webView = webView
        installIfPossible()
    }

    func detach() {
        // Restore the system's own delegate so a reused presentation isn't left
        // pointing at a torn-down arbiter.
        if let dismissPan, dismissPan.delegate === self {
            dismissPan.delegate = originalDelegate
        }
        dismissPan = nil
        originalDelegate = nil
        webView = nil
        retries = 0
    }

    /// The sheet's dismiss pan only exists once the presentation is on-window.
    /// Poll a few frames (like WebViewHolder.startIfNeeded) until it appears.
    private func installIfPossible() {
        guard dismissPan == nil, let webView else { return }
        if let pan = Self.findSheetDismissPan(from: webView) {
            originalDelegate = pan.delegate
            pan.delegate = self
            dismissPan = pan
            return
        }
        retries += 1
        if retries > 40 { return } // ~2s; give up quietly, .interactiveDismissDisabled fallback still armed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.installIfPossible()
        }
    }

    /// Walk from the web view up to the window, collecting pan recognizers on
    /// ancestor views, and pick the one owned by the sheet presentation
    /// machinery. The dismiss pan lives on a presentation-container ancestor
    /// (not on the web view or its scrollView) and its delegate/target is a
    /// `UISheetPresentationController`-family object — identify by that class
    /// name so we never grab the web view's own scroll/zoom pans.
    private static func findSheetDismissPan(from webView: WKWebView) -> UIPanGestureRecognizer? {
        let scrollPan = webView.scrollView.panGestureRecognizer
        var node: UIView? = webView.superview
        while let view = node {
            let hostName = String(describing: type(of: view))
            for gr in view.gestureRecognizers ?? [] {
                guard let pan = gr as? UIPanGestureRecognizer, pan !== scrollPan else { continue }
                // Identify the sheet dismiss pan by its delegate class (a
                // UISheetPresentationController-family object), the recognizer's
                // own debug description (carries its target class names), or the
                // host view's class — all PUBLIC/safe reads, no fragile KVC.
                let delegateName = pan.delegate.map { String(describing: type(of: $0)) } ?? ""
                let panDesc = pan.description
                let looksSheet =
                    delegateName.contains("Sheet") || delegateName.contains("Dismiss")
                    || panDesc.contains("Sheet") || panDesc.contains("Dismiss")
                    || hostName.contains("Sheet") || hostName.contains("Dimming")
                if looksSheet { return pan }
            }
            node = view.superview
        }
        return nil
    }

    // MARK: UIGestureRecognizerDelegate (chained to originalDelegate)

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === dismissPan, let webView {
            // Synchronous veto: if the touch is inside the live web content,
            // the page owns this gesture — don't let the sheet dismiss begin.
            let loc = gestureRecognizer.location(in: webView)
            if webView.bounds.contains(loc), !allowsDismiss(webView: webView) {
                return false
            }
        }
        // Anything else (or a touch outside the web content, e.g. the nav bar):
        // defer to the system's own decision.
        if let originalDelegate,
           originalDelegate.responds(to: #selector(UIGestureRecognizerDelegate.gestureRecognizerShouldBegin(_:))) {
            return originalDelegate.gestureRecognizerShouldBegin?(gestureRecognizer) ?? true
        }
        return true
    }

    private func allowsDismiss(webView: WKWebView) -> Bool {
        guard let pan = dismissPan, let holder else { return false }
        let velocity = pan.velocity(in: webView), moved = pan.translation(in: webView)
        return SheetPullRules.allowsDismiss(
            pageOwnsGestures: holder.pageOwnsGestures,
            direction: SheetPullRules.Pull(velocityX: velocity.x, velocityY: velocity.y,
                                           movedX: moved.x, movedY: moved.y),
            contentOffsetY: webView.scrollView.contentOffset.y,
            adjustedTopInset: webView.scrollView.adjustedContentInset.top,
            touchInScrolledContainer: holder.touchInScrolledContainer)
    }

    // Forward the other delegate callbacks the system relies on, so chaining
    // our delegate in doesn't change the sheet pan's relationship with sibling
    // recognizers (scroll views etc.).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        originalDelegate?.gestureRecognizer?(gestureRecognizer, shouldRecognizeSimultaneouslyWith: other) ?? false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        originalDelegate?.gestureRecognizer?(gestureRecognizer, shouldRequireFailureOf: other) ?? false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        originalDelegate?.gestureRecognizer?(gestureRecognizer, shouldBeRequiredToFailBy: other) ?? false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // [FEAT-261102-02] Before the touch can reach the page.
        if gestureRecognizer === dismissPan { holder?.noteTouchBegan() }
        return originalDelegate?.gestureRecognizer?(gestureRecognizer, shouldReceive: touch) ?? true
    }
}

// BEGIN SheetPullRules
/// [FEAT-261102-02] Who gets a pull that starts on a previewed page: the sheet
/// or the page. The page comes first, and the sheet gets what the page would
/// have no use for:
///
/// 1. A page that handles its own touches (a 3D view, a map) keeps them all.
/// 2. A downward pull with the page at its top, and nothing under the finger
///    still able to scroll up, closes the sheet.
/// 3. Everything else is the page's: mid-page, an upward or sideways drag, an
///    inner scroller (a chat, a code block) away from its top.
///
/// `touchInScrolledContainer` is nil when the page's answer has not arrived:
/// that goes to the page too, as a lost pull costs less than a closed sheet.
enum SheetPullRules {
    /// Slack on "at the top": a page at rest can sit a fraction of a point off.
    static let topTolerance: CGFloat = 1

    /// A pull. The velocity says the direction; at the very start of a
    /// gesture it can still be zero, and then the distance moved does.
    struct Pull {
        var velocityX: CGFloat, velocityY: CGFloat
        var movedX: CGFloat, movedY: CGFloat

        var isDownward: Bool {
            let useVelocity = velocityX != 0 || velocityY != 0
            let x = useVelocity ? velocityX : movedX
            let y = useVelocity ? velocityY : movedY
            return y > 0 && y >= abs(x)
        }
    }

    static func isAtTop(contentOffsetY: CGFloat, adjustedTopInset: CGFloat) -> Bool {
        contentOffsetY <= -adjustedTopInset + topTolerance
    }

    static func allowsDismiss(pageOwnsGestures: Bool,
                              direction: Pull,
                              contentOffsetY: CGFloat,
                              adjustedTopInset: CGFloat,
                              touchInScrolledContainer: Bool?) -> Bool {
        if pageOwnsGestures { return false }
        guard direction.isDownward,
              isAtTop(contentOffsetY: contentOffsetY, adjustedTopInset: adjustedTopInset) else { return false }
        return touchInScrolledContainer == false
    }
}
// END SheetPullRules

/// Installs a `SheetDismissArbiter` on the shared WKWebView's sheet dismiss pan.
/// Zero-size overlay — purely a hook onto the presentation gesture layer.
struct WebViewDismissArbiterGate: UIViewRepresentable {
    let holder: WebViewHolder

    func makeCoordinator() -> SheetDismissArbiter { SheetDismissArbiter() }

    func makeUIView(context: Context) -> UIView {
        context.coordinator.holder = holder
        context.coordinator.attach(to: holder.webView)
        return UIView(frame: .zero)
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.holder = holder
        context.coordinator.attach(to: holder.webView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: SheetDismissArbiter) {
        coordinator.detach()
    }
}

// MARK: - Safari-style Full-Screen Web Preview

/// Pure immersive fullscreen preview — no chrome at all. The user enters
/// this from the sheet preview's "..." menu (Fullscreen) and exits by
/// swiping down from the top edge; the host swaps back to the sheet
/// preview via `onCollapse` so all the menu actions (share, reload,
/// desktop-mode, …) are reachable again.
struct MinisSafariView: View {
    @StateObject private var holder: WebViewHolder
    let shareURL: URL
    let isLocalFile: Bool
    let onCollapse: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0

    @State private var showShareSheet: Bool = false

    /// [FEAT-261108-03 G11] `holder`: a floating window's page, opened again
    /// from its icon in full screen - the same web view, no reload.
    init(url: URL, localFile: Bool, onCollapse: (() -> Void)? = nil, holder: WebViewHolder? = nil) {
        _holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: localFile))
        self.shareURL = url
        self.isLocalFile = localFile
        self.onCollapse = onCollapse
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ReusableWebView(webView: holder.webView)
                .onAppear {
                    holder.startIfNeeded()
                    // Immersive mode: take over the full screen, no
                    // status-bar / home-indicator insets. The chat sheet
                    // preview path shares the same WKWebView instance,
                    // so flip the inset behavior back when we leave.
                    holder.webView.scrollView.contentInsetAdjustmentBehavior = .never
                    holder.webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
                }
                .onDisappear {
                    holder.webView.scrollView.contentInsetAdjustmentBehavior = .automatic
                    holder.webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = true
                }
                .ignoresSafeArea()

            // [T-ios-webview-error-ui] Error overlay over the blank web view.
            if let err = holder.loadError {
                WebLoadErrorOverlay(error: err) { holder.retryFailedLoad() }
                    .ignoresSafeArea()
            }

            // Always-on floating "…" menu button in the bottom-right
            // corner. Doesn't toggle on accidental taps — the user has
            // to deliberately hit the 44pt target. Menu carries the
            // four immersive actions (exit fullscreen, reload, share,
            // close).
            menuButton
                .padding(.trailing, 18)
                .padding(.bottom, 18) // clears the home-indicator gutter
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : nil)
        .sheet(isPresented: $showShareSheet) {
            MinisShareSheet(url: shareURL)
        }
    }

    @ViewBuilder
    private var menuButton: some View {
        Menu {
            // Exit fullscreen — only meaningful when there's a sheet
            // to return to. In standalone presentations this would
            // duplicate Close, so we omit it.
            if onCollapse != nil {
                Button {
                    exitFullscreen(returnToSheet: true)
                } label: {
                    Label(AppLocalized("Exit Fullscreen"), systemImage: "arrow.down.right.and.arrow.up.left")
                }
            }
            // [FEAT-261108-03] Full screen -> floating window, same web view.
            if FloatingWindowStore.shared.canFloatInActiveChat {
                Button {
                    let content = FloatingWebContent(holder: holder, url: shareURL, isLocalFile: isLocalFile)
                    content.opensFullScreen = true   // [G11] reopens in full screen
                    if FloatingWindowStore.shared.openInActiveChat(content, after: 0.45) { dismiss() }
                } label: {
                    Label(AppLocalized("Floating Window"), systemImage: "pip.enter")
                }
            }
            Button {
                reload()
            } label: {
                Label(AppLocalized("Reload"), systemImage: "arrow.clockwise")
            }
            Button {
                holder.printPage()
            } label: {
                Label(AppLocalized("Print"), systemImage: "printer")
            }
            Button {
                showShareSheet = true
            } label: {
                Label(AppLocalized("Share"), systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                exitFullscreen(returnToSheet: false)
            } label: {
                Label(AppLocalized("Close"), systemImage: "xmark")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        }
        .accessibilityLabel("More")
    }

    private func reload() {
        if let url = holder.webView.url ?? URL(string: shareURL.absoluteString) {
            // For local files reload() can race when the resource was
            // re-bundled out from under us; loadFileURL is the safer
            // fallback that re-grants read-access too.
            if isLocalFile && url.isFileURL {
                // [T-ios-file-preview-stale-cache] Bypass WebKit's cache so a
                // manual Reload of an in-place-rewritten local file shows the
                // current disk bytes, not the cached body.
                if #available(iOS 15.0, *) {
                    var req = URLRequest(url: url)
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    holder.webView.loadFileRequest(req, allowingReadAccessTo: url.deletingLastPathComponent())
                } else {
                    holder.webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
                }
            } else {
                holder.webView.reload()
            }
        }
    }

    private func exitFullscreen(returnToSheet: Bool) {
        if returnToSheet, let onCollapse {
            onCollapse()
        } else {
            dismiss()
        }
    }
}

// MARK: - Sheet Link Preview

struct MinisLinkPreviewView: View {
    let url: URL
    let browserPool: BrowserTabPool?
    var onExpand: ((WebViewHolder) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0
    @StateObject private var holder: WebViewHolder
    @State private var showShareSheet = false
    @State private var desktopMode: Bool = false
    /// [FEAT-261108-03] A long pull-down floats the page (FloatingPullRules).
    @StateObject private var pull = FloatingSheetPullState()

    /// [FEAT-261108-03 G10] `holder`: a floating window's page, opened again
    /// from its icon - the same web view, no reload.
    init(url: URL, browserPool: BrowserTabPool?, onExpand: ((WebViewHolder) -> Void)? = nil,
         holder: WebViewHolder? = nil) {
        self.url = url
        self.browserPool = browserPool
        self.onExpand = onExpand
        _holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: false))
    }

    var body: some View {
        NavigationStack {
            ReusableWebView(webView: holder.webView)
                // [T-webview-preview-swipe-dismiss] Arbitrate the sheet's
                // interactive-dismiss pan against page content at the gesture
                // layer (synchronous, no SwiftUI round-trip) so a fast flick
                // inside the content can't be hijacked into a dismiss.
                .background(
                    WebViewDismissArbiterGate(holder: holder)
                        .frame(width: 0, height: 0)
                )
                // [T-ios-webview-error-ui] Safari-style error overlay + Retry.
                .overlay {
                    if let err = holder.loadError {
                        WebLoadErrorOverlay(error: err) { holder.retryFailedLoad() }
                    }
                }
                .onAppear { holder.startIfNeeded() }
                // [FEAT-261108-03] Pull down to float: the pull's length,
                // its hint, and the float when the sheet goes away after one.
                .background(FloatingSheetPullGate(state: pull).frame(width: 0, height: 0))
                .overlay(alignment: .top) { FloatingPullHint(hint: pull.hint).padding(.top, 8) }
                .onDisappear { if pull.consumeFloatOnDismiss() { floatAfterPull() } }
                .onAppear { pull.onArmedButStayed = { floatPage() } }
                // Only ignore the keyboard inset — keeping the top safe area
                // so the NavigationStack's navigation bar reliably pushes
                // page content down instead of floating over it. Used to be
                // `.ignoresSafeArea()`: inside a `.sheet` that happened to
                // work because the sheet chrome provided the inset anyway,
                // but inside a `.fullScreenCover` (see ToolLiveSheet's
                // `$linkPreviewURL` path) the full-screen hosting controller
                // laid the web view out under the toolbar, so the ChatGPT
                // header etc. ended up hidden behind our own toolbar.
                .ignoresSafeArea(.keyboard)
                .navigationTitle(holder.pageTitle.isEmpty ? (url.host ?? url.absoluteString) : holder.pageTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { pull.disarm(); dismiss() } label: {
                            Image(systemName: "xmark")
                        }
                    }
                    if canFloat {
                        ToolbarItem(placement: .primaryAction) {
                            Button { floatPage() } label: {
                                Image(systemName: "pip.enter")
                            }
                            .accessibilityLabel(AppLocalized("Floating Window"))
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        WebPreviewMoreMenu(
                            url: url,
                            holder: holder,
                            allowOpenInSafari: true,
                            desktopMode: $desktopMode,
                            showShareSheet: $showShareSheet,
                            onExpand: { onExpand?(holder) },
                            onFloat: canFloat ? { floatPage() } : nil
                        )
                    }
                }
        }
        .presentationDetents([.large])
        // [T-ios-html-preview-wide-sheet] Widen to a page-style sheet on
        // iPad/Mac, reusing the shared modifier from AIChatView.swift. iPhone
        // unaffected (presentationSizing is iOS18+ and .page only affects
        // iPad/Mac form sheets).
        .modifier(WideSheetSizingModifier())
        .presentationDragIndicator(.hidden)
        // [T-webview-preview-swipe-dismiss] Interactive-dismiss arbitration is
        // now done at the gesture layer by WebViewDismissArbiterGate (above),
        // which vetoes the sheet dismiss pan synchronously when the touch is on
        // page content — fast flicks included. No `.interactiveDismissDisabled`
        // binding here: that SwiftUI round-trip was too slow to catch a flick,
        // and leaving dismiss enabled preserves nav-bar pull-down + xmark.
        .preferredColorScheme(appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : nil)
        .sheet(isPresented: $showShareSheet) {
            MinisShareSheet(url: url)
        }
    }

    /// [FEAT-261108-03] Offered only in a local chat with floating windows on;
    /// a remote chat keeps the sheet.
    private var canFloat: Bool { FloatingWindowStore.shared.canFloatInActiveChat }

    /// The sheet goes away and the same web view moves into a floating window.
    private func floatPage() {
        let content = FloatingWebContent(holder: holder, url: url, isLocalFile: false)
        if FloatingWindowStore.shared.openInActiveChat(content, after: 0.45) { dismiss() }
    }

    /// The sheet was pulled away: it is already gone, so the page moves now.
    private func floatAfterPull() {
        let content = FloatingWebContent(holder: holder, url: url, isLocalFile: false)
        FloatingWindowStore.shared.openInActiveChat(content, after: 0.1)
    }
}
