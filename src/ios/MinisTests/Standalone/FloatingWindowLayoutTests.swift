// Tests for [FEAT-261108-03] in-app floating windows: [G7] the two states
// (expanded / icon), where icons go and what they keep clear of, per-chat
// grouping with the replace-oldest cap, the draft → real id move, and which
// windows show / hide when the chat on screen changes. Compiles the real FloatingWindowLayout + FloatingWindowRegistry
// blocks on their own, plus source guards on the host window.
// Standalone: `swift FloatingWindowLayoutTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let dir = "Views/Chat/AIChatView/Floating/"
let layout = src(dir + "FloatingWindowLayout.swift")
let registry = src(dir + "FloatingWindowRegistry.swift")
let host = src(dir + "FloatingWindowHost.swift")
let store = src(dir + "FloatingWindowStore.swift")
let chrome = src(dir + "FloatingWindowChrome.swift")
check("sources readable", !layout.isEmpty && !registry.isEmpty && !host.isEmpty && !store.isEmpty && !chrome.isEmpty)

func block(_ s: String, _ name: String) -> String? {
    guard let b = s.range(of: "// BEGIN \(name)"), let e = s.range(of: "// END \(name)") else { return nil }
    return String(s[b.lowerBound..<e.lowerBound])
}
guard let layoutCode = block(layout, "FloatingWindowLayout"), let registryCode = block(registry, "FloatingWindowRegistry") else {
    print("❌ BEGIN/END blocks not found"); exit(1)
}

print("▶️  the host window (source guards)")
check("own UIWindow above the app window and its sheets, below alerts / Always On",
      host.contains("w.windowLevel = .normal + 10"))
check("never key: shown with isHidden = false, no makeKey anywhere",
      host.contains("w.isHidden = false") && !host.contains(".makeKey()") && !host.contains("makeKeyAndVisible"))
check("touches outside the windows fall through (hitTest nil)",
      host.contains("return interactiveFrames.contains(where: { $0.contains(point) })"))
check("status bar / rotation follow the app window, not the floating one",
      host.contains("override var childForStatusBarStyle: UIViewController? { appTopController }")
      && host.contains("appTopController?.supportedInterfaceOrientations"))
check("the keyboard height is measured and pushed to the layout", host.contains("store.setKeyboardHeight("))
check("pass-through frames follow every move", chrome.contains("FloatingWindowHost.shared.syncInteractiveFrames()"))
// [G7] Two states, no small window.
let bubbleSrc = src(dir + "FloatingBubble.swift")
let web = src(dir + "FloatingWebContent.swift"), image = src(dir + "FloatingImageContent.swift")
let video = src(dir + "FloatingVideoContent.swift"), audio = src(dir + "FloatingAudioContent.swift")
// [G10] Changed from G7 (owner: expanding must give back the original
// component, not a floating frame around it): the states are "its preview
// is open" and "icon"; the floating frame and its controls are gone.
check("[G10] two states (preview open / icon); every window opens as its icon",
      store.contains("enum FloatingWindowMode: Equatable {\n    case presented, minimized\n}")
      && store.contains("@Published var mode: FloatingWindowMode = .minimized"))
check("[G10] tap on the icon presents the content's own preview from the app window, as a chat does",
      chrome.contains("onTap: { store.expand(model) }")
      && store.contains("model.content.makeOriginalPreview()") && store.contains("FloatingWindowHost.shared.presentOriginal(preview, onWillDismiss:")
      && host.contains("top.present(host, animated: true)") && host.contains("host.modalPresentationStyle = .pageSheet")
      && host.contains("host.modalPresentationStyle = .overFullScreen"))
check("[G10] the original components on the same objects: web sheets on the same holder, the gallery, the player on the same player, the audio sheet",
      web.contains("MinisLinkPreviewView(url: url, browserPool: nil, onExpand: expand, holder: holder)")
      && web.contains("MinisHTMLPreviewView(fileURL: url, onExpand: expand, holder: holder)")
      && image.contains("MessageImageGallery(items: items, startIndex: currentIndex)")
      && video.contains("MinisVideoFullscreenPlayer(fileURL: fileURL, externalPlayer: player)")
      && audio.contains("MinisAudioPreviewView(fileURL: fileURL)")
      && src("Views/Chat/WebPreviewSheet.swift").contains("_holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: false))")
      && src("Views/Chat/MinisMediaViews.swift").contains("_holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: fileURL, localFile: true))"))
check("[G10] floating the reopened preview goes back to the same icon (no second window); a plain dismissal does too",
      store.contains("if returnToIcon(sameAs: content) { return true }")
      && store.contains("if let existing = presentedModel(sameAs: content) {")
      && src("Views/Chat/Media/VideoPlayer.swift").contains("FloatingWindowStore.shared.returnToIcon(where: { ($0 as? FloatingVideoContent)?.mediaId == mediaId })")
      && store.contains("self.returnToIcon(model, from: nil)") && host.contains("isBeingDismissed || presentingViewController == nil"))
check("[G10] the floating frame is gone: no expanded window, controls, capsule or content bodies",
      !chrome.contains("func window(frame") && !chrome.contains("controls(scale:") && !layout.contains("maximizedFrame")
      && !(web + image + video).contains("makeView(window:") && !web.contains("FloatingWebContainer")
      && !src(dir + "FloatingGlassControls.swift").contains("FloatingGlassCapsule"))
check("[G10] while a window's preview is open no icon is drawn or takes a touch (they would cover the preview)",
      chrome.contains("let icons = store.iconsOnScreen") && store.contains("iconsOnScreen.map")
      && store.contains("if visibleWindows.contains(where: { $0.mode == .presented }) { return [] }"))
check("[G7] the small window's machinery is gone (drag / pinch / grip / corners / content touch switch)",
      !chrome.contains("titleDrag") && !chrome.contains("windowPinch") && !chrome.contains("resizeHandle")
      && !layout.contains("gripResizedFrame") && !layout.contains("pinchedFrame") && !layout.contains("enum FloatingCorner")
      && !(web + image + video + audio).contains("floatingContentInteractive")
      && !(web + image + video + audio).contains("gripClearance"))
