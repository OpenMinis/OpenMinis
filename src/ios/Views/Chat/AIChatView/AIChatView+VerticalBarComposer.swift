//
//  AIChatView+VerticalBarComposer.swift
//  Minis
//
//  [UI-261025-06] Where the composer sits in iPhone Duo's vertical bar.
//

import SwiftUI

extension AIChatView {
    /// [UI-261025-06] Whether a keyboard can be up for the composer: it has
    /// focus and something in it takes text. Voice mode takes none unless
    /// its transcript is being edited - and a tap anywhere on the composer
    /// (its mic included) sets `inputFocused`, so the flag alone stayed true
    /// with no keyboard on screen and kept the composer from moving down.
    ///
    /// [FIX-261027-04] An edited transcript always counts. Its editor holds
    /// the keyboard without `inputFocused` (that is the text composer's), so
    /// a double tap into editing left the 22pt drop in place, pushing the
    /// composer down under the keyboard, until some other tap set the flag.
    var composerKeyboardCanShow: Bool {
        (inputFocused && !voiceInputActive) || voiceVM.isEditingTranscript
    }

    /// [UI-261025-04 / UI-261025-06] How far the whole composer moves down in
    /// the vertical bar so its bottom row (+, /, mic or keyboard, send or
    /// stop) shares a centre with the bar's bottom item, in every form of the
    /// composer - text, voice, recording, attachments, multi-line - since the
    /// row is always its last one. Zero outside the vertical bar, and while a
    /// keyboard can be up (the composer rides it instead). An `.offset`, so
    /// whatever is placed from the composer's height takes it out too: the
    /// message list's bottom inset (`composerDrop`), the slash / mention
    /// popup and the download button (FIX-261025-06).
    var verticalBarComposerOffset: CGFloat {
        chatUsesVerticalBar && !composerKeyboardCanShow ? Self.verticalBarComposerDrop : 0
    }
}
