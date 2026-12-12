//
//  MinisToast.swift
//  Minis - shared platform shims (Shared/Platform)
//
//  App-wide one-shot toast ("Saved", "Table copied", ...). Born in the
//  markdown renderer module (the table copy actions were its first user);
//  moved here so shared code can call it on iOS and macOS. macOS draws the
//  same capsule at the bottom of the key window.
//

import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - MinisToast

/// [T-toast-feedback] Lightweight, self-dismissing toast for one-shot action
/// feedback ("Saved", "Table copied", …). Window-level so it works from both
/// SwiftUI screens and UIKit views (e.g. the markdown table copy actions,
/// which run in a UILabel subclass with no SwiftUI context). Mirrors the
/// capsule style FileBrowserView already uses for its "Copied" toast.
enum MinisToast {
    /// Show a toast with an already-localized message. Safe from any thread.
    /// `systemImage` sets the leading icon (default: success checkmark); pass an
    /// error glyph like "exclamationmark.triangle.fill" for failures.
    static func show(_ message: String, duration: TimeInterval = 1.6,
                     systemImage: String = "checkmark.circle.fill") {
        if Thread.isMainThread {
            present(message, duration: duration, systemImage: systemImage)
        } else {
            DispatchQueue.main.async { present(message, duration: duration, systemImage: systemImage) }
        }
    }

    #if os(iOS)
    private static func present(_ message: String, duration: TimeInterval,
                                systemImage: String = "checkmark.circle.fill") {
        guard let window = keyWindow() else { return }

        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        // Wraps instead of truncating: a hint that names where to find a
        // setting is useless cut off. Short messages still take one line.
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false

        let check = UIImageView(image: UIImage(systemName: systemImage))
        check.tintColor = .white
        check.contentMode = .scaleAspectFit
        check.translatesAutoresizingMaskIntoConstraints = false

        let capsule = UIView()
        capsule.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        capsule.layer.cornerRadius = 18
        capsule.layer.cornerCurve = .continuous
        capsule.translatesAutoresizingMaskIntoConstraints = false
        capsule.alpha = 0

        capsule.addSubview(check)
        capsule.addSubview(label)
        window.addSubview(capsule)

        // As low as the two ceilings below allow.
        let restingBottom = capsule.bottomAnchor.constraint(
            equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48)
        restingBottom.priority = .defaultLow
        // [FIX-261105-06] The keyboard ceiling comes from the keyboard's real
        // frame, not window.keyboardLayoutGuide: on an iPad form sheet the
        // window's guide never moved, so the toast stayed behind the keyboard.
        let aboveKeyboard = capsule.bottomAnchor.constraint(
            lessThanOrEqualTo: window.bottomAnchor,
            constant: -(KeyboardTracker.shared.overlap(with: window) + 16))
        // Follow a keyboard that appears, hides or moves while the toast is up.
        let follow = NotificationCenter.default.addObserver(
            forName: KeyboardTracker.didChange, object: nil, queue: .main
        ) { [weak window, weak capsule] _ in
            guard let window, let capsule, capsule.superview != nil else { return }
            aboveKeyboard.constant = -(KeyboardTracker.shared.overlap(with: window) + 16)
            UIView.animate(withDuration: 0.25) { window.layoutIfNeeded() }
        }

        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 16),
            check.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 16),
            check.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -10),
            capsule.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            // [FIX-261104-33] Stay above the keyboard. Pinned to the safe area
            // alone, a toast raised while typing (e.g. "Saved" in the GLOBAL.md
            // editor) sat behind the keyboard and the user saw no feedback at
            // all. With no keyboard the safe-area ceiling wins, so the resting
            // position is unchanged.
            capsule.bottomAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48),
            aboveKeyboard,
            restingBottom,
            capsule.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 24),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: window.trailingAnchor, constant: -24),
        ])

        UIView.animate(withDuration: 0.25) { capsule.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: duration, options: [.curveEaseIn]) {
            capsule.alpha = 0
        } completion: { _ in
            NotificationCenter.default.removeObserver(follow)
            capsule.removeFromSuperview()
        }
    }

    /// Start recording the keyboard's frame. Call once at launch: a toast
    /// raised while the keyboard is already up needs a frame that was
    /// announced before the toast existed.
    static func startKeyboardTracking() { KeyboardTracker.shared.start() }

    /// [FIX-261105-06] How far a keyboard covers the bottom of a window, in
    /// the window's points. Both rects are in the window's coordinates. Only
    /// the part of the keyboard inside the window counts, so a sheet, split
    /// view or Slide Over window gets its own overlap, and a floating keyboard
    /// lifts the toast above itself only when it is over the window.
    static func keyboardOverlap(windowBounds: CGRect, keyboardFrame: CGRect?) -> CGFloat {
        guard let keyboardFrame, !keyboardFrame.isEmpty else { return 0 }
        let covered = windowBounds.intersection(keyboardFrame)
        guard !covered.isNull, covered.height > 0, covered.width > 0 else { return 0 }
        return max(0, windowBounds.maxY - covered.minY)
    }

    /// The last keyboard frame UIKit announced, in screen coordinates.
    private final class KeyboardTracker {
        static let shared = KeyboardTracker()
        static let didChange = Notification.Name("MinisToast.keyboardFrameDidChange")
        private var frame: CGRect?
        private var tokens: [NSObjectProtocol] = []

        func start() {
            guard tokens.isEmpty else { return }
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                                             object: nil, queue: .main) { [weak self] note in
                self?.frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                center.post(name: Self.didChange, object: nil)
            })
            tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification,
                                             object: nil, queue: .main) { [weak self] _ in
                self?.frame = nil
                center.post(name: Self.didChange, object: nil)
            })
        }

        /// The keyboard frame from screen space into `window`, then its overlap.
        func overlap(with window: UIWindow) -> CGFloat {
            guard let frame else { return 0 }
            let inWindow = window.screen.coordinateSpace.convert(frame, to: window)
            return MinisToast.keyboardOverlap(windowBounds: window.bounds, keyboardFrame: inWindow)
        }
    }

    private static func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }
    #else
    private static func present(_ message: String, duration: TimeInterval,
                                systemImage: String = "checkmark.circle.fill") {
        guard let content = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView else { return }

        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false

        let check = NSImageView(image: NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) ?? NSImage())
        check.contentTintColor = .white
        check.translatesAutoresizingMaskIntoConstraints = false

        let capsule = NSView()
        capsule.wantsLayer = true
        capsule.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        capsule.layer?.cornerRadius = 18
        capsule.layer?.cornerCurve = .continuous
        capsule.translatesAutoresizingMaskIntoConstraints = false
        capsule.alphaValue = 0

        capsule.addSubview(check)
        capsule.addSubview(label)
        content.addSubview(capsule)

        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 16),
            check.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 16),
            check.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -10),
            capsule.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            capsule.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -48),
            capsule.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
        ])

        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; capsule.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; capsule.animator().alphaValue = 0 },
                                                 completionHandler: { capsule.removeFromSuperview() })
        }
    }
    #endif
}
