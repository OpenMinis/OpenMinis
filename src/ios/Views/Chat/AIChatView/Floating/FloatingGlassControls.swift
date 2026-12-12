//
//  FloatingGlassControls.swift
//  MinisApp
//
//  [FEAT-261108-03 D1] The glass of the floating window's controls, styled
//  after the system Picture in Picture window. [G10] The floating frame and
//  its controls (close button, capsule) are gone; what is left is the glass
//  itself, used by the audio bar's play / pause in the long-press preview.
//
//  iOS 26+: Liquid Glass (`glassEffect`). iOS 16-25 (the deployment target
//  is 16.0): a thin system material in the same shape with a hairline edge
//  and a soft shadow, so every button is there and tappable on both.
//
//  Rules taken from ContentView+FAB.swift, where these were learned on
//  device:
//  - the glyph is part of the view the glass is applied to, never an
//    overlay added afterwards (an overlay ends up under the glass);
//  - `glassEffect` draws a material but adds no hit region, so a
//    `contentShape` follows it [T-ios-search-bar-glass-hit-hole];
//  - no hand-made shadow on the iOS 26 path (Liquid Glass draws its own).
//

import SwiftUI

extension View {
    /// The floating window's glass surface in `shape`, with the shape as the
    /// hit region.
    @ViewBuilder
    func floatingGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? Glass.regular.interactive() : Glass.regular, in: shape)
                .contentShape(shape)
        } else {
            self.background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                .contentShape(shape)
        }
    }
}
