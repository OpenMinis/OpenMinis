import SwiftUI
import UIKit

/// Window-coordinate avoidance for the app-root speech capsule. Instead of
/// guessing fixed lift values, every protectable element (input bar, keyboard,
/// scroll-jump buttons, voice panel) REGISTERS its frame in window coordinates;
/// the capsule then computes the actual overlap and lifts only as much as needed
/// to clear the highest overlapping rect. No fixed offsets, no accumulation.
@MainActor
final class SpeechCapsulePlacement: ObservableObject {
    static let shared = SpeechCapsulePlacement()

    /// Protected frames in WINDOW coordinates, keyed by owner ("inputBar",
    /// "keyboard", "scrollButtons", …). The capsule must not overlap any of them.
    @Published private(set) var protectedRects: [String: CGRect] = [:]

    /// [UI-261025-03] True while a page shows the read-aloud controls as an
    /// item of the system's vertical bar (iPhone Duo): the floating capsule
    /// then stays out of the way instead of showing the same controls twice.
    var barOwnsControls: Bool { !barOwners.isEmpty }

    /// [UI-261025-05] The pages that currently own the controls ("chat",
    /// "home"). A set, not one flag: the home list stays under a pushed chat,
    /// and the chat leaving must not hand the controls back to the capsule
    /// while the home page's bar item is still there.
    @Published private(set) var barOwners: Set<String> = []

    func setBarOwnsControls(_ owns: Bool, owner: String) {
        guard barOwners.contains(owner) != owns else { return }
        if owns { barOwners.insert(owner) } else { barOwners.remove(owner) }
    }

    /// [FEAT-261108-03 G4] Frames that only the floating windows' minimized
    /// bubble keeps clear of (the audio PiP capsule, this capsule itself):
    /// kept apart from `protectedRects` so the capsule never avoids itself.
    /// Window coordinates.
    @Published private(set) var floatingBubbleObstacles: [String: CGRect] = [:]

    func setFloatingBubbleObstacle(_ key: String, _ rect: CGRect?) {
        guard floatingBubbleObstacles[key] != rect else { return }
        floatingBubbleObstacles[key] = rect
    }

    /// Per-key debounce tasks for frame updates during keyboard animation.
    private var debounceTasks: [String: Task<Void, Never>] = [:]

