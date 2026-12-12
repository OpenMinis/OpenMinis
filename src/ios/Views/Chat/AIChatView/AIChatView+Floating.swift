//
//  AIChatView+Floating.swift
//  Minis - chat page (AIChatView)
//
//  [FEAT-261108-03] minis-open URLs routed by the chat that ran the command,
//  and the chat page's side of the floating windows.
//

import SwiftUI
import UIKit

private let minisLogger = AppLogger(category: "MinisURL")

extension AIChatView {
    /// Opens a minis-open URL in this chat: the web preview sheet for a web
    /// URL, the file preview for a `minis://` resource.
    func presentMinisOpenURL(_ url: URL, float: Bool) {
        // [FEAT-261108-03] M5: `minis-open --float` - a floating window of
        // this chat when the type can float and floating windows are on;
        // otherwise the ordinary preview below.
        if float, FloatingWindowStore.shared.canFloatInActiveChat,
           let content = FloatingContentFactory.content(for: url, sessionId: vm.sessionId),
           FloatingWindowStore.shared.openInActiveChat(content) {
            minisLogger.info("[MinisOpen] floating window for \(url.scheme ?? "?") url")
            return
        }
        if MinisOpenURLBroker.isWebScheme(url.scheme) {
            withAnimation { safariURL = url }
        } else {
            _ = handleMinisURLTap(url)
        }
    }

    /// The minis-open URL this chat's agent emitted while the chat was not on
    /// screen (only the latest, and only if recent: see
    /// MinisOpenRouting.deferredLifetime). Opened once the push settles.
    func presentDeferredMinisOpenURLs(for sessionId: String) {
        let requests = MinisOpenURLBroker.shared.takeDeferred(for: sessionId)
        guard let last = requests.last(where: { !$0.float }) else { return }
        minisLogger.info("[MinisOpen] presenting a URL deferred while session=\(sessionId.prefix(8)) was off screen")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            presentMinisOpenURL(last.url, float: false)
        }
    }
}

// MARK: - Pull down to float (previews)

/// [FEAT-261108-03] The pill a preview shows while it is being pulled down
/// far enough that letting go would close it: "keep pulling" for a floating
/// window, then "release". Nothing when floating is not allowed (see
/// FloatingPullRules.hint).
struct FloatingPullHint: View {
    let hint: FloatingPullRules.Hint