check("[G11] a page reopens in the form it was floated from; its Fullscreen / Exit Fullscreen work on the same web view",
      web.contains("var opensFullScreen = false")
      && web.contains("MinisSafariView(url: url, localFile: isLocalFile, onCollapse: { [weak self] in")
      && web.contains("MinisLinkPreviewView(url: url, browserPool: nil, onExpand: expand, holder: holder)")
      && web.contains("MinisHTMLPreviewView(fileURL: url, onExpand: expand, holder: holder)")
      && web.contains("FloatingWindowStore.shared.switchPresentation(of: self)")
      && store.contains("func switchPresentation(of content: FloatingContent)") && store.contains("guard !model.switchingForm else { return }")
      && src("Views/Chat/WebPreviewSheet.swift").contains("content.opensFullScreen = true")
      && src("Views/Chat/WebPreviewSheet.swift").contains("_holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: localFile))"))
check("[G11] the gallery reports its page, so the icon reopens it there after a float or a plain close",
      image.contains("MessageImageGallery(items: items, startIndex: currentIndex) { [weak self] in")
      && src("Views/Chat/Media/MessageImageGallery.swift").contains("onPageChange?(currentIndex)"))
let doc = src(dir + "FloatingDocumentContent.swift"), factory = src(dir + "FloatingContentFactory.swift")
check("[G12] text / code / Markdown / PDF-Office float: a document kind with the file type's symbol",
      store.contains("case document") && doc.contains("case .markdown: return \"doc.text\"")
      && doc.contains("ext == \"pdf\" ? \"doc.richtext\" : \"doc\"")
      && doc.contains("\"chevron.left.forwardslash.chevron.right\" : \"doc.plaintext\""))
check("[G12] entry points: the text and Markdown sheets, QuickLook, --float and the long-press menu",
      src("Views/Chat/MinisMediaViews.swift").contains("FloatingDocumentButton(fileURL: fileURL, form: .text, sessionId: nil)")
      && src("Views/Chat/MinisMediaViews.swift").contains("FloatingDocumentButton(fileURL: fileURL, form: .markdown, sessionId: sessionId)")
      && src("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift").contains("FloatingQuickLookController.present(safe)")
      && factory.contains("FloatingDocumentContent.form(forExtension: ext) != nil")
      && factory.contains("return FloatingDocumentContent(fileURL: file, sessionId: sessionId)"))
check("[G12] the reopened text / Markdown / QuickLook preview scrolls back to where it was",
      store.contains("content.captureState(in: view)") && host.contains("if isBeingDismissed { onWillDismiss(view) }")
      && host.contains("FloatingScrollState.restore(offset, in: view)")
      && doc.contains("restoreScrollOffset: scrollOffset") && doc.contains("controller.restoreScrollOffset = scrollOffset"))
check("[G12] QuickLook reopens as itself (system chrome) with a Floating Window button, and reports its dismissal",
      doc.contains("final class FloatingQuickLookController: QLPreviewController")
      && doc.contains("view.addSubview(button)") && doc.contains("button.accessibilityLabel = AppLocalized(\"Floating Window\")")
      && host.contains("controller.onDismissed = onDismissed"))
check("[G10] going back to the icon pictures the page first (for the long-press preview)",
      store.contains("model.content.snapshot { image in finish(image) }"))
check("[G7] long press: system context menu preview with Open / Close (destructive); a tap on the preview opens",
      bubbleSrc.contains("UIContextMenuInteraction(delegate: c)") && bubbleSrc.contains("previewProvider:")
      && bubbleSrc.contains("attributes: .destructive") && bubbleSrc.contains("willPerformPreviewActionForMenuWith")
      && chrome.contains("onClose: { [id = model.id] in FloatingWindowStore.shared.close(id) }"))
check("[G7] previews scale the content's own layout: page snapshot (never the web view), live video layer, audio bar",
      web.contains("web.takeSnapshot(with: config)") && web.contains("guard web.window != nil")
      && !web.contains("makePreview(snapshot: UIImage?) -> UIViewController {\n        FloatingWebViewHost")
      && video.contains("FloatingPlayerPreviewView(player: player)") && audio.contains("FloatingAudioBar(fileURL: fileURL)")
      && image.contains("FloatingPreviewController.make(image: previewImage")
      && chrome.contains("model.content.makePreview(snapshot: model.previewSnapshot)")
      && bubbleSrc.contains("v.contentMode = .scaleAspectFit"))
// [G8] Changed from G7 (owner: a thumbnail is hard to recognise at icon size):
// the icon shows the content's type symbol only and never a snapshot.
check("[G8] the icon shows content.bubbleSymbol in the accent colour, never a picture of the content",
      chrome.contains("symbol: model.content.bubbleSymbol") && bubbleSrc.contains("func show(symbol: String)")
      && bubbleSrc.contains("UIColor(named: \"AccentColor\")")
      && !bubbleSrc.contains("thumbnail") && !chrome.contains("thumbnail") && !store.contains("thumbnail"))
check("[G8] no snapshot taken for the icon: none at open, no video frame grab",
      !store.contains("content.snapshot { [weak model]") && !video.contains("AVAssetImageGenerator")
      && !image.contains("func snapshot("))
check("[G7] icons on screen are placed together, none on another",
      store.contains("FloatingWindowLayout.bubbleFrames(") && store.contains("sorted { ($0.userPlacedBubble ? 0 : 1, $0.serial) < ($1.userPlacedBubble ? 0 : 1, $1.serial) }"))
print("▶️  glass (source guards)")
let glass = src(dir + "FloatingGlassControls.swift")
check("iOS 26 Liquid Glass, iOS 16-25 material fallback (deployment target 16)",
      glass.contains("if #available(iOS 26.0, *)") && glass.contains("glassEffect(") && glass.contains(".background(.thinMaterial, in: shape)"))
check("glass adds no hit region: a contentShape follows it on both paths",
      glass.components(separatedBy: ".contentShape(shape)").count == 3)
