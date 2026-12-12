//
//  FloatingWebContent.swift
//  MinisApp
//
//  [FEAT-261108-03] A web page (http/https link, minis-open URL, or a local
//  .html file) in a floating window.
//
//  The page is the preview's own WKWebView: WebViewHolder owns it and the
//  floating window keeps the holder, so floating a page and opening it again
//  neither reloads nor loses it. [G10] A tap on the icon opens the page's own
//  preview again - the link sheet (MinisLinkPreviewView) or, for a local
//  file, the HTML sheet (MinisHTMLPreviewView) - built on this same holder;
//  the sheet's ReusableWebView claims the web view through WebViewPlacement
//  (FEAT-261108-05), as any sheet does. The page keeps its user agent.
//

import SwiftUI
import UIKit
import WebKit

private let logger = AppLogger(category: "FloatingWindow")

@MainActor
final class FloatingWebContent: FloatingContent {
    let holder: WebViewHolder
    let url: URL
    let isLocalFile: Bool
    /// [G11] The page was floated from the full-screen browser
    /// (MinisSafariView), not from its sheet: it reopens in that form.
    var opensFullScreen = false

    var kind: FloatingContentKind { .web }
    /// A phone-shaped page: the mobile site lays out for it.
    var aspectRatio: CGFloat { 0.62 }
    var title: String {
        if !holder.pageTitle.isEmpty { return holder.pageTitle }
        return isLocalFile ? url.lastPathComponent : (url.host ?? url.absoluteString)
    }

    init(holder: WebViewHolder, url: URL, isLocalFile: Bool) {
        self.holder = holder
        self.url = url
        self.isLocalFile = isLocalFile
    }

    /// A page that is not loaded yet (minis-open --float).
    convenience init(url: URL, isLocalFile: Bool) {
        self.init(holder: WebViewHolder(url: url, localFile: isLocalFile), url: url, isLocalFile: isLocalFile)
    }

    /// [G10] The page's own preview, on this same web view (no reload).
    /// [G11] In the form it was floated from - the link / HTML sheet or the
    /// full-screen browser - with its switch to the other form working, as
    /// in the chat (there "Fullscreen" builds a new browser; here it keeps
    /// the page).
    func makeOriginalPreview() -> FloatingOriginalPreview? {
        if opensFullScreen {
            let view = MinisSafariView(url: url, localFile: isLocalFile, onCollapse: { [weak self] in
                self?.switchForm(fullScreen: false)
            }, holder: holder)
            return FloatingOriginalPreview(view: AnyView(view), style: .fullScreen)
        }
        let expand: (WebViewHolder) -> Void = { [weak self] _ in self?.switchForm(fullScreen: true) }
        let view: AnyView = isLocalFile
            ? AnyView(MinisHTMLPreviewView(fileURL: url, onExpand: expand, holder: holder))
            : AnyView(MinisLinkPreviewView(url: url, browserPool: nil, onExpand: expand, holder: holder))
        return FloatingOriginalPreview(view: view, style: .sheet)
    }

    private func switchForm(fullScreen: Bool) {
        opensFullScreen = fullScreen
        FloatingWindowStore.shared.switchPresentation(of: self)
    }

    /// The same page: the same web view.
    func isSameItem(as other: FloatingContent) -> Bool {
        (other as? FloatingWebContent)?.holder === holder
    }

    /// Floated again from the full-screen browser or from the sheet.
    func takeState(from other: FloatingContent) {
        if let other = other as? FloatingWebContent { opensFullScreen = other.opensFullScreen }
    }

    func suspend() {
        // Off screen (another chat, the list): media stops; WebKit throttles
        // the timers of a page that is out of the window on its own.
        holder.webView.pauseAllMediaPlayback()
        holder.webView.setAllMediaPlaybackSuspended(true)
    }

    func resume() {
        holder.webView.setAllMediaPlaybackSuspended(false)
    }

    func close() {
        holder.webView.stopLoading()
        holder.webView.pauseAllMediaPlayback()
        WebViewPlacement.shared.releaseAllSlots(of: holder.webView)
        logger.info("[FloatingWeb] closed \(isLocalFile ? "local page" : (url.host ?? "page"))")
    }

    /// [G7] The viewport as it is drawn, at its real size: only while the
    /// page is on screen (its sheet, as it floats back). Off screen a WKWebView renders nothing
    /// worth showing, so there is no picture then.
    func snapshot(_ done: @escaping (UIImage?) -> Void) {
        let web = holder.webView
        guard web.window != nil, web.bounds.width > 1, web.bounds.height > 1 else { return done(nil) }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        web.takeSnapshot(with: config) { image, error in
            if let error { logger.info("[FloatingWeb] snapshot failed: \(error.localizedDescription)") }
            done(image)
        }
    }

    /// [G7] The page as its sheet showed it, scaled down - the snapshot,
    /// never the web view itself.
    func makePreview(snapshot: UIImage?) -> UIViewController {
        FloatingPreviewController.make(image: snapshot, aspect: aspectRatio, symbol: bubbleSymbol, title: title)
    }
}
