import WebKit

/// `WKWebView` layout and focus calls that differ between UIKit and AppKit.
extension WKWebView {
    /// Lays the web view out now, after a frame change. iOS:
    /// `setNeedsLayout()` + `layoutIfNeeded()`. macOS: `needsLayout` +
    /// `layoutSubtreeIfNeeded()`.
    func layoutNow() {
        #if os(iOS)
        setNeedsLayout()
        layoutIfNeeded()
        #else
        needsLayout = true
        layoutSubtreeIfNeeded()
        #endif
    }

    /// Ends text editing in the web view. iOS: `endEditing(true)` (releases
    /// the keyboard). macOS: gives up first responder if the web view holds it.
    func endEditingNow() {
        #if os(iOS)
        endEditing(true)
        #else
        if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) {
            window.makeFirstResponder(nil)
        }
        #endif
    }
}