check("[G4] the bubble's obstacles come from the shared registry (FAB, input bar, keyboard, audio / read-aloud capsules) and the hinge",
      store.contains("placement.$protectedRects\n            .combineLatest(placement.$floatingBubbleObstacles)")
      && src("Views/Chat/Media/AudioPlayback.swift").contains(".floatingBubbleObstacle(\"audioPiPCapsule\")")
      && src("Views/Chat/Voice/SpeechPlayerControl.swift").contains(".floatingBubbleObstacle(\"speechCapsule\")")
      && chrome.contains("reservedRegions(kind: .division)") && store.contains("func setFolds(")
      && store.contains("FloatingWindowLayout.minimizedEdge(preferred: model.preferredBubbleEdge"))
check("master switch defaults to on", store.contains("UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true"))
check("turning the switch off closes every window", store.contains("if !enabled { closeAll(reason: \"switched off\") }"))
check("FloatingContent keeps a slot for the phase-3 canvas", store.contains("case canvas"))

let harness = "import CoreGraphics\nimport Foundation\n" + layoutCode + "\n" + registryCode + #"""

typealias L = FloatingWindowLayout
func p(_ k: String, _ v: Bool) { print("\(k)=\(v)") }
func near(_ a: CGFloat, _ b: CGFloat, _ eps: CGFloat = 0.6) -> Bool { abs(a - b) <= eps }

// iPhone portrait: 390 x 844, notch 47, home indicator 34.
let phone = CGSize(width: 390, height: 844)
let safe = FloatingInsets(top: 47, left: 0, bottom: 34, right: 0)
var avoid = FloatingAvoidance(safeArea: safe, keyboardHeight: 0, composerHeight: 60)
let usable = L.usableRect(bounds: phone, avoid: avoid)
p("usableInsets", near(usable.minY, 55) && near(usable.maxY, 844 - 34 - 60 - 6) && near(usable.minX, 8) && near(usable.maxX, 382))

var kb = avoid; kb.keyboardHeight = 336
// Not enough room above a keyboard + composer: the composer is ignored first.
let landscapeShort = CGSize(width: 844, height: 390)
var kbL = FloatingAvoidance(safeArea: FloatingInsets(top: 0, left: 47, bottom: 21, right: 47), keyboardHeight: 209, composerHeight: 90)
let uL = L.usableRect(bounds: landscapeShort, avoid: kbL)
p("degradesComposerFirst", near(uL.maxY, 390 - 209 - 6) && uL.height >= 90)
kbL.keyboardHeight = 330
let uL2 = L.usableRect(bounds: landscapeShort, avoid: kbL)
p("degradesKeyboardNext", near(uL2.maxY, 390 - 21 - 6))

// PiP-style controls.
typealias M = FloatingChromeMetrics
p("hitOutset", M.hitOutset(visual: 35) == 4.5 && M.hitOutset(visual: 50) == 0)

// Bubble.
let b = L.bubbleFrame(edge: .leading, yFraction: 0, bounds: phone, avoid: avoid)
p("bubbleTopLeading", near(b.minX, usable.minX) && near(b.minY, usable.minY) && near(b.width, L.bubbleSize))
let bf = L.bubbleYFraction(centerY: b.midY, bounds: phone, avoid: avoid)
p("bubbleRoundTrip", near(bf, 0, 0.01) && near(L.bubbleYFraction(centerY: 5000, bounds: phone, avoid: avoid), 1, 0.01))
// [G4] Minimize docks leading by default, even from a right-hand window;
// a bubble the user dragged right stays right.
p("minimizedEdgeLeadingDefault", L.minimizedEdge(preferred: nil, bounds: phone, avoid: avoid) == .leading)
p("minimizedEdgeUserTrailing", L.minimizedEdge(preferred: .trailing, bounds: phone, avoid: avoid) == .trailing)
let bDefault = L.bubbleFrame(edge: L.minimizedEdge(preferred: nil, bounds: phone, avoid: avoid), yFraction: 0.7, bounds: phone, avoid: avoid)
p("bubbleDefaultHugsLeading", near(bDefault.minX, usable.minX))
// A panel covering the whole leading edge sends it to the trailing one.
var leftPanel = avoid; leftPanel.obstacles = [CGRect(x: 0, y: 0, width: 80, height: 844)]
p("minimizedEdgeFallsBackTrailing", L.minimizedEdge(preferred: nil, bounds: phone, avoid: leftPanel) == .trailing)
// Keyboard up: the bubble rises above keyboard + composer and never meets the keyboard.
let kbRect = CGRect(x: 0, y: 844 - 336, width: 390, height: 336)
var kbAv = avoid; kbAv.keyboardHeight = 336; kbAv.obstacles = [kbRect]
let bKB = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: phone, avoid: kbAv)
p("bubbleClearsKeyboard", !bKB.intersects(kbRect) && bKB.maxY <= 844 - 336 - 60 - 6 + 0.5)
let bNoKB = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: phone, avoid: avoid)
p("bubbleRisesWithKeyboard", bKB.minY < bNoKB.minY - 200)
// Composer / input bar and safe area at both ends.
p("bubbleClearsComposerAndSafeArea", bNoKB.maxY <= 844 - 34 - 60 + 0.5
  && L.bubbleFrame(edge: .trailing, yFraction: 0, bounds: phone, avoid: avoid).minY >= 47)
// Scroll-to-top / bottom buttons (trailing, above the composer) and the audio capsule.
let scrollButtons = CGRect(x: 338, y: 640, width: 36, height: 80)
let audioCapsule = CGRect(x: 230, y: 560, width: 150, height: 44)
var fab = avoid; fab.obstacles = [scrollButtons, audioCapsule]
let want = L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: avoid)
let moved = L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: fab)
p("bubbleWouldHitFAB", want.intersects(scrollButtons) || want.intersects(audioCapsule))
p("bubbleAvoidsFABAndAudio", !moved.intersects(scrollButtons.insetBy(dx: -L.bubbleGap + 0.5, dy: -L.bubbleGap + 0.5))
  && !moved.intersects(audioCapsule.insetBy(dx: -L.bubbleGap + 0.5, dy: -L.bubbleGap + 0.5))
  && usable.insetBy(dx: -0.5, dy: -0.5).contains(moved))
