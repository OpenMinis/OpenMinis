//
//  FloatingBubble.swift
//  MinisApp
//
//  [FEAT-261108-03 G7] The icon of a collapsed floating window, and its
//  long-press preview.
//
//  The icon is a UIKit view so the system context menu can lift it: a
//  UIContextMenuInteraction gives the Haptic Touch preview (background
//  blurred, the preview grows out of the icon) with Open / Close, and a tap
//  on the preview opens the window. A tap on the icon opens it too; a drag
//  moves it. The context menu's own press recognizer fails as soon as the
//  finger moves, so a press-and-move is a drag and a press-and-hold is the
//  preview - no extra arbitration.
//
//  [G8] The icon shows the content's type symbol only. The preview shows the
//  content at its own layout scaled down as a whole
//  (FloatingPreviewController): a page's snapshot taken at its expanded
//  viewport, an image as is, a video's live picture, the audio bar's info.
//  The web view itself never moves into the preview (a WKWebView has one
//  superview).
//

import AVFoundation
import SwiftUI
import UIKit

struct FloatingBubbleView: UIViewRepresentable {
    let symbol: String
    let title: String
    let onTap: () -> Void
    /// Translation from the start of the drag, in window points.
    let onDrag: (CGSize) -> Void
    let onDragEnded: (CGSize) -> Void
    let makePreview: () -> UIViewController?
    let onOpen: () -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> FloatingBubbleUIView {
        let view = FloatingBubbleUIView()
        let c = context.coordinator
        view.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap)))
        view.addGestureRecognizer(UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:))))
        view.addInteraction(UIContextMenuInteraction(delegate: c))
        return view
    }

    func updateUIView(_ view: FloatingBubbleUIView, context: Context) {
        context.coordinator.parent = self
        view.show(symbol: symbol)
        // VoiceOver: a button that expands, Close as a custom action (the
        // long-press menu is out of reach for it).
        view.isAccessibilityElement = true
        view.accessibilityLabel = title
        view.accessibilityHint = AppLocalized("Expand")
        view.accessibilityTraits = .button
        let coordinator = context.coordinator
        view.onActivate = { coordinator.parent.onTap() }
        view.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: AppLocalized("Close")) { _ in coordinator.parent.onClose(); return true }
        ]
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: FloatingBubbleView

        init(_ parent: FloatingBubbleView) { self.parent = parent }

        @objc func tap() { parent.onTap() }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: nil)
            let size = CGSize(width: t.x, height: t.y)
            switch g.state {
            case .changed: parent.onDrag(size)
            case .ended, .cancelled, .failed: parent.onDragEnded(size)
            default: break
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: { [weak self] in
                self?.parent.makePreview()
            }, actionProvider: { [weak self] _ in
                let open = UIAction(title: AppLocalized("Open"),
                                    image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { _ in
                    self?.parent.onOpen()
                }
                // Same path as the window's close button: the content stops
                // (a video, an apple-player session) and the window is gone.
                let close = UIAction(title: AppLocalized("Close"), image: UIImage(systemName: "xmark"),
                                     attributes: .destructive) { _ in
                    self?.parent.onClose()
                }
                return UIMenu(title: self?.parent.title ?? "", children: [open, close])
            })
        }

        /// The icon lifts as a circle, not as its square bounds.
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration)
            -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let parameters = UIPreviewParameters()
            parameters.visiblePath = UIBezierPath(ovalIn: view.bounds)
            parameters.backgroundColor = .clear
            return UITargetedPreview(view: view, parameters: parameters)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration)
            -> UITargetedPreview? {
            self.contextMenuInteraction(interaction, previewForHighlightingMenuWithConfiguration: configuration)
        }

        /// A tap on the preview itself opens the window.
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                                    animator: UIContextMenuInteractionCommitAnimating) {
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in self?.parent.onOpen() }
        }
    }
}

/// The disc: the window controls' glass with the content's type symbol in
/// the accent colour - the bubble from before G7. [G8] Never a picture of the
/// content: a picture this small is hard to tell apart; the long-press
/// preview shows the content.
final class FloatingBubbleUIView: UIView {
    private let glass: UIVisualEffectView = {
        if #available(iOS 26.0, *) {
            let effect = UIGlassEffect()
            effect.isInteractive = true
            return UIVisualEffectView(effect: effect)
        }
        return UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    }()
    private let symbolView = UIImageView()
    private var symbol: String?

    /// VoiceOver's double-tap: the same as a tap.
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        glass.clipsToBounds = true
        symbolView.contentMode = .center
        symbolView.tintColor = UIColor(named: "AccentColor") ?? .tintColor
        [glass, symbolView].forEach { $0.isUserInteractionEnabled = false; addSubview($0) }
        if #unavailable(iOS 26.0) {
            // The material path's hairline and soft shadow (floatingGlass).
            glass.layer.borderWidth = 0.5
            glass.layer.borderColor = UIColor.separator.cgColor
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.18
            layer.shadowRadius = 6
            layer.shadowOffset = CGSize(width: 0, height: 2)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        symbolView.frame = bounds
        glass.layer.cornerRadius = bounds.width / 2
        layer.shadowPath = UIBezierPath(ovalIn: bounds).cgPath
    }

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    func show(symbol: String) {
        guard symbol != self.symbol else { return }
        self.symbol = symbol
        symbolView.image = UIImage(systemName: symbol,
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold))
    }
}

// MARK: - Long-press previews

/// A preview the size of the content's shape, the content scaled down as a
/// whole (aspect fit) - never laid out again at the preview's size.
final class FloatingPreviewController: UIViewController {
    private let content: UIView

    init(content: UIView, aspect: CGFloat) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = Self.size(aspect: aspect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = content
        view.backgroundColor = .systemBackground
    }

    /// Fits the aspect inside most of the screen, as system previews do.
    static func size(aspect: CGFloat) -> CGSize {
        let screen = UIScreen.main.bounds.size
        let a = aspect > 0.05 ? aspect : 16.0 / 9.0
        let maxW = screen.width - 32, maxH = screen.height * 0.6
        var w = maxW, h = w / a
        if h > maxH { h = maxH; w = h * a }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    /// A picture (aspect fit), or the content's symbol and title when there
    /// is none yet.
    static func make(image: UIImage?, aspect: CGFloat, symbol: String, title: String) -> UIViewController {
        if let image {
            let v = UIImageView(image: image)
            v.contentMode = .scaleAspectFit
            return FloatingPreviewController(content: v, aspect: image.size.width / max(image.size.height, 1))
        }
        let host = UIHostingController(rootView: FloatingPreviewPlaceholder(symbol: symbol, title: title))
        host.preferredContentSize = CGSize(width: 280, height: 160)
        return host
    }
}

/// A live picture of a player the preview does not own (the video window's
/// AVPlayer keeps playing; this is one more layer on it).
final class FloatingPlayerPreviewView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        let l = layer as! AVPlayerLayer
        l.player = player
        l.videoGravity = .resizeAspect
        backgroundColor = .black
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

private struct FloatingPreviewPlaceholder: View {
    let symbol: String
    let title: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(title)
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