    var body: some View {
        if hint != .none {
            Label(hint == .release
                  ? AppLocalized("Release for a floating window")
                  : AppLocalized("Keep pulling for a floating window"),
                  systemImage: "pip.enter")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(hint == .release ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// What a system sheet's dismiss pull is doing, for a preview that can float
/// (link / HTML preview). A pull released past the float distance floats the
/// preview: when the sheet dismisses itself, the page moves on its way out
/// (FloatingPullRules.sheetDismissFloats); when the sheet springs back
/// instead - a slow release short of the system's own dismiss point, which
/// is further down than the float distance - `onArmedButStayed` floats it
/// the way the title bar button does. The hint said "release", so the
/// release must float either way.
@MainActor
final class FloatingSheetPullState: ObservableObject {
    @Published private(set) var hint: FloatingPullRules.Hint = .none
    private var armedAt: Date?
    /// The preview's own "float now" (dismiss + open); set by the view.
    var onArmedButStayed: (() -> Void)?
    /// How long a dismissal may take to start after the release before the
    /// sheet counts as having sprung back.
    static let springBackGrace: TimeInterval = 0.4
    /// The system sheet's own dismiss distance is not public; this is about
    /// where it starts to dismiss on release, used only for the hint.
    static let sheetDismissDistance: CGFloat = 100

    func pullChanged(pulled: CGFloat, height: CGFloat, state: UIGestureRecognizer.State) {
        let allowed = FloatingWindowStore.shared.canFloatInActiveChat
        switch state {
        case .began:
            armedAt = nil
            setHint(.none)
        case .changed:
            setHint(FloatingPullRules.hint(pulled: pulled, dismissThreshold: Self.sheetDismissDistance,
                                           containerHeight: height, floatAllowed: allowed))
        case .ended:
            let floats = FloatingPullRules.outcome(pulled: pulled, dismissThreshold: Self.sheetDismissDistance,
                                                   containerHeight: height, floatAllowed: allowed) == .float
            let armed = floats ? Date() : nil
            armedAt = armed
            setHint(.none)
            guard let armed else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.springBackGrace) { [weak self] in
                // Still armed with this release: the sheet did not go away.
                guard let self, self.armedAt == armed else { return }
                self.armedAt = nil
                minisLogger.info("[FloatPull] sheet stayed after an armed release: floating it")
                self.onArmedButStayed?()
            }
        default:
            armedAt = nil
            setHint(.none)
        }
    }

    /// Called when the preview leaves the screen: true (once) when that is
    /// the dismissal of an armed pull.
    func consumeFloatOnDismiss() -> Bool {
        defer { armedAt = nil }
        let floats = FloatingPullRules.sheetDismissFloats(armedAt: armedAt, now: Date())
        if floats { minisLogger.info("[FloatPull] sheet dismissed by an armed pull: floating it") }
        return floats
    }

    /// A button closed the preview: never float.
    func disarm() { armedAt = nil }

    private func setHint(_ h: FloatingPullRules.Hint) {
        if hint != h { hint = h }
    }
}

/// Zero-size hook onto the presenting sheet's dismiss pan, reporting its
/// downward travel to a FloatingSheetPullState. Adds a target only: the
/// pan's delegate (SheetDismissArbiter, which keeps page scrolling with the
/// page) and the system's own decision are left as they are.
struct FloatingSheetPullGate: UIViewRepresentable {
    let state: FloatingSheetPullState

    func makeCoordinator() -> FloatingSheetPullObserver { FloatingSheetPullObserver() }

    func makeUIView(context: Context) -> UIView {
        let view = FloatingSheetPullAnchorView(frame: .zero)
        view.isUserInteractionEnabled = false
        context.coordinator.state = state
        view.onWindow = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.attach(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.state = state
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: FloatingSheetPullObserver) {
        coordinator.detach()
    }
}

final class FloatingSheetPullAnchorView: UIView {
    var onWindow: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindow?() }
    }
}

@MainActor
final class FloatingSheetPullObserver: NSObject {
    weak var state: FloatingSheetPullState?
    private var pans: [Weak] = []
    private var retries = 0
    /// This gate's own view: it sits inside the sheet's content, so its
    /// position in the window is where the sheet is.
    private weak var anchor: UIView?
    /// Gestures in flight, the sheet's resting position when the first of
    /// them began, and the furthest pull seen at a release.
    private var active: Set<ObjectIdentifier> = []
    private var restY: CGFloat = 0
    private var releasePull: CGFloat = 0
    /// The pull at the last move. Read at release, not measured then: by the
    /// time a release reaches this target the sheet has already set its
    /// spring-back (or dismissal) position, so it reads as no pull at all.
    private var lastPull: CGFloat = 0
    private var anyEnded = false

    private struct Weak { weak var pan: UIPanGestureRecognizer? }

    func attach(from view: UIView) {
        guard pans.isEmpty else { return }
        anchor = view
        // [FEAT-261108-03] vphone (iOS 26): what drags a sheet down is not
        // one known recognizer. A pull that starts on the bar moves it by a
        // sheet pan (there can be more than one: the sheet interaction and
        // the presentation controller); a pull that starts on page content
        // at its top moves it by the page's own scroll view pan, which the
        // sheet follows. So listen to all of them, and measure the pull as
        // how far the sheet itself moved - not a gesture's translation, which
        // for a scroll view includes page scrolling that moves no sheet.
        let sheet = Self.sheetPans(from: view)
        if !sheet.isEmpty {
            sheet.forEach(listen)
            let names = sheet.map { pan -> String in
                let host = pan.view.map { String(describing: type(of: $0)) } ?? "nil"
                let delegate = pan.delegate.map { String(describing: type(of: $0)) } ?? "nil"
                return "\(host)/\(delegate)"
            }
            minisLogger.info("[FloatPull] attached to \(sheet.count) sheet pan(s) \(names) after \(retries) retries")
            // The page's web view is placed into the sheet after this gate
            // is in the window (WebViewPlacement): look for its scroll view
            // again over the next seconds.
            sheetContainer = sheet[0].view
            for delay in [0.0, 0.3, 1.0, 2.5, 5.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.addScrollPans() }
            }
            return
        }
        retries += 1
        guard retries <= 40 else {   // ~2 s, then quietly no hint / no float
            minisLogger.info("[FloatPull] no sheet dismiss pan found; pull-to-float off for this preview")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak view] in
            guard let self, let view else { return }
            self.attach(from: view)
        }
    }

