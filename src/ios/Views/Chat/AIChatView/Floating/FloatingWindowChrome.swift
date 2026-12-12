//
//  FloatingWindowChrome.swift
//  MinisApp
//
//  [FEAT-261108-03] The layer that draws the floating windows' icons.
//
//  [G10] A floating window is either its round icon (drawn here) or its
//  content's own preview, re-opened over the chat as a chat opens it (the
//  link / HTML sheet with the same web view, the image gallery, the
//  full-screen player on the same player, the audio sheet - see
//  FloatingWindowStore.expand). The floating frame with PiP-style glass
//  controls (D1 / D2 / D3, G7's expanded window) is gone: the owner wants
//  the original component, not a frame around it.
//
//  The icon (FloatingBubbleView): the content's type symbol on glass. Tap:
//  open. Long press: the system context-menu preview of the content, with
//  Open / Close. Drag: along the edges; release docks it at the lowest free
//  spot of its edge unless the user places it (FloatingWindowLayout).
//

import SwiftUI
import UIKit

/// Root of the floating host window: every icon on screen, in window
/// coordinates. [G10] While one window's own preview is open, no icon is
/// drawn: they would sit on that preview (the audio sheet's progress bar,
/// the gallery's edge).
struct FloatingLayerView: View {
    @ObservedObject private var store = FloatingWindowStore.shared
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0

    var body: some View {
        let icons = store.iconsOnScreen
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(icons) { model in
                FloatingWindowView(model: model)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: icons.map(\.id))
        // [G4] The hinge of a half-folded device, for the icons to keep off.
        .background { FloatingFoldReader() }
        .ignoresSafeArea()
        .preferredColorScheme(appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : nil)
    }
}

/// [FEAT-261108-03 G4] Reports the active fold (reserved region of kind
/// `.division`, iOS 27.1+) to the store in host-window coordinates. The
/// reader fills the full-screen host, so its space is the window's; the
/// frames come mirrored in a right-to-left layout and are flipped back.
private struct FloatingFoldReader: View {
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { report(proxy) }
                .onChange(of: folds(proxy)) { _ in report(proxy) }
        }
        .allowsHitTesting(false)
    }

    private func folds(_ proxy: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        let width = proxy.size.width
        return proxy.reservedRegions(kind: .division).filter(\.isActive).map(\.frame).map { f in
            direction == .rightToLeft ? CGRect(x: width - f.maxX, y: f.minY, width: f.width, height: f.height) : f
        }
    }

    private func report(_ proxy: GeometryProxy) {
        FloatingWindowStore.shared.setFolds(folds(proxy))
    }
}

/// One floating window's icon.
struct FloatingWindowView: View {
    @ObservedObject var model: FloatingWindowModel
    @ObservedObject private var store = FloatingWindowStore.shared
    @State private var dragStart: CGRect?

    var body: some View {
        let frame = store.frame(of: model)
        bubble(frame: frame)
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
            .animation(dragStart == nil ? .spring(response: 0.3, dampingFraction: 0.85) : nil, value: frame)
            // The host's pass-through frames follow every move of the icon.
            .onChange(of: frame) { _ in FloatingWindowHost.shared.syncInteractiveFrames() }
    }

    private func bubble(frame: CGRect) -> some View {
        FloatingBubbleView(
            symbol: model.content.bubbleSymbol,
            title: model.content.title,
            onTap: { store.expand(model) },
            onDrag: { translation in
                let start = dragStart ?? frame
                if dragStart == nil {
                    dragStart = start
                    // [G5] Out of the bar's slot while it follows the finger.
                    model.bubbleInBarSlot = false
                }
                let center = CGPoint(x: start.midX + translation.width, y: start.midY + translation.height)
                // [G12] The nearer side of the chat column: a bubble dragged
                // over the session list snaps back into the column.
                model.bubbleEdge = FloatingWindowLayout.dragEdge(centerX: center.x, bounds: store.effectiveBounds,
                                                                avoid: store.avoidance)
                model.bubbleYFraction = FloatingWindowLayout.bubbleYFraction(
                    centerY: center.y, bounds: store.effectiveBounds, avoid: store.avoidance)
            },
            onDragEnded: { translation in
                let start = dragStart ?? frame
                dragStart = nil
                // [G5] Dropped in iPhone Duo's bar column: back into its slot
                // when free; dropped elsewhere: the user's choice.
                let center = CGPoint(x: start.midX + translation.width, y: start.midY + translation.height)
                let inColumn = FloatingWindowLayout.dropsInBarSlot(center, bar: store.verticalBar,
                                                                  bounds: store.effectiveBounds,
                                                                  safeArea: store.avoidance.safeArea)
                model.bubbleInBarSlot = inColumn && store.barSlotFree(for: model)
                model.leftBarSlot = store.verticalBar != nil && !model.bubbleInBarSlot
                // [G4] Where the user put it is where it docks next time;
                // [G9] its height too (no longer the lowest-spot default).
                model.preferredBubbleEdge = model.bubbleEdge
                model.userPlacedBubble = !model.bubbleInBarSlot
                store.touch(model.id)
            },
            makePreview: { [weak model] in
                guard let model else { return nil }
                return model.content.makePreview(snapshot: model.previewSnapshot)
            },
            onOpen: { [weak model] in if let model { FloatingWindowStore.shared.expand(model) } },
            onClose: { [id = model.id] in FloatingWindowStore.shared.close(id) }
        )
        .frame(width: frame.width, height: frame.height)
        .accessibilityLabel(model.content.title)
        .accessibilityHint(AppLocalized("Expand"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { store.expand(model) }
        .accessibilityAction(named: AppLocalized("Close")) { store.close(model.id) }
    }
}

/// Forces the dark scheme on the controls of a window whose content is a
/// picture.
private struct DarkOverPicture: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.environment(\.colorScheme, .dark) } else { content }
    }
}