    /// Debounced setRect — coalesces rapid frame changes (e.g. during keyboard
    /// animation or voice panel height growth) into a single update after 200ms
    /// of stability. The longer window prevents interleaved inputBar/keyboard
    /// updates from each resetting the other's debounce, which caused the
    /// capsule to jitter during transitions.
    func setRectDebounced(_ key: String, _ rect: CGRect?) {
        debounceTasks[key]?.cancel()
        debounceTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.setRect(key, rect)
        }
    }

    /// True if `r` looks like a real on-screen frame (not a layout/animation
    /// transient). SwiftUI's `.global` frame briefly reports garbage during
    /// transitions — negative X, off-screen, or absurd sizes — which made the
    /// capsule lift jump wildly. We reject those.
    private func isSaneRect(_ r: CGRect) -> Bool {
        let s = SceneMetrics.bounds
        guard r.width > 0.5, r.height > 0.5 else { return false }
        guard r.minX >= -2, r.maxX <= s.width + 2 else { return false }   // within screen X
        guard r.maxY > 0, r.minY < s.height + 2 else { return false }     // intersects screen
        guard r.width <= s.width + 2, r.height <= s.height else { return false }
        return true
    }

    /// Register / update a protected region (window coords). nil/empty removes it.
    func setRect(_ key: String, _ rect: CGRect?) {
        if let r = rect, isSaneRect(r) {
            if protectedRects[key] != r {
                protectedRects[key] = r
                VoiceLog.log("[capsule-placement] setRect \(key) y=\(Int(r.minY))…\(Int(r.maxY)) x=\(Int(r.minX))…\(Int(r.maxX))")
            }
        } else if rect == nil, protectedRects[key] != nil {
            protectedRects[key] = nil
            VoiceLog.log("[capsule-placement] clearRect \(key)")
        } else if let r = rect {
            VoiceLog.log("[capsule-placement] REJECT \(key) y=\(Int(r.minY))…\(Int(r.maxY)) x=\(Int(r.minX))…\(Int(r.maxX)) (insane)")
        }
    }
    func clearRect(_ key: String) { setRect(key, nil) }

    /// How far UP the capsule must move from its resting window frame so it clears
    /// every protected rect it horizontally overlaps. `spacing` = gap to keep.
    /// 0 when there's no overlap → capsule stays at its default position.
    ///
    /// ITERATIVE: obstacles STACK (keyboard at the bottom, input bar directly
    /// above it). The old single-pass version computed each rect's need against
    /// the RESTING frame only and took the max — the resting capsule overlapped
    /// just the keyboard, so it lifted exactly past the keyboard top… and landed
    /// INSIDE the input bar band above it (device log: inputBar y365…546,
    /// keyboard y546…874, lift=290 → displayBottom=538, squarely on the send
    /// button). Each pass re-checks overlap at the LIFTED position and raises
    /// again, so a stack of obstacles is cleared obstacle by obstacle until the
    /// frame is free (bounded iterations — rect count is tiny).
    func requiredLift(forCapsule capsule: CGRect, spacing: CGFloat = 8) -> CGFloat {
        guard capsule.width > 0 else { return 0 }

        // ALL rects participate (the keyboard included): the capsule ignores the
        // keyboard safe area so it does NOT get pushed up by the system — it must
        // avoid the keyboard rect itself, or it gets covered.
        var lift: CGFloat = 0
        var lastHit = ""
        var passes = 0
        var lines: [String] = []
        for pass in 0..<8 {
            passes = pass + 1
            let lifted = capsule.offsetBy(dx: 0, dy: -lift)
            var needed: CGFloat = 0
            var hitKey = ""
            for (k, r) in protectedRects {
                let xOverlap = r.maxX > lifted.minX && r.minX < lifted.maxX
                let yAmount = min(lifted.maxY, r.maxY) - max(lifted.minY, r.minY)
                let overlaps = xOverlap && yAmount > 4
                let n = overlaps ? max(0, lifted.maxY - (r.minY - spacing)) : 0
                if pass == 0 || overlaps {
                    lines.append("    p\(pass) \(k)[y\(Int(r.minY))…\(Int(r.maxY)) x\(Int(r.minX))…\(Int(r.maxX))] xOv=\(xOverlap) yOv=\(Int(yAmount)) overlap=\(overlaps) needLift=\(Int(n))")
                }
                if overlaps, n > needed { needed = n; hitKey = k }
            }
            guard needed > 0.5 else { break }
            lift += needed
            lastHit = hitKey
        }
        VoiceLog.log("[capsule-calc] capsule[y\(Int(capsule.minY))…\(Int(capsule.maxY)) x\(Int(capsule.minX))…\(Int(capsule.maxX))] rects=\(protectedRects.count) passes=\(passes) → lift=\(Int(lift)) by=\(lastHit.isEmpty ? "none" : lastHit)\n" + (lines.isEmpty ? "    (no protected rects)" : lines.joined(separator: "\n")))
        return lift
    }

    private init() {
        let nc = NotificationCenter.default
        let onKB: @Sendable (Notification) -> Void = { [weak self] note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            Task { @MainActor in
                let screenH = SceneMetrics.bounds.height
                let visible = end.minY < screenH - 1 && end.height > 1
                // DEBOUNCED: the keyboard fires willChangeFrame many times during its
                // show/hide animation with intermediate frames (e.g. 318…874 then
                // 546…874). Applying each one made the capsule drift. Coalesce to the
                // last stable frame so avoidance only reacts to the settled keyboard.
                self?.setRectDebounced("keyboard", visible ? end : nil)
            }
        }
        nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main, using: onKB)
        nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main, using: onKB)
        nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            VoiceLog.log("[capsule-kbd] willHide → clear")
            Task { @MainActor in self?.setRectDebounced("keyboard", nil) }
        }
    }
}

/// Reports a view's window-coordinate frame to `SpeechCapsulePlacement` under a
/// key, keeping it updated as layout changes and clearing it on disappear.
struct CapsuleProtectedFrame: ViewModifier {
    let key: String
    private static func isSane(_ f: CGRect) -> Bool {
        let s = SceneMetrics.bounds
        return f.width > 0.5 && f.height > 0.5
            && f.minX >= -2 && f.maxX <= s.width + 2
            && f.maxY > 0 && f.minY < s.height + 2
    }
    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            let f = geo.frame(in: .global)
                            if Self.isSane(f) { SpeechCapsulePlacement.shared.setRectDebounced(key, f) }
                        }
                        .onChange(of: geo.frame(in: .global)) { f in
                            if Self.isSane(f) { SpeechCapsulePlacement.shared.setRectDebounced(key, f) }
                        }
                }
            )
            .onDisappear { SpeechCapsulePlacement.shared.setRectDebounced(key, nil) }
    }
}

/// [FEAT-261108-03 G4] Reports a view's on-screen frame as a control the
/// floating windows' minimized bubble must not cover. Attach it inside any
/// `.offset` that moves the view, so the frame is where it is drawn.
struct FloatingBubbleObstacleFrame: ViewModifier {
    let key: String

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { SpeechCapsulePlacement.shared.setFloatingBubbleObstacle(key, geo.frame(in: .global)) }
                        .onChange(of: geo.frame(in: .global)) { f in
                            SpeechCapsulePlacement.shared.setFloatingBubbleObstacle(key, f)
                        }
                }
            )
            .onDisappear { SpeechCapsulePlacement.shared.setFloatingBubbleObstacle(key, nil) }
    }
}

extension View {
    /// Mark this view as a control the minimized floating bubble keeps off.
    func floatingBubbleObstacle(_ key: String) -> some View {
        modifier(FloatingBubbleObstacleFrame(key: key))
    }

    /// Mark this view as a region the global speech capsule must not cover.
    func capsuleProtectedFrame(_ key: String) -> some View {
        modifier(CapsuleProtectedFrame(key: key))
    }
}