    private weak var sheetContainer: UIView?

    private func listen(_ pan: UIPanGestureRecognizer) {
        guard !pans.contains(where: { $0.pan === pan }) else { return }
        pan.addTarget(self, action: #selector(panned(_:)))
        pans.append(Weak(pan: pan))
    }

    private func addScrollPans() {
        guard !pans.isEmpty else { return }   // detached
        let before = pans.count
        Self.scrollPans(inSheetOf: sheetContainer).forEach(listen)
        if pans.count != before {
            minisLogger.info("[FloatPull] + \(pans.count - before) scroll pan(s) in the sheet")
        }
    }

    func detach() {
        for entry in pans { entry.pan?.removeTarget(self, action: #selector(panned(_:))) }
        pans = []
        active = []
    }

    private var sheetY: CGFloat {
        guard let anchor, anchor.window != nil else { return restY }
        return anchor.convert(CGPoint.zero, to: nil).y
    }

    @objc private func panned(_ gr: UIPanGestureRecognizer) {
        let id = ObjectIdentifier(gr)
        let height = anchor?.window?.bounds.height ?? UIScreen.main.bounds.height
        switch gr.state {
        case .began:
            if active.isEmpty {
                restY = sheetY
                releasePull = 0
                lastPull = 0
                anyEnded = false
                state?.pullChanged(pulled: 0, height: height, state: .began)
            }
            active.insert(id)
        case .changed:
            guard active.contains(id) else { return }
            lastPull = sheetY - restY
            state?.pullChanged(pulled: lastPull, height: height, state: .changed)
        case .ended, .cancelled, .failed:
            guard active.remove(id) != nil else { return }
            releasePull = max(releasePull, lastPull)
            if gr.state == .ended { anyEnded = true }
            guard active.isEmpty else { return }
            minisLogger.info("[FloatPull] sheet pull \(anyEnded ? "ended" : "cancelled") pulled=\(Int(releasePull)) height=\(Int(height)) floatAt=\(Int(FloatingPullRules.floatThreshold(containerHeight: height)))")
            state?.pullChanged(pulled: releasePull, height: height, state: anyEnded ? .ended : .cancelled)
        default:
            break
        }
    }

    /// The pans of the scroll views inside the sheet (a web page's scroll
    /// view): the sheet follows one of them when a pull starts on the page.
    static func scrollPans(inSheetOf container: UIView?) -> [UIPanGestureRecognizer] {
        guard let container else { return [] }
        var out: [UIPanGestureRecognizer] = []
        var queue: [UIView] = [container]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let v = queue.removeFirst()
            visited += 1
            if let scroll = v as? UIScrollView { out.append(scroll.panGestureRecognizer) }
            queue.append(contentsOf: v.subviews)
        }
        return out
    }

    /// The sheet presentation's pans on the ancestors of `view`: the same
    /// identification as SheetDismissArbiter (delegate, description or host
    /// class naming a sheet / dismiss object), never a scroll view's pan.
    static func sheetPans(from view: UIView) -> [UIPanGestureRecognizer] {
        var out: [UIPanGestureRecognizer] = []
        var node: UIView? = view.superview
        while let v = node {
            if !(v is UIScrollView) {
                let hostName = String(describing: type(of: v))
                for gr in v.gestureRecognizers ?? [] {
                    guard let pan = gr as? UIPanGestureRecognizer else { continue }
                    let delegateName = pan.delegate.map { String(describing: type(of: $0)) } ?? ""
                    let desc = pan.description
                    if delegateName.contains("Sheet") || delegateName.contains("Dismiss")
                        || desc.contains("Sheet") || desc.contains("Dismiss")
                        || hostName.contains("Sheet") || hostName.contains("Dimming") {
                        out.append(pan)
                    }
                }
            }
            node = v.superview
        }
        return out
    }
}

/// UIKit twin of FloatingPullHint, for previews whose pull is a UIKit pan
/// (the image preview and its gallery pages).
final class FloatingPullHintPill: UIView {
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let icon = UIImageView(image: UIImage(systemName: "pip.enter"))
    private let label = UILabel()
    private var current: FloatingPullRules.Hint = .none

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        alpha = 0
        clipsToBounds = true
        layer.cornerCurve = .continuous
        blur.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blur)
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        label.font = UIFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        label.adjustsFontForContentSizeCategory = true
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: label.font)
        let row = UIStackView(arrangedSubviews: [icon, label])
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: topAnchor),
            blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    func show(_ hint: FloatingPullRules.Hint) {
        guard hint != current else { return }
        current = hint
        if hint != .none {
            label.text = hint == .release
                ? AppLocalized("Release for a floating window")
                : AppLocalized("Keep pulling for a floating window")
            let tint: UIColor = hint == .release ? .tintColor : .secondaryLabel
            label.textColor = tint
            icon.tintColor = tint
        }
        UIView.animate(withDuration: 0.15) { self.alpha = hint == .none ? 0 : 1 }
    }
}