p("bubbleMovesToNearestFreeSpot", abs(moved.minY - want.minY) < 200)
// Leading edge is not affected by obstacles on the trailing side.
p("leadingIgnoresTrailingObstacles", L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: fab).minY
  == L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: avoid).minY)
// Hinge of a half-folded device (tabletop: a horizontal band).
let hinge = CGRect(x: 0, y: 400, width: 390, height: 30)
var foldAv = avoid; foldAv.folds = [hinge]
let onHinge = L.bubbleFrame(edge: .leading, yFraction: L.bubbleYFraction(centerY: 415, bounds: phone, avoid: avoid),
                            bounds: phone, avoid: foldAv)
p("bubbleAvoidsHinge", !onHinge.intersects(hinge) && abs(onHinge.midY - 415) < 80)
// Nowhere free on that edge: it keeps the asked place rather than vanishing.
var full = avoid; full.obstacles = [CGRect(x: 0, y: 0, width: 390, height: 844)]
p("bubbleNoFreeSpotKeepsPlace", L.bubbleFrame(edge: .leading, yFraction: 0, bounds: phone, avoid: full).minY == usable.minY)
p("minimizedEdge", true)
// [G6] Avoidance is by the bubble's real rectangle (x and y), not by height.
let wantL = L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: avoid)
let wantR = L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: avoid)
let rightBtn = CGRect(x: 338, y: wantL.minY - 10, width: 36, height: 80)        // same height band, right side
let leftBtn = CGRect(x: 16, y: wantR.minY - 10, width: 36, height: 80)          // same height band, left side
var onRight = avoid; onRight.obstacles = [rightBtn]
var onLeft = avoid; onLeft.obstacles = [leftBtn]
p("xyLeftIgnoresRight", L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: onRight) == wantL)
p("xyRightIgnoresLeft", L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: onLeft) == wantR)
let sameXL = L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: onLeft)
let sameXR = L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: onRight)
p("xySameXAvoided", !sameXL.intersects(leftBtn) && sameXL != wantL && !sameXR.intersects(rightBtn) && sameXR != wantR)
// A full-width band (keyboard, input bar) meets both edges.
let band = CGRect(x: 0, y: wantL.minY - 10, width: 390, height: 70)
var onBand = avoid; onBand.obstacles = [band]
p("xyFullWidthAvoidedBothEdges", !L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: onBand).intersects(band)
  && !L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: onBand).intersects(band))
// A vertical hinge in the middle (book posture) does not move an edge bubble;
// a horizontal one across the screen does.
var vHinge = avoid; vHinge.folds = [CGRect(x: 185, y: 0, width: 20, height: 844)]
p("xyVerticalHingeNoEffect", L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: vHinge) == wantL
  && L.bubbleFrame(edge: .trailing, yFraction: 0.85, bounds: phone, avoid: vHinge) == wantR)
var hHinge = avoid; hHinge.folds = [CGRect(x: 0, y: wantL.midY - 10, width: 390, height: 20)]
p("xyHorizontalHingeAvoided", !L.bubbleFrame(edge: .leading, yFraction: 0.85, bounds: phone, avoid: hHinge).intersects(hHinge.folds[0]))
// The Duo slot only cares about what lies in the bar's column.
var duoLeftThing = FloatingAvoidance(safeArea: FloatingInsets(top: 0, left: 0, bottom: 21, right: 0), keyboardHeight: 0, composerHeight: 90)
let duoBarX = FloatingVerticalBar(contentFrame: CGRect(x: 0, y: 0, width: 375, height: 678), bottomItems: 1)
let duoSlot = L.barSlotFrame(bar: duoBarX, bounds: CGSize(width: 466, height: 678), avoid: duoLeftThing)!
duoLeftThing.obstacles = [CGRect(x: 20, y: duoSlot.minY, width: 300, height: duoSlot.height)]
p("xyBarSlotIgnoresContentSide", L.barSlotFrame(bar: duoBarX, bounds: CGSize(width: 466, height: 678), avoid: duoLeftThing) == duoSlot)
// [G5] iPhone Duo outer screen (466 x 678 pt, the owner's screenshot): the
// page is 0...375 wide, the vertical bar's column 375...466 on the trailing side.
let duo = CGSize(width: 466, height: 678)
let duoAvoid = FloatingAvoidance(safeArea: FloatingInsets(top: 0, left: 0, bottom: 21, right: 0), keyboardHeight: 0, composerHeight: 90)
let duoBar = FloatingVerticalBar(contentFrame: CGRect(x: 0, y: 0, width: 375, height: 678), bottomItems: 1)
let readReplies = CGRect(x: 420.5 - 23, y: 678 - 23 - 46, width: 46, height: 46)   // measured mute button
let slot = L.barSlotFrame(bar: duoBar, bounds: duo, avoid: duoAvoid)
p("barSlotAboveReadReplies", slot != nil && !slot!.intersects(readReplies) && near(slot!.maxY, readReplies.minY - L.barGroupGap)
  && near(slot!.midX, (375 + 466) / 2) && slot!.minX >= 375 && slot!.width == L.barItemSize)
// Read replies registered as an obstacle too (the audio control): still clear.
var withAudio = duoAvoid; withAudio.obstacles = [readReplies]
p("barSlotClearOfAudioObstacle", L.barSlotFrame(bar: duoBar, bounds: duo, avoid: withAudio) != nil)
// Scroll jumps shown: the group grows upward and the slot moves above it.
let slot3 = L.barSlotFrame(bar: FloatingVerticalBar(contentFrame: duoBar.contentFrame, bottomItems: 3), bounds: duo, avoid: duoAvoid)!
p("barSlotAboveGrownGroup", near(slot3.maxY, 678 - L.barBottomGap - 3 * L.barItemPitch - L.barGroupGap))
// Not a bar (any other device): no slot; the edge rules and the leading default stand.
p("noBarNoSlot", L.barSlotFrame(bar: nil, bounds: phone, avoid: avoid) == nil
  && L.minimizedEdge(preferred: nil, bounds: phone, avoid: avoid) == .leading)
// A column too narrow (unfolded portrait: page spans the window) -> no slot.
p("narrowColumnNoSlot", L.barSlotFrame(bar: FloatingVerticalBar(contentFrame: CGRect(x: 0, y: 0, width: 440, height: 678), bottomItems: 1),
                                      bounds: duo, avoid: duoAvoid) == nil)
