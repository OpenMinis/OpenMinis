// Tests for [FEAT-261108-03] M3: web pages and images in floating windows,
// and the entry points that put them there. Source guards: the floating web
// window re-parents the preview's own WKWebView (one superview, taken only
// after the preview dismissed), the page keeps its user agent ([G7]: one
// window size, nothing to switch), hidden pages stop their media, and every entry point is offered only
// in a local chat with the switch on.
// Standalone: `swift FloatingWebImageTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let web = src("Views/Chat/AIChatView/Floating/FloatingWebContent.swift")
let image = src("Views/Chat/AIChatView/Floating/FloatingImageContent.swift")
let store = src("Views/Chat/AIChatView/Floating/FloatingWindowStore.swift")
let host = src("Views/Chat/AIChatView/Floating/FloatingWindowHost.swift")
let sheet = src("Views/Chat/WebPreviewSheet.swift")
let media = src("Views/Chat/MinisMediaViews.swift")
let preview = src("Views/Chat/Media/ImagePreview.swift")
let gallery = src("Views/Chat/Media/MessageImageGallery.swift")
check("sources readable", [web, image, store, host, sheet, media, preview, gallery].allSatisfy { !$0.isEmpty })

print("▶️  the web view moves, it is not re-created")
// [G10] Changed: the floating window no longer has a web container of its
// own; a tap on its icon opens the page's own sheet on the same holder.
check("[G10] the window keeps the preview's holder and reopens the page's own sheet on it",
      web.contains("init(holder: WebViewHolder, url: URL, isLocalFile: Bool)")
      && web.contains("MinisLinkPreviewView(url: url, browserPool: nil, onExpand: expand, holder: holder)")
      && web.contains("MinisHTMLPreviewView(fileURL: url, onExpand: expand, holder: holder)"))
// [FEAT-261108-05] The move is made by WebViewPlacement, the one owner of
// web view containers (WebViewWindowAnchorTests covers its state machine).
let owner = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
check("one superview, one mover: the owner adds it (addSubview takes it from the old parent)",
      owner.contains("container.addSubview(webView)") && !web.contains("addSubview("))
check("the reopened sheet's container is a slot of the owner, which keeps claim order",
      sheet.contains("WebViewSlotView(kind: .sheet, webView: webView)")
      && owner.contains("override func didMoveToWindow() {\n        super.didMoveToWindow()\n        WebViewPlacement.shared.slotWindowChanged(self)"))
check("closing the window lets go through the owner (it only takes down a view it placed)",
      web.contains("WebViewPlacement.shared.releaseAllSlots(of: holder.webView)") && !web.contains("removeFromSuperview()")
      && owner.contains("guard current is WebViewAnchorHostView || current is WebViewSlotView else { return }"))
check("the window opens after the sheet / cover finished dismissing",
      sheet.contains("openInActiveChat(content, after: 0.45) { dismiss() }")
      && media.contains("openInActiveChat(content, after: 0.45) { dismiss() }")
      && store.contains("DispatchQueue.main.asyncAfter(deadline: .now() + delay)"))
check("[G10] a page floated straight to its icon (--float) loads when its sheet opens",
      sheet.contains(".onAppear { holder.startIfNeeded() }"))

print("▶️  viewport and background")
// [G7] Changed: the small window (mobile site) and the maximized one
// (desktop site) are now one expanded window, so the floating page no longer
// switches its user agent - and so never reloads for it.
check("[G7] the page keeps the user agent it had in the preview (no switch, no reload)",
      !web.contains("setDesktopMode(") && !web.contains("maximizedDidChange"))
check("the holder remembers desktop mode", sheet.contains("desktopModeActive = enabled"))
check("a hidden page stops its media; resumes when shown",
      web.contains("holder.webView.setAllMediaPlaybackSuspended(true)") && web.contains("holder.webView.setAllMediaPlaybackSuspended(false)"))
check("JS dialogs / menus of a floating page take touches", host.contains("rootViewController?.presentedViewController != nil")
      && host.contains("String(describing: type(of: $0)).contains(\"ContextMenu\")"))

print("▶️  entry points (only in a local chat, switch on)")
check("link preview: toolbar button + menu item", sheet.contains("private var canFloat: Bool { FloatingWindowStore.shared.canFloatInActiveChat }")
      && sheet.contains("onFloat: canFloat ? { floatPage() } : nil"))
check("HTML preview: toolbar button + menu item", media.contains("onFloat: FloatingWindowStore.shared.canFloatInActiveChat ? { floatPage() } : nil")
      && media.contains("FloatingWebContent(holder: holder, url: fileURL, isLocalFile: true)"))
check("full-screen page: menu item, same web view", sheet.contains("FloatingWebContent(holder: holder, url: shareURL, isLocalFile: isLocalFile)"))
check("single image and gallery: a button in the top bar",
      preview.contains("floatImage()") && gallery.contains("FloatingImageContent(items: items, startIndex: currentIndex, aspect: aspect)"))
check("no chat on screen (remote chat, list) → no entry, the sheet stays",
      store.contains("FloatingWindowSettings.isEnabled && activeSessionKey != nil")
      && store.contains("guard canFloatInActiveChat, let key = activeSessionKey else { return false }"))

print("▶️  image window")
// [G10] Changed: zoom and paging are the chat gallery's own, opened from the icon.
check("[G10] the image window opens the chat's gallery at the image last shown",
      image.contains("MessageImageGallery(items: items, startIndex: currentIndex)"))
check("files are decoded at display size", image.contains("downsampleImageData($0, maxPixelSize: 2048)"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