// MARK: - Long-press "Floating Window" (message links and images)

/// [FEAT-261108-03] The "Floating Window" item of a message's long-press
/// menus: a link (web page, or a minis:// image / video / audio / HTML file)
/// and an inline image. Offered only when floating is allowed now (master
/// switch on, a local chat on screen) and the target can float; the window
/// belongs to the chat on screen, which is the chat the message is in.
@MainActor
enum MessageFloatingMenu {
    static func canFloat(_ url: URL) -> Bool {
        let store = FloatingWindowStore.shared
        return store.canFloatInActiveChat
            && FloatingContentFactory.canFloat(url, sessionId: store.activeSessionKey)
    }

    static func float(_ url: URL) {
        let store = FloatingWindowStore.shared
        guard store.canFloatInActiveChat,
              let content = FloatingContentFactory.content(for: url, sessionId: store.activeSessionKey) else { return }
        if store.openInActiveChat(content) {
            minisLogger.info("[Floating] long-press float \(url.scheme ?? "?") url")
        } else {
            content.close()
        }
    }

    static func linkActions(for url: URL) -> [UIMenuElement] {
        guard canFloat(url) else { return [] }
        return [UIAction(title: AppLocalized("Floating Window"), image: UIImage(systemName: "pip.enter")) { _ in
            float(url)
        }]
    }

    static func imageActions(image: UIImage, source: ImageExport.Source) -> [UIMenuElement] {
        guard FloatingWindowStore.shared.canFloatInActiveChat else { return [] }
        return [UIAction(title: AppLocalized("Floating Window"), image: UIImage(systemName: "pip.enter")) { _ in
            let store = FloatingWindowStore.shared
            guard store.canFloatInActiveChat else { return }
            let title: String
            switch source {
            case .file(let url), .remote(let url): title = url.lastPathComponent
            case .markdown(let s): title = (s as NSString).lastPathComponent
            }
            let item = GalleryItem(id: UUID().uuidString, title: title, load: { image }, source: source)
            let content = FloatingImageContent(items: [item], startIndex: 0,
                                               aspect: image.size.width / max(image.size.height, 1))
            if !store.openInActiveChat(content) { content.close() }
        }]
    }
}
