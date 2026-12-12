import SwiftUI
import WebKit

/// UIViewRepresentable wrapper that displays a `BrowserUseManager`'s WKWebView.
///
/// [FEAT-261108-05] The view is a slot: WebViewPlacement moves the tab's web
/// view in while this slot is the newest one in a window, and back to the
/// hidden composer anchor when it leaves - so the tab never drops out of the
/// window and is never reloaded.
struct BrowserWebView: UIViewRepresentable {
    let manager: BrowserUseManager

    func makeUIView(context: Context) -> WebViewSlotView {
        let slot = WebViewSlotView(kind: .sheet, webView: manager.webView)
        WebViewPlacement.shared.claim(slot)
        return slot
    }

    func updateUIView(_ uiView: WebViewSlotView, context: Context) {
        // The manager owns the webView; the slot keeps its claim.
        WebViewPlacement.shared.claim(uiView)
    }

    static func dismantleUIView(_ uiView: WebViewSlotView, coordinator: ()) {
        WebViewPlacement.shared.release(uiView)
    }
}