// Slot taken by an obstacle (keyboard) or a fold: no slot, back to the edge rules.
var duoKB = duoAvoid; duoKB.obstacles = [CGRect(x: 0, y: 400, width: 466, height: 278)]
p("barSlotBlockedFallsBack", L.barSlotFrame(bar: duoBar, bounds: duo, avoid: duoKB) == nil)
var duoFold = duoAvoid; duoFold.folds = [CGRect(x: 0, y: 560, width: 466, height: 20)]
p("barSlotOffFold", L.barSlotFrame(bar: duoBar, bounds: duo, avoid: duoFold) == nil)
// Unfolded (wide, the hinge a vertical band in the middle), no bar: leading
// default, the bubble never on the hinge.
let open = CGSize(width: 820, height: 690)
var openAv = FloatingAvoidance(safeArea: FloatingInsets(top: 24, left: 0, bottom: 20, right: 0), keyboardHeight: 0, composerHeight: 90)
openAv.folds = [CGRect(x: 400, y: 0, width: 20, height: 690)]
let openEdge = L.minimizedEdge(preferred: nil, bounds: open, avoid: openAv)
let openBubble = L.bubbleFrame(edge: openEdge, yFraction: 0.5, bounds: open, avoid: openAv)
p("unfoldedLeadingOffHinge", openEdge == .leading && !openBubble.intersects(openAv.folds[0]))
// Leading column (bar on the other side): the slot follows it.
let leadBar = FloatingVerticalBar(contentFrame: CGRect(x: 91, y: 0, width: 375, height: 678), bottomItems: 1)
let lslot = L.barSlotFrame(bar: leadBar, bounds: duo, avoid: duoAvoid)
p("leadingColumnSlot", lslot != nil && lslot!.maxX <= 91 + 0.5)
// [G12] iPhone Duo outer screen, landscape, session list open (measured
// with the debug server): window 951 x 669, session list 0...342, chat page
// 342...872, vertical bar 872...951.
let split = CGSize(width: 951, height: 669)
let chatCol = CGRect(x: 342, y: 0, width: 530, height: 669)
var splitAv = FloatingAvoidance(safeArea: FloatingInsets(top: 0, left: 0, bottom: 21, right: 0), keyboardHeight: 0, composerHeight: 90)
splitAv.column = chatCol
let splitUsable = L.usableRect(bounds: split, avoid: splitAv)
let sLead = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: split, avoid: splitAv)
let sTrail = L.bubbleFrame(edge: .trailing, yFraction: 1, bounds: split, avoid: splitAv)
p("splitLeadingX", near(sLead.minX, 350))
p("splitTrailingInColumn", near(sTrail.maxX, 872 - 8) && sTrail.maxX <= 872)
let splitNoCol = L.usableRect(bounds: split, avoid: FloatingAvoidance(safeArea: splitAv.safeArea, keyboardHeight: 0, composerHeight: 90))
p("splitHeightUnchanged", near(splitUsable.minY, splitNoCol.minY) && near(splitUsable.maxY, 552))
var noCol = splitAv; noCol.column = nil
p("noColumnUnchanged", near(L.bubbleFrame(edge: .leading, yFraction: 1, bounds: split, avoid: noCol).minX, 8))
var fullCol = avoid; fullCol.column = CGRect(origin: .zero, size: phone)
p("singleColumnSameAsBefore", L.bubbleFrame(edge: .leading, yFraction: 0.5, bounds: phone, avoid: fullCol)
  == L.bubbleFrame(edge: .leading, yFraction: 0.5, bounds: phone, avoid: avoid)
  && L.bubbleFrame(edge: .trailing, yFraction: 0.5, bounds: phone, avoid: fullCol)
  == L.bubbleFrame(edge: .trailing, yFraction: 0.5, bounds: phone, avoid: avoid))
// The vertical bar is the 79 pt strip, not the 342 pt session list.
let splitBar = FloatingVerticalBar(contentFrame: chatCol, bottomItems: 1)
let splitSlot = L.barSlotFrame(bar: splitBar, bounds: split, avoid: splitAv)
p("splitBarSlotInBar", splitSlot != nil && splitSlot!.minX >= 872 && near(splitSlot!.midX, (872 + 951) / 2))
p("splitDropOverListNotSlot", !L.dropsInBarSlot(CGPoint(x: 100, y: 300), bar: splitBar, bounds: split, safeArea: splitAv.safeArea)
  && L.dropsInBarSlot(CGPoint(x: 910, y: 300), bar: splitBar, bounds: split, safeArea: splitAv.safeArea))
// Icons stacked, avoidance and the lowest spot, all inside the column.
let sThree = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 1),
                            FloatingBubblePlacement(edge: .leading, yFraction: 1),
                            FloatingBubblePlacement(edge: .trailing, yFraction: 1)], bar: nil, bounds: split, avoid: splitAv)
let sInCol = sThree.allSatisfy { (f: CGRect) -> Bool in f.minX >= 349.5 && f.maxX <= 864.5 }
p("splitIconsInColumn", sInCol && !sThree[0].intersects(sThree[1]) && near(sThree[0].maxY, 552))
var splitObst = splitAv; splitObst.obstacles = [CGRect(x: 346, y: sLead.minY - 10, width: 60, height: 70)]
let dodged = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: split, avoid: splitObst)
p("splitAvoidsInColumn", !dodged.intersects(splitObst.obstacles[0]) && near(dodged.minX, 350))
// An obstacle in the session list does not move an icon in the column.
var listObst = splitAv; listObst.obstacles = [CGRect(x: 0, y: sLead.minY - 10, width: 300, height: 70)]
p("splitIgnoresListObstacle", L.bubbleFrame(edge: .leading, yFraction: 1, bounds: split, avoid: listObst) == sLead)
// Dragged over the session list: snaps to the column's leading edge.
p("dragOverListSnapsLeading", L.dragEdge(centerX: 100, bounds: split, avoid: splitAv) == .leading
  && L.dragEdge(centerX: 800, bounds: split, avoid: splitAv) == .trailing
  && L.dragEdge(centerX: 500, bounds: split, avoid: splitAv) == .leading)
// The column changes (list hidden: the page spans 0...872; rotated): the
// same edge / height is re-placed in the new column, a user's height stays
// a fraction of it, so never outside.
var listHidden = splitAv; listHidden.column = CGRect(x: 0, y: 0, width: 872, height: 669)
let userFrac: CGFloat = 0.3
let before = L.bubbleFrame(edge: .leading, yFraction: userFrac, bounds: split, avoid: splitAv)
let after = L.bubbleFrame(edge: .leading, yFraction: userFrac, bounds: split, avoid: listHidden)
p("columnChangeReplaces", near(before.minX, 350) && near(after.minX, 8) && near(before.minY, after.minY))
let portrait = CGSize(width: 669, height: 951)
var rot = FloatingAvoidance(safeArea: FloatingInsets(top: 24, left: 0, bottom: 21, right: 0), keyboardHeight: 0, composerHeight: 90)
rot.column = CGRect(x: 300, y: 0, width: 369, height: 951)
let rotT = L.bubbleFrame(edge: .trailing, yFraction: userFrac, bounds: portrait, avoid: rot)
p("rotationClamped", rotT.minX >= 300 + 8 - 0.5 && rotT.maxX <= 669 - 8 + 0.5 && rotT.maxY <= 951 - 21 - 90)
// A column too narrow for an icon (mid-animation): the window is used.
var tiny = splitAv; tiny.column = CGRect(x: 900, y: 0, width: 30, height: 669)
p("tinyColumnIgnored", near(L.bubbleFrame(edge: .leading, yFraction: 1, bounds: split, avoid: tiny).minX, 8))
// Dropping a bubble in the column docks it there; elsewhere it does not.
p("dropInColumn", L.dropsInBarSlot(CGPoint(x: 420, y: 300), bar: duoBar, bounds: duo, safeArea: duoAvoid.safeArea)
  && !L.dropsInBarSlot(CGPoint(x: 200, y: 300), bar: duoBar, bounds: duo, safeArea: duoAvoid.safeArea)
  && !L.dropsInBarSlot(CGPoint(x: 420, y: 300), bar: nil, bounds: duo, safeArea: duoAvoid.safeArea))

// [G7] Several icons at once: none on another, slot holder first.
let three = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 0.6),
                            FloatingBubblePlacement(edge: .leading, yFraction: 0.6),
                            FloatingBubblePlacement(edge: .leading, yFraction: 0.6)], bar: nil, bounds: phone, avoid: avoid)
p("iconsNeverOverlap", three.count == 3 && !three[0].intersects(three[1]) && !three[0].intersects(three[2])
  && !three[1].intersects(three[2]) && three.allSatisfy { usable.insetBy(dx: -0.5, dy: -0.5).contains($0) })
p("firstIconWhereAsked", three[0] == L.bubbleFrame(edge: .leading, yFraction: 0.6, bounds: phone, avoid: avoid))
let mixed = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 0.6),
                            FloatingBubblePlacement(edge: .trailing, yFraction: 0.6)], bar: nil, bounds: phone, avoid: avoid)
p("iconsOnOtherEdgesIndependent", near(mixed[0].minY, mixed[1].minY) && mixed[0].minX < mixed[1].minX)
let duoIcons = L.bubbleFrames([FloatingBubblePlacement(edge: .trailing, yFraction: 0.95),
                               FloatingBubblePlacement(edge: .trailing, yFraction: 0.95, inBarSlot: true)],
                              bar: duoBar, bounds: duo, avoid: duoAvoid)
p("slotHolderFirst", duoIcons[1] == slot! && !duoIcons[0].intersects(duoIcons[1]))
let kbIcons = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 1),
                              FloatingBubblePlacement(edge: .leading, yFraction: 1)], bar: nil, bounds: phone, avoid: kbAv)
p("iconsAboveKeyboard", kbIcons.allSatisfy { !$0.intersects(kbRect) } && !kbIcons[0].intersects(kbIcons[1]))
// [G9] Changed from G7 (owner: the icon sat far above the tool status bar):
// an icon nobody placed asks for the lowest spot of its edge.
p("newIconLowest", L.defaultBubbleYFraction == 1)
// No other obstacle: the icon's bottom is 6 pt above the composer's top (the
// tool status bar, or the input bar when that bar is hidden - composerHeight
// is whichever is on top).
let lowL = L.bubbleFrame(edge: .leading, yFraction: L.defaultBubbleYFraction, bounds: phone, avoid: avoid)
p("lowestAboveToolBar", near(lowL.maxY, 844 - 34 - 60 - 6))
var noToolBar = avoid; noToolBar.composerHeight = 52      // the input bar alone
let lowNoBar = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: phone, avoid: noToolBar)
p("lowestAboveInputBar", near(lowNoBar.maxY, 844 - 34 - 52 - 6))
// Keyboard up: right above keyboard + composer.
let lowKB = L.bubbleFrame(edge: .leading, yFraction: 1, bounds: phone, avoid: kb)
p("lowestAboveKeyboard", near(lowKB.maxY, 844 - 336 - 60 - 6))
// Several icons nobody placed: the first lowest, the next ones stacked up 6 pt apart.
let stack = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 1),
                            FloatingBubblePlacement(edge: .leading, yFraction: 1),
                            FloatingBubblePlacement(edge: .leading, yFraction: 1)], bar: nil, bounds: phone, avoid: avoid)
p("stackUpward", near(stack[0].maxY, 844 - 34 - 60 - 6) && near(stack[1].maxY, stack[0].minY - L.bubbleGap, 0.6)
  && near(stack[2].maxY, stack[1].minY - L.bubbleGap, 0.6))
// A user-placed icon (placed first by the store) keeps its height; the
// others take the lowest free spots around it.
let placed = L.bubbleFrames([FloatingBubblePlacement(edge: .leading, yFraction: 0.3),
                             FloatingBubblePlacement(edge: .leading, yFraction: 1)], bar: nil, bounds: phone, avoid: avoid)
p("userPlacedKept", placed[0] == L.bubbleFrame(edge: .leading, yFraction: 0.3, bounds: phone, avoid: avoid)
  && near(placed[1].maxY, 844 - 34 - 60 - 6))

// Registry: grouping, cap, LRU replacement, migration, visibility.
var r = FloatingWindowRegistry<Int>()
r.add(1, to: "A", seen: true); r.add(2, to: "A", seen: true); r.add(3, to: "A", seen: true)
r.add(10, to: "B", seen: false)
p("groupedPerSession", r.entries(for: "A").map(\.id) == [1, 2, 3] && r.entries(for: "B").map(\.id) == [10])
r.touch(1)
let evicted = r.add(4, to: "A", seen: true)
p("capReplacesLeastRecentlyUsed", evicted == 2 && Set(r.entries(for: "A").map(\.id)) == [1, 3, 4])
p("capIsThree", FloatingWindowRegistry<Int>.maxPerSession == 3)
p("otherSessionUntouched", r.entries(for: "B").map(\.id) == [10])
p("visibleOnlyActive", r.visibleIDs(activeKey: "A") == [3, 1, 4] && r.visibleIDs(activeKey: "B") == [10]
    && r.visibleIDs(activeKey: nil).isEmpty && r.visibleIDs(activeKey: "C").isEmpty)
p("unseenBadge", r.unseenSessionKeys == ["B"])
r.markSeen("B")
p("seenClearsBadge", r.unseenSessionKeys.isEmpty)
// Draft → real id.
var d = FloatingWindowRegistry<Int>()
d.add(7, to: "__new__X", seen: true)
let ev = d.migrate(from: "__new__X", to: "real-1")
p("draftMigrates", ev.isEmpty && d.entries(for: "__new__X").isEmpty && d.entries(for: "real-1").map(\.id) == [7]
    && d.sessionKey(of: 7) == "real-1")
p("migrateSameIdNoop", d.migrate(from: "real-1", to: "real-1").isEmpty && d.entries(for: "real-1").count == 1)
p("migrateUnknownNoop", d.migrate(from: "nope", to: "real-1").isEmpty)
var m = FloatingWindowRegistry<Int>()
m.add(1, to: "R", seen: true); m.add(2, to: "R", seen: true)
m.add(3, to: "D", seen: true); m.add(4, to: "D", seen: true)
let mev = m.migrate(from: "D", to: "R")
p("migrateMergeKeepsCap", mev == [1] && m.entries(for: "R").count == 3)
// Removal and deletion.
var x = FloatingWindowRegistry<Int>()
x.add(1, to: "S", seen: true); x.add(2, to: "S", seen: true); x.add(3, to: "T", seen: true)
p("removeOne", x.remove(1) == "S" && x.entries(for: "S").map(\.id) == [2] && x.remove(99) == nil)
p("deleteSession", x.removeSession("S") == [2] && x.entries(for: "S").isEmpty && x.entries(for: "T").count == 1)
x.remove(3)
p("emptyAfterAll", x.isEmpty)
// Show / hide on chat switch.
let sw = FloatingVisibilityDiff.diff(old: [1, 2, 3], new: [10])
p("switchHidesAndShows", sw.hidden == [1, 2, 3] && sw.shown == [10])
let same = FloatingVisibilityDiff.diff(old: [1, 2], new: [2, 1])
p("reorderIsNoChange", same.hidden.isEmpty && same.shown.isEmpty)
let home = FloatingVisibilityDiff.diff(old: [4, 5], new: [Int]())
p("listHidesAll", home.hidden == [4, 5] && home.shown.isEmpty)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fwl-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let pr = Process(); pr.executableURL = URL(fileURLWithPath: exe); pr.arguments = args
    let pipe = Pipe(); pr.standardOutput = pipe; pr.standardError = pipe
    try! pr.run()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    pr.waitUntilExit()
    return (pr.terminationStatus, out)
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("layout + registry compile on their own", cs == 0)
if cs != 0 { print(cout.split(separator: "\n").filter { $0.contains("error") }.prefix(8).joined(separator: "\n")); exit(1) }
let (_, o) = run(bin, [])
func ok(_ k: String) -> Bool { o.contains("\(k)=true") }

print("▶️  usable area and snapping")
check("usable area: safe area, composer and margins", ok("usableInsets"))
check("cramped: composer ignored first, then keyboard", ok("degradesComposerFirst") && ok("degradesKeyboardNext"))
print("▶️  [G7] icons")
check("several icons at once never overlap; the first sits where asked", ok("iconsNeverOverlap") && ok("firstIconWhereAsked"))
check("icons on different edges do not push each other", ok("iconsOnOtherEdgesIndependent"))
check("the Duo slot holder is placed first, the others avoid it", ok("slotHolderFirst"))
check("with the keyboard up, all icons sit above it and apart", ok("iconsAboveKeyboard"))
print("▶️  [G9] the lowest free spot")
check("an icon nobody placed asks for the lowest spot", ok("newIconLowest"))
check("its bottom is 6 pt above the tool status bar / the input bar when the bar is hidden",
      ok("lowestAboveToolBar") && ok("lowestAboveInputBar"))
check("keyboard up: right above keyboard + composer", ok("lowestAboveKeyboard"))
check("several icons stack upward from the lowest spot, 6 pt apart", ok("stackUpward"))
check("a height the user dragged to is kept", ok("userPlacedKept")
      && store.contains("model.userPlacedBubble = !model.bubbleInBarSlot") == false
      && chrome.contains("model.userPlacedBubble = !model.bubbleInBarSlot")
      && store.contains("if !model.userPlacedBubble { model.bubbleYFraction = FloatingWindowLayout.defaultBubbleYFraction }"))
check("44 pt hit outset around smaller controls", ok("hitOutset"))
print("▶️  bubble")
check("bubble placement and its y fraction round-trip", ok("bubbleTopLeading") && ok("bubbleRoundTrip"))
check("[G4] minimizes to the leading edge by default; a bubble dragged right stays right; a blocked edge falls back",
      ok("minimizedEdgeLeadingDefault") && ok("minimizedEdgeUserTrailing") && ok("bubbleDefaultHugsLeading")
      && ok("minimizedEdgeFallsBackTrailing"))
check("[G4] bubble rises above a keyboard and never meets it; composer and safe area kept",
      ok("bubbleClearsKeyboard") && ok("bubbleRisesWithKeyboard") && ok("bubbleClearsComposerAndSafeArea"))
check("[G4] bubble moves off the scroll-to-top / bottom buttons and the audio capsule, to the nearest free spot",
      ok("bubbleWouldHitFAB") && ok("bubbleAvoidsFABAndAudio") && ok("bubbleMovesToNearestFreeSpot")
      && ok("leadingIgnoresTrailingObstacles"))
check("[G4] bubble keeps off the hinge of a half-folded device", ok("bubbleAvoidsHinge"))
check("[G4] no free spot on an edge: the bubble keeps its place", ok("bubbleNoFreeSpotKeepsPlace"))
print("▶️  [G6] avoidance by the bubble's real x and y")
check("leading bubble ignores a trailing button at the same height; trailing bubble ignores a leading one",
      ok("xyLeftIgnoresRight") && ok("xyRightIgnoresLeft"))
check("an obstacle under the bubble (same x) is still avoided, on both edges", ok("xySameXAvoided"))
check("full-width obstacles (keyboard, input bar) are avoided on both edges", ok("xyFullWidthAvoidedBothEdges"))
check("a vertical hinge does not move an edge bubble; a horizontal one is avoided",
      ok("xyVerticalHingeNoEffect") && ok("xyHorizontalHingeAvoided"))
check("the Duo bar slot ignores obstacles on the content side", ok("xyBarSlotIgnoresContentSide"))
check("the scroll / download / pending-question buttons reach the bubble by their own frames, not the capsule's full-width rows",
      store.contains("static let bubbleUsesOwnFrame: Set<String> = [\"scrollButtons\", \"downloadButton\", \"pendingAskButton\"]")
      && src("Views/Chat/AIChatView/AIChatView+MessagesArea.swift").contains(".floatingBubbleObstacle(\"scrollButtons\")\n                .padding(.trailing, 4)\n                .frame(maxWidth:")
      && src("Views/Chat/AIChatView/AIChatView+MessagesArea.swift").contains(".floatingBubbleObstacle(\"downloadButton\")\n            .padding(.trailing, 4)")
      && src("Views/Chat/AIChatView/PendingAskJump.swift").contains(".floatingBubbleObstacle(\"pendingAskButton\")\n            .padding(.trailing, 4)"))
print("▶️  [G5] iPhone Duo vertical bar dock slot")
check("folded: the slot sits in the bar column right above read replies, never on it",
      ok("barSlotAboveReadReplies") && ok("barSlotClearOfAudioObstacle"))
check("the slot rises above the bottom group when the scroll jumps show", ok("barSlotAboveGrownGroup"))
check("no bar / too narrow a column: no slot, the leading default stands", ok("noBarNoSlot") && ok("narrowColumnNoSlot"))
check("slot blocked by the keyboard or a fold: falls back to the edge rules", ok("barSlotBlockedFallsBack") && ok("barSlotOffFold"))
check("unfolded: leading default, never on the hinge", ok("unfoldedLeadingOffHinge"))
check("a bar column on the leading side gets the slot there; a drop in the column docks", ok("leadingColumnSlot") && ok("dropInColumn"))
check("[G5] the chat page reports the bar; the store re-places bubbles when it comes or goes",
      src("Views/Chat/AIChatView/AIChatView.swift").contains("FloatingVerticalBarReporter(key: chatVerticalBarKey, visible: isChatViewVisible)")
      && store.contains("func setVerticalBar(_ bar: FloatingVerticalBar?)")
      && store.contains("model.bubbleInBarSlot = !model.leftBarSlot && self.barSlotFree(for: model)"))
print("▶️  [G12] the chat page's own column (split view, session list open)")
check("leading edge = column left + 8 (column x=342 -> icon x=350); no column -> x=8; a full-window column changes nothing",
      ok("splitLeadingX") && ok("noColumnUnchanged") && ok("singleColumnSameAsBefore") && ok("splitHeightUnchanged"))
check("trailing edge inside the column, never over the vertical bar", ok("splitTrailingInColumn"))
check("the bar slot is the 79 pt bar, not the 342 pt session list; a drop over the list is not a slot drop",
      ok("splitBarSlotInBar") && ok("splitDropOverListNotSlot"))
check("several icons, avoidance and the lowest spot all stay in the column; list-side obstacles ignored",
      ok("splitIconsInColumn") && ok("splitAvoidsInColumn") && ok("splitIgnoresListObstacle"))
check("dragged over the session list -> snaps to the column's leading edge", ok("dragOverListSnapsLeading")
      && chrome.contains("model.bubbleEdge = FloatingWindowLayout.dragEdge(centerX: center.x"))
check("column change (list hidden, rotation) re-places icons; a user's height stays inside",
      ok("columnChangeReplaces") && ok("rotationClamped") && ok("tinyColumnIgnored"))
check("the chat page reports its frame as the column, bar or not",
      store.contains("FloatingWindowStore.shared.setColumn(frame)") && store.contains("func setColumn(_ frame: CGRect?)"))
print("▶️  per-chat registry")
check("windows grouped by chat", ok("groupedPerSession") && ok("otherSessionUntouched"))
check("at most 3 per chat; the least recently used is replaced", ok("capReplacesLeastRecentlyUsed") && ok("capIsThree"))
check("only the chat on screen shows its windows; none on the list", ok("visibleOnlyActive"))
check("unseen windows of a background chat badge it until opened", ok("unseenBadge") && ok("seenClearsBadge"))
check("draft id → real id moves the windows", ok("draftMigrates") && ok("migrateSameIdNoop") && ok("migrateUnknownNoop"))
check("a merge on migration keeps the cap", ok("migrateMergeKeepsCap"))
check("close one / delete a chat's windows", ok("removeOne") && ok("deleteSession") && ok("emptyAfterAll"))
print("▶️  show / hide on chat switch")
check("switching chats hides the old windows and shows the new", ok("switchHidesAndShows"))
check("a reorder is not a hide / show", ok("reorderIsNoChange"))
check("back to the list hides all", ok("listHidesAll"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
