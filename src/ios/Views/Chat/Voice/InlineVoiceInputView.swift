import SwiftUI
import UIKit

// MARK: - Inline voice input (replaces the text field in the input bar)
//
// Tapping the mic switches the composer's text area into this view: a compact
// waveform + live transcript + controls. VAD segments are transcribed by the
// configured ASR provider and accumulated into `transcript`, which is mirrored
// into the composer's input text (so Send works unchanged). Double-tapping the
// transcript pauses VAD and turns it into an editable field for precise fixes.

struct InlineVoiceInputView: View {
    @ObservedObject var viewModel: VoiceInputViewModel
    /// Mirrors the recognized text into the composer's input binding.
    @Binding var inputText: String
    var onPasteImage: ((UIImage) -> Void)?
    var onPasteFile: ((URL) -> Void)?
    /// [T-paste-placeholder] Long pasted text → vm stash, returns the
    /// `[pasted#N]` literal to append to the transcript. See ChatInputBar.
    var onPasteLongText: ((String) -> String?)?
    /// [voice-correction §6] Supplies the current conversation's recent turns as the
    /// third correction signal.
    ///
    /// This is NOT a nicety: on a fresh install both learned tables are empty, so without
    /// conversation context the prompt carries zero evidence and the model — correctly —
    /// declines to change anything. Verified on device: with an empty DB and no context,
    /// "张山说食堂今天关门" comes back unchanged; with context, "石塘"→"食堂" is caught
    /// immediately. Context is what makes the feature work on day one.
    var conversationContext: (() -> ConversationContext)?
    /// [T-ios-context-usage-hint] The composer's context-window usage request
    /// (AIChatViewModel.contextUsageHint), handed down from AIChatView. The
    /// voice panel shows it in its status line for a few seconds; see
    /// `voiceUsageHint` for the display rules.
    var contextUsageHint: ContextUsageHint? = nil
    /// [FIX-261025-25] The chat page's visible area, which caps the panel
    /// (`maxPanelHeight`). Observed, so the cap is recomputed the moment the
    /// window, the screen, the orientation or the keyboard changes it. The ask-user card's dictation
    /// panel passes none: an unmeasured room leaves the 60% cap alone.
    @ObservedObject var room: ComposerRoom = ComposerRoom()
    /// The hint currently on the status line, or nil for the normal label.
    @State private var voiceUsageHint: ContextUsageHint? = nil
    /// Last hint generation this panel acted on, so re-renders carrying the
    /// same request are no-ops.
    @State private var voiceUsageHintGeneration = 0
    /// Tear down voice mode (X button / done).

    /// Whether the transcript editor holds the keyboard. [FIX-261027-04] A
    /// plain flag kept by `TranscriptEditor` (a UITextView, which a
    /// @FocusState cannot drive): setting it true focuses the editor, the
    /// editor reports every begin and end of editing back.
    @State private var editFocused = false
    /// [FIX-261027-04] Height of the editor's text (its content size), and of
    /// the status row under it, for the edit layout's band and chrome.
    @State private var editContentHeight: CGFloat = 0
    @State private var editStatusRowHeight: CGFloat = 22
    /// [FIX-261027-04] Set once the tool preview has had time to leave after
    /// the editor asked for its room (`ComposerRoom.toolPreviewYielded`); only
    /// then may the transcript step down a text size for want of room.
    @State private var editYieldSettled = false
    /// [T-voice-bg-fg-gap] Last global frame this panel reported — read by the
    /// keyboard/lifecycle log lines so position is visible at event edges.
    @State private var lastPanelFrame: CGRect = .zero
    /// [FIX-261025-25] How far below the composer stack's top this panel's
    /// top sits (the tool preview, attachments and padding above it).
    @State private var panelChromeAbove: CGFloat = 0
    /// [FIX-261025-25] The cap in force: `measuredPanelCap`, taken over only
    /// when it moves by more than `ComposerRoom.settleTolerance` (see there).
    @State private var settledPanelCap: CGFloat?
    /// [FIX-261025-25] Step of `transcriptStyles` the transcript is set in.
    @State private var transcriptTier = 0
    /// [FIX-261025-25] Width the transcript text wraps at, for `fittingTier`.
    @State private var transcriptTextWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Resolved currently-active engine + its group, refreshed when the user
    /// switches via the selector.
    @State private var activeModelLabel: String = ""
    @State private var activeGroupName: String? = nil
    @State private var showModelSelector = false

    // [voice-correction] Manual AI correction. True while a user-requested correction is
    // running — drives the button's spinner and blocks re-taps.
    @State private var isCorrecting = false
    /// One-time opt-in prompt for correction data collection, shown on the FIRST
    /// tap of the AI-correction button (T-voice-correction-collection-consent).
    @State private var showCollectionConsentPrompt = false
    @ObservedObject private var voiceSelection = VoiceSelectionStore.shared
    /// Measured intrinsic height of the transcript text, so the panel can grow
    /// with content and then scroll once it hits the 60%-screen cap.
    @State private var transcriptContentHeight: CGFloat = 0
    /// [T-voice-scroll-gesture-priority] Live scroll-boundary state of the
    /// transcript ScrollView (either mode). The panel's expand/collapse drag and
    /// the exit-edit drag both consult this so content-scroll always wins until
    /// the boundary is reached. @StateObject: owned by this view, and it must
    /// survive the editing↔non-editing branch swap (the probe re-attaches to the
    /// new ScrollView, but the state object itself stays put).
    ///
    /// [FIX-261025-25] Handed in by AIChatView, whose swipe-to-send reads it
    /// too; the ask-user card's dictation panel passes none.
    @ObservedObject var transcriptScroll: TranscriptScrollState = TranscriptScrollState()
    /// [FIX-261025-25] The transcript band's frame in `panelSpace`, so a drag
    /// that starts on it can be told from one that starts elsewhere.
    @State private var transcriptBandFrame: CGRect = .zero
    private static let panelSpace = "voicePanel"
    /// [T-voice-edit-keyboard-dismiss] True between a real panel-drag's onChanged
    /// and its onEnded. Distinguishes a genuine finger drag from the synthetic
    /// terminal onEnded SwiftUI emits when the drag modifier's priority branch
    /// swaps mid-touch (the scroll-boundary flip), so a boundary flip can't emit a
    /// phantom collapse/expand. Only consulted when NOT editing — in edit mode the
    /// panel installs no drag at all.
    @State private var panelDragInFlight = false

    /// Two display modes:
    ///  • compact — only the mic button + active-ASR chip, no hints (~92pt).
    ///  • expand  — full status + controls + reserved transcript space (~200pt).
    /// Backed by the shared in-memory preference so the expand/compact choice is
    /// REMEMBERED across sessions. Reset to expand only by: (1) switching from text
    /// to voice, (2) sending a message (→ compact). A toggle/drag flips it.
    @ObservedObject private var voiceMode = VoiceModePreference.shared
    private var expanded: Bool {
        get { voiceMode.expanded }
        nonmutating set { voiceMode.expanded = newValue }
    }


    /// Compact height — only ~20pt taller than the single-line text composer.
    private static let compactHeight: CGFloat = 92
    /// Expanded height WITHOUT any transcript (status + mic + chip + spacing + padding).
    /// Tuned to leave minimal blank space below the model chip when no transcript
    /// is present. The Spacer between status and controls absorbs any remaining gap.
    ///
    /// [T-voice-status-mic-gap] Measured content in the empty-transcript state is
    /// ~198pt (vpad 16 + band floor 28 + spacing 32 + status 20 + mic 72 + chip 24
    /// + controls top pad 6), against a 212pt panel — so ~14pt fell to the Spacer
    /// and the gap under the status line read as slack precisely when there was
    /// least to show. Trimmed by 12pt here; `expandedStatusSlack` caps what the
    /// Spacer may keep, and `expandedStackSpacing` tightens the rows, so the
    /// reclaimed space leaves the panel instead of moving elsewhere in it.
    private static let expandedBaseHeight: CGFloat = 148
    /// Compact mic diameter (the expanded layout uses a larger focal mic).
    private static let compactMic: CGFloat = 60
    private static let expandedMic: CGFloat = 72

    /// [T-voice-status-mic-gap] Row spacing of the expanded VStack. Named because
    /// `expandedChromeOverhead` has to reserve exactly one of these gaps — the two
    /// were previously both the literal 8 and could drift apart silently.
    private static let expandedStackSpacing: CGFloat = 6

    /// [T-voice-status-mic-gap] Ceiling on the status→controls Spacer.
    ///
    /// That Spacer is deliberately the first thing to compress as the transcript
    /// grows (see `expandedBody`), which is right — but with an empty transcript
    /// nothing was competing for the room, so it kept every spare point and the
    /// panel looked emptiest exactly when it held the least. Capping it means the
    /// surplus is given back to `effectiveHeight` (the panel gets shorter) rather
    /// than parked under the status line. Long transcripts are unaffected: there
    /// the Spacer is already at 0, far below this cap.
    private static let expandedStatusSlack: CGFloat = 4

    private var micDiameter: CGFloat { expanded ? Self.expandedMic : Self.compactMic }

    /// [T-voice-panel-gap-after-edit] Force the current first responder down.
    ///
    /// Clearing `@FocusState` is not sufficient when the focused TextField is
    /// being removed from the view tree in the same layout pass: SwiftUI may
    /// never deliver the resign to UIKit, leaving a phantom keyboard inset
    /// reserved on the window (the bottom gap). Dispatched to the next runloop
    /// turn so the focus clear commits first — sending the action synchronously
    /// from inside the state-change handler can land BEFORE SwiftUI has updated
    /// the responder and be a no-op. Idempotent: a no-op when nothing is
    /// focused.
    private static func releaseKeyboardResponder(reason: String) {
        DispatchQueue.main.async {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            let hadResponder = window?.endEditing(true) ?? false
            VoiceLog.log("[voice-edit] releaseKeyboardResponder(\(reason)) endEditing=\(hadResponder)")
        }
    }

    /// Hard ceiling: the whole panel may not exceed 60% of the screen height.
    ///
    /// [FIX-261025-25] ...nor make the composer stack it sits in (tool
    /// preview, input bar) taller than `ComposerRoom.composerShare` of the
    /// visible area. 60% of the scene alone ignored everything else on the
    /// page: with the transcript editor's keyboard up (or on a short screen -
    /// a phone in landscape, the iPhone Duo's outer screen) the panel ran up
    /// under the navigation bar and the status bar and its first lines could
    /// not be seen. The 60% stays as the upper bound, so where there is room
    /// (a phone held upright, keyboard down, no tool preview) nothing changes.
    ///
    /// On a short visible area (a phone in landscape: ~300pt) that share
    /// leaves the band no line at all, so the panel may then go past it - but
    /// only as far as two lines of transcript need, and never past the top
    /// of the visible area.
    private var maxPanelHeight: CGFloat { settledPanelCap ?? measuredPanelCap }

    /// The cap as measured this pass; `settledPanelCap` follows it.
    private var measuredPanelCap: CGFloat {
        if viewModel.isEditingTranscript { return editPanelCap }
        let sceneCap = SceneMetrics.bounds.height * 0.6
        guard lastPanelFrame.height > 0,
              let fit = room.maxHeight(partBottom: lastPanelFrame.maxY, chromeAbove: panelChromeAbove),
              let fitAll = room.maxHeight(partBottom: lastPanelFrame.maxY, chromeAbove: panelChromeAbove, share: 1)
        else { return sceneCap }
        let twoLines = Self.expandedBaseHeight + Self.expandedChromeOverhead + Self.transcriptTwoLines
        return min(sceneCap, max(fit, min(twoLines, fitAll)))
    }

    /// [FIX-261025-25] Band height of two lines of `.body` text.
    private static let transcriptTwoLines: CGFloat = 44

    // MARK: Edit layout [FIX-261027-04]
    //
    // While the transcript is edited by keyboard the panel is the transcript
    // and its status row only: dictation is paused, so the large mic and the
    // model chip have nothing to do, and the composer's own button row below
    // the panel (+, /, keyboard / mic, send) stays. On a short page - the
    // iPhone Duo's outer screen with the keyboard up leaves ~220pt between
    // the navigation bar and the keyboard - the display layout's fixed 170pt
    // plus the tool preview above did not fit: the cap squeezed the panel
    // below its own content, which then spilled out over its top edge under
    // the tool preview, and the text being edited could not be seen
    // (INV-261027-05).
    //
    // The band shows at least `editMinLines` lines. Where the page has less
    // room, it is found in this order: the tool preview above the composer
    // leaves while editing (`ComposerRoom.toolPreviewYielded`), then the
    // panel may take the whole visible height instead of its 85% share, and
    // only then does the text step down a size. The panel is never shorter
    // than its own content, and it is clipped, so nothing is drawn above it.

    /// Lines of transcript the editor always shows.
    private static let editMinLines: CGFloat = 3
    /// The editor's text inset, top and bottom (`TranscriptEditor`).
    private static let editTextInset: CGFloat = 4

    /// Everything in the edit layout but the band: the vertical padding
    /// (8 + 8), the controls' top padding (6), one row gap and the status row.
    private var editChrome: CGFloat {
        16 + 6 + Self.expandedStackSpacing + editStatusRowHeight
    }

    private func editLineHeight(tier: Int) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return UIFont.preferredFont(forTextStyle: Self.transcriptUIStyles[tier], compatibleWith: traits).lineHeight
    }

    /// The band that shows `editMinLines` lines in style `tier`.
    private func editMinBand(tier: Int) -> CGFloat {
        ceil(Self.editMinLines * editLineHeight(tier: tier)) + 2 * Self.editTextInset
    }

    /// Room for the band within the composer's share of the visible area
    /// (or another `share` of it); nil before it has been measured.
    private func editBandRoom(share: CGFloat = ComposerRoom.composerShare) -> CGFloat? {
        guard lastPanelFrame.height > 0,
              let fit = room.maxHeight(partBottom: lastPanelFrame.maxY, chromeAbove: panelChromeAbove, share: share)
        else { return nil }
        return fit - editChrome
    }

    /// Whether the editor wants the tool preview's room: its share of the
    /// page holds fewer than `editMinLines` lines.
    private var editWantsToolPreviewRoom: Bool {
        guard viewModel.isEditingTranscript, let band = editBandRoom() else { return false }
        return band < editMinBand(tier: transcriptTier)
    }

    /// The edit layout's panel cap: the share of the visible area when the
    /// band fits in it, all of it when not, and in no case less than the
    /// panel's own content (`editChrome` + the minimum band) or more than the
    /// 60% scene ceiling - unless that ceiling is itself below the content.
    private var editPanelCap: CGFloat {
        let minimum = editChrome + editMinBand(tier: transcriptTier)
        let sceneCap = SceneMetrics.bounds.height * 0.6
        guard let shareBand = editBandRoom(), let allBand = editBandRoom(share: 1) else {
            return max(minimum, sceneCap)
        }
        let band = shareBand >= editMinBand(tier: transcriptTier) ? shareBand : allBand
        return max(minimum, min(sceneCap, editChrome + band))
    }

    /// Step the transcript down one size when, with the tool preview gone
    /// and the whole visible area in use, the band still holds fewer than
    /// `editMinLines` lines.
    private func shrinkEditorIfShort() {
        guard viewModel.isEditingTranscript, editYieldSettled,
              transcriptTier < Self.transcriptStyles.count - 1,
              let allBand = editBandRoom(share: 1),
              allBand < editMinBand(tier: transcriptTier) else { return }
        transcriptTier += 1
        VoiceLog.log("[panel-edit] band \(Int(allBand))pt holds under \(Int(Self.editMinLines)) lines → \(Self.transcriptStyles[transcriptTier])")
    }

    /// [FIX-261025-25] Text styles the transcript steps down through when it
    /// no longer fits its band: body (17pt at the default size), subheadline
    /// (15pt), footnote (13pt). Text styles rather than point sizes, so every
    /// step follows Dynamic Type - an accessibility size shrinks from its own
    /// body size. Footnote is the floor: below 13pt a long dictation stops
    /// being readable at a glance, and three steps keep each change rare. At
    /// the floor the band scrolls, pinned to the newest text, as before.
    ///
    /// A step is taken only when the text measured in the current style
    /// overflows the band, and steps only go down while one transcript lasts
    /// - more text never brings a larger size back, so the size never pumps
    /// as words arrive. It goes back up when the transcript is cleared, or
    /// when the band itself grows (keyboard down, rotation, a bigger screen)
    /// enough for a larger style to fit, which `fittingTier` measures before
    /// anything is shown in it.
    private static let transcriptStyles: [Font.TextStyle] = [.body, .subheadline, .footnote]
    private static let transcriptUIStyles: [UIFont.TextStyle] = [.body, .subheadline, .footnote]

    private var transcriptFont: Font { .system(Self.transcriptStyles[transcriptTier]) }

    /// The largest style whose wrapped text fits `cap`, measured with TextKit
    /// at the band's width and the current Dynamic Type size; the smallest if
    /// none does. Nil before the width is known.
    private func fittingTier(for cap: CGFloat) -> Int? {
        guard transcriptTextWidth > 0 else { return nil }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        for (tier, style) in Self.transcriptUIStyles.enumerated() {
            let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
            let height = (viewModel.transcript as NSString).boundingRect(
                with: CGSize(width: transcriptTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font, .paragraphStyle: paragraph],
                context: nil).height
            if ceil(height) <= cap { return tier }
        }
        return Self.transcriptStyles.count - 1
    }

    /// Step down one style if the transcript, measured in its current style,
    /// overflows the band. Not while editing: the editor does not report its
    /// height, and a change of size under the caret would be disorienting.
    private func shrinkTranscriptIfOverflowing(height: CGFloat) {
        guard !viewModel.isEditingTranscript,
              transcriptTier < Self.transcriptStyles.count - 1,
              height > transcriptMaxHeight + 1 else { return }
        transcriptTier += 1
        VoiceLog.log("[panel-font] transcript \(Int(height))pt over band \(Int(transcriptMaxHeight))pt → \(Self.transcriptStyles[transcriptTier])")
    }

    /// Tallest the transcript band may grow before it starts scrolling.
    /// [T-ios-voice-transcript-blank-band] Subtract the in-frame chrome too, so
    /// a saturated band still fits inside the 60% panel cap instead of being
    /// clipped by it (the cap is applied by `min(maxPanelHeight, …)` in
    /// `effectiveHeight`, which would otherwise silently shave the band).
    private var transcriptMaxHeight: CGFloat {
        if viewModel.isEditingTranscript {
            return max(editMinBand(tier: transcriptTier), maxPanelHeight - editChrome)
        }
        return max(40, maxPanelHeight - Self.expandedBaseHeight - Self.expandedChromeOverhead)
    }

    /// [T-ios-voice-transcript-blank-band] Chrome that lives INSIDE the panel's
    /// `.frame(height: effectiveHeight)` but is not part of `expandedBaseHeight`:
    /// the body's own `.padding(.vertical, 8)` (applied before the frame, so it
    /// eats into it) plus the `VStack(spacing: 8)` gap between the transcript
    /// band and the status line. `effectiveHeight` has to reserve these on top
    /// of the band, or the band is handed less room than it asked for.
    private static let expandedChromeOverhead: CGFloat = 8 * 2 + expandedStackSpacing   // vpad + spacing

    /// Minimum band height. One line of `.body` is ~20-22pt, so the old 28pt
    /// floor was already tight; it is kept as the floor for the band ITSELF, but
    /// `effectiveHeight` now budgets the chrome separately so the floor is
    /// actually delivered instead of being eaten by padding.
    private static let transcriptMinHeight: CGFloat = 28

    /// Visible transcript band height = content height, clamped to the cap.
    private var transcriptBandHeight: CGFloat {
        guard viewModel.isEditingTranscript || !viewModel.transcript.isEmpty else { return 0 }
        // [FIX-261027-04] The editor's own content height, at least the
        // minimum band (`transcriptMaxHeight` is never below it).
        if viewModel.isEditingTranscript {
            return min(max(editContentHeight, editMinBand(tier: transcriptTier)), transcriptMaxHeight)
        }
        return min(max(transcriptContentHeight, Self.transcriptMinHeight), transcriptMaxHeight)
    }

    /// [T-voice-scroll-gesture-priority] Should the panel's drag gesture step
    /// aside and let the transcript ScrollView have the touch?
    ///
    /// [FIX-261025-25] Whenever the transcript can scroll at all - at its top
    /// as well. This used to hand the touch back to the panel at the top
    /// boundary (`isScrollable && !atTop`), so that a downward pull there
    /// could collapse it. But the panel's high-priority drag then took EVERY
    /// vertical drag on a transcript scrolled to its top, upward ones too: the
    /// text could not be scrolled back down, and the drag did nothing either
    /// (the old onEnded found the content not at its bottom and dropped it).
    /// The pull past the top is now read from the scroll view's own pan
    /// (`TranscriptScrollProbe`, `pullDownCount`), which sees exactly the part
    /// of the drag the content could no longer follow.
    ///
    /// When the transcript is too short to scroll this is false, and the panel
    /// takes the drag as before: down collapses, up is swipe-to-send.
    private var panelDragAbsorbedByScroll: Bool {
        transcriptScroll.isScrollable
    }

    /// Effective panel height per mode. Expand grows with the transcript up to the
    /// 60%-screen cap, after which the transcript scrolls internally.
    private var effectiveHeight: CGFloat {
        guard expanded else { return Self.compactHeight }
        // [FIX-261027-04] The edit layout: the band and its chrome, nothing
        // capped below what they need.
        if viewModel.isEditingTranscript { return editChrome + transcriptBandHeight }
        let band = transcriptBandHeight
        // [T-ios-voice-transcript-blank-band] Reserve the in-frame chrome, not
        // just `band + 8`.
        //
        // The old arithmetic added a bare 8pt for the VStack spacing and ignored
        // the body's `.padding(.vertical, 8)` — which is applied BEFORE
        // `.frame(height: effectiveHeight)` and therefore consumes 16pt from
        // INSIDE that height. The band then asked for more room than the layout
        // could give it and was squeezed: with a short/not-yet-measured
        // transcript (the 28pt floor) the panel reserved 196pt but left only
        // 12pt for the band — less than one line of body text — so the panel
        // rendered as a tall block with a blank transcript area even though the
        // text was there. That is the reported "面板展开但看不到文字".
        return min(maxPanelHeight, Self.expandedBaseHeight + (band > 0 ? band + Self.expandedChromeOverhead : 0))
    }

    var body: some View {
        Group {
            if expanded {
                expandedBody
                    .transition(.identity)
            } else {
                compactBody
                    .transition(.identity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .frame(height: effectiveHeight)
        // [FIX-261027-04] While editing, nothing is drawn outside the panel.
        // The display layout is left unclipped: the mic's recording rings
        // and the stall pill may reach past its edges.
        .clipShape(PanelEditClip(active: viewModel.isEditingTranscript))
        .background(
            // Long-press a blank area → Paste. Placed on a background
            // layer so it doesn't compete with interactive child views
            // (VoiceDeleteButton's UILongPressGestureRecognizer, mic
            // button, etc.) for gesture priority.
            //
            // [FIX-261027-03] One fixed item; the pasteboard is read only
            // when it is tapped. The menu's content is built during `body`,
            // and asking `hasImages` / `hasStrings` there is a synchronous
            // XPC on every body pass - one stalled for 10s under thermal
            // pressure and the scene-update watchdog killed the app
            // (0x8BADF00D, adding an image in voice mode).
            Color.clear
                .contentShape(Rectangle())
                .contextMenu {
                    Button {
                        pasteFromPasteboard()
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                }
        )
        // Compact↔expand toggle (top-left) + globe (top-right). Pinned to the top
        // corners in BOTH modes. Leading/trailing insets = 12 to line up with the
        // bottom toolbar's `+` and send buttons (inputBottomRow padding 12).
        .overlay(alignment: .topLeading) {
            expandCollapseButton
                .padding(.top, 10)
                .padding(.leading, 12)
        }
        .overlay(alignment: .topTrailing) {
            // [voice-correction, experimental] In DEBUG, this corner doubles as the
            // correction-suggestion affordance (design §15.3.2): once the transcript has
            // landed, switching the RECOGNITION language is meaningless (the audio is
            // already transcribed), so the slot is free — and reusing it costs zero new
            // screen space and no layout reflow, since the sparkles button has exactly the
            // globe's 30×30 pill geometry.
            //
            voiceCorrectionOrLanguageMenu
                .padding(.top, 10)
                .padding(.trailing, 12)
        }
        // Vertical drag controls the panel:
        //  • while editing → drag down dismisses the keyboard / exits editing;
        //  • otherwise → drag down collapses (expand→compact), drag up expands.
        // Ranked BELOW the delete control (a UIKit recognizer, which sidesteps
        // SwiftUI priority entirely) and ABOVE the outer swipe-to-send (a
        // .simultaneousGesture), so a collapse/expand swipe never doubles as a send.
        //
        // [T-voice-scroll-gesture-priority] Conflicts I + H + C.
        //
        // The priority is now CONDITIONAL on the transcript's scroll boundary.
        // Previously this was an unconditional `.highPriorityGesture`, which
        // outranks any inner ScrollView's pan — so every vertical drag past 18pt
        // anywhere in the panel was hijacked into collapse/expand (or exit-edit),
        // and a long transcript could never actually be scrolled in EITHER mode.
        //
        // Gating only the ACTION (deciding inside onEnded) would not have fixed
        // it: highPriorityGesture steals the touch from the ScrollView the moment
        // it engages, so the content would still refuse to scroll no matter what
        // we did at the end. The arbitration has to change WHICH gesture receives
        // the touch. Hence:
        //
        //   • transcript can still scroll the way the finger is moving
        //       → attach at DEFAULT priority, which loses to the inner
        //         ScrollView's pan: the content scrolls, the panel stays put.
        //   • at the boundary (or not scrollable at all)
        //       → attach at HIGH priority exactly as before: the panel claims the
        //         drag and collapses / expands / exits editing.
        //
        // This is the native "content scrolls, then hands off to the container at
        // the boundary" behaviour (UIScrollView inside a pan-to-dismiss sheet).
        // `panelDragAbsorbedByScroll` is recomputed per body pass from the live
        // boundary state, so the hand-off flips the instant the content bottoms out.
        //
        // Conflict C: this is now the ONLY exit-edit drag. The competing
        // minimumDistance-60 recognizer that used to sit on the edit-mode
        // ScrollView is gone (see transcriptArea) — two recognizers racing to call
        // endEditing(resume:) at different thresholds is the likeliest source of
        // the isEditingTranscript flapping in earlier device logs.
        .coordinateSpace(name: Self.panelSpace)
        .modifier(PanelDragGestureModifier(
            // [T-voice-edit-gesture-exclusive] In edit mode the modifier installs
            // NO gesture, so this whole handler only ever runs when NOT editing.
            // The exit-edit branch and the synthetic-onEnded (`panelDragInFlight`)
            // defenses are gone: there is no panel gesture to synthesize a
            // callback or race the editor while editing.
            isEditing: viewModel.isEditingTranscript,
            absorbedByScroll: panelDragAbsorbedByScroll,
            onDragChanged: {
                // A real finger drag always fires onChanged before onEnded; a
                // synthetic terminal onEnded (from the .gesture↔.highPriorityGesture
                // identity swap when the scroll boundary flips mid-touch) has none.
                // Requiring this before acting keeps a boundary flip from emitting a
                // phantom collapse/expand.
                panelDragInFlight = true
            },
            onDragEnded: { value in
                let began = panelDragInFlight
                panelDragInFlight = false

                let dy = value.translation.height
                guard abs(dy) > 18, abs(value.translation.width) < 110 else { return }
                // Only a real drag (had a paired onChanged) may move the panel.
                guard began else { return }
                // [FIX-261025-25] A drag on a transcript that scrolls is the
                // transcript's (its pull past the top collapses, see
                // `pullDownCount`); one that starts anywhere else in the panel
                // moves the panel whatever the transcript's scroll position.
                if transcriptScroll.isScrollable, transcriptBandFrame.contains(value.startLocation) {
                    VoiceLog.log("[voice-gesture] drag on the scrolling transcript left to it (dy=\(Int(dy)))")
                    return
                }
                if dy > 0 {
                    if expanded {
                        VoiceLog.log("drag down → collapse")
                        withAnimation(.easeInOut(duration: 0.28)) { expanded = false }
                    }
                } else {
                    if !expanded {
                        VoiceLog.log("drag up → expand")
                        withAnimation(.easeInOut(duration: 0.28)) { expanded = true }
                    }
                }
            }
        ))
        .animation(.easeInOut(duration: 0.28), value: expanded)
        // [FIX-261025-25] Pulled down past the transcript's top: collapse.
        .onChange(of: transcriptScroll.pullDownCount) { _ in
            guard expanded, !viewModel.isEditingTranscript else { return }
            VoiceLog.log("[voice-gesture] pull past the transcript's top → collapse")
            withAnimation(.easeInOut(duration: 0.28)) { expanded = false }
        }
        // [FIX-261027-04] The editor's share of the page holds fewer than its
        // minimum lines: the tool preview leaves until editing ends. Latched,
        // since the room it frees would otherwise call it straight back.
        .onChange(of: editWantsToolPreviewRoom) { wants in
            guard wants, !room.toolPreviewYielded else { return }
            room.toolPreviewYielded = true
            VoiceLog.log("[panel-edit] band under \(Int(Self.editMinLines)) lines → tool preview yields")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard viewModel.isEditingTranscript else { return }
                editYieldSettled = true
            }
        }
        .onChange(of: editYieldSettled) { _ in shrinkEditorIfShort() }
        .onChange(of: Int(editBandRoom(share: 1) ?? 0)) { _ in shrinkEditorIfShort() }
        // [FIX-261025-25] Every change of the cap, with what it came from.
        .onChange(of: measuredPanelCap) { measured in
            guard let cap = ComposerRoom.settle(measured, over: settledPanelCap) else { return }
            settledPanelCap = cap
            VoiceLog.log("[panel-cap] maxPanel=\(Int(cap)) bandCap=\(Int(transcriptMaxHeight)) scene=\(Int(SceneMetrics.bounds.height)) visible=\(Int(room.visible.minY))…\(Int(room.visible.maxY)) panelBottom=\(Int(lastPanelFrame.maxY)) chromeAbove=\(Int(panelChromeAbove))")
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        let f = geo.frame(in: .global)
                        lastPanelFrame = f
                        VoiceLog.log("[panel-layout] frame y=\(Int(f.minY))…\(Int(f.maxY)) x=\(Int(f.minX))…\(Int(f.maxX)) w=\(Int(f.width)) h=\(Int(f.height)) expanded=\(expanded)")
                    }
                    .onChange(of: geo.frame(in: .global)) { f in
                        lastPanelFrame = f
                        VoiceLog.log("[panel-layout] frame y=\(Int(f.minY))…\(Int(f.maxY)) x=\(Int(f.minX))…\(Int(f.maxX)) w=\(Int(f.width)) h=\(Int(f.height)) expanded=\(expanded)")
                    }
                    // [FIX-261025-25] Read in the same pass as the frame.
                    .onAppear { panelChromeAbove = geo.frame(in: .named(ComposerRoom.stackSpace)).minY }
                    .onChange(of: geo.frame(in: .named(ComposerRoom.stackSpace)).minY) { panelChromeAbove = $0 }
            }
        )
        // [T-voice-bg-fg-gap] (b) Keyboard notifications relative to this panel —
        // frame + who holds focus. The 48pt background shift could only be
        // attributed by seeing whether UIKit broadcast a keyboard frame during
        // the bg/fg window.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            let f = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            VoiceLog.log("[voice-kbd] willShow end=\(Int(f.minY))h\(Int(f.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused) panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY))")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in
            let f = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            VoiceLog.log("[voice-kbd] didShow end=\(Int(f.minY))h\(Int(f.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused) panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY))")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            VoiceLog.log("[voice-kbd] willHide editing=\(viewModel.isEditingTranscript) focused=\(editFocused) panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY))")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            VoiceLog.log("[voice-kbd] didHide editing=\(viewModel.isEditingTranscript) focused=\(editFocused) panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY))")
        }
        // [T-voice-bg-fg-gap] (c) Panel position at every app-lifecycle edge —
        // pins WHEN the shift happens (send→bg, bg pass, fg return).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            VoiceLog.log("[voice-lifecycle] willResignActive panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY)) h=\(Int(lastPanelFrame.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused)")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            VoiceLog.log("[voice-lifecycle] didEnterBackground panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY)) h=\(Int(lastPanelFrame.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused)")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            VoiceLog.log("[voice-lifecycle] willEnterForeground panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY)) h=\(Int(lastPanelFrame.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused)")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            VoiceLog.log("[voice-lifecycle] didBecomeActive panelY=\(Int(lastPanelFrame.minY))…\(Int(lastPanelFrame.maxY)) h=\(Int(lastPanelFrame.height)) editing=\(viewModel.isEditingTranscript) focused=\(editFocused)")
        }
        #if DEBUG
        // [debug-rpc voice bridge] Synthetic debug.tap can't reach SwiftUI
        // buttons, so on-device e2e voice tests (play audio at the phone, then
        // inspect debug.voiceInputs) drive the mic via this notification from
        // the debug server's `debug.voice.panel {action:"mic"}` instead.
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MinisDebugVoiceMicTap"))) { _ in
            VoiceLog.log("[debug-bridge] mic tap via debug.voice.panel")
            if showCancelIcon {
                viewModel.cancelTranscription()
            } else {
                viewModel.handleMainButtonTap()
            }
        }
        #endif
        .onAppear {
            VoiceLog.log("[panel-lifecycle] onAppear expanded=\(expanded) transcript=\(viewModel.transcript.count)ch state=\(viewModel.state) effectiveH=\(Int(effectiveHeight))")
            viewModel.accumulate = true
            refreshActiveLabels()
            // Pay the jieba dictionary load (~1.9s on an iPhone 11, first call only) now,
            // while the user is still speaking — not inside the correction that follows.
            VoiceCorrectionEngine.warmUp()
            // Seamless text → voice: carry whatever was typed into the transcript
            // so dictation appends to it (and it shows in the panel). Voice → text
            // already carries because inputText mirrors the transcript live.
            // [T-ios-voice-keyboard-text-carry] Seed UNCONDITIONALLY (even when
            // empty): reset(clearTranscript: false) keeps the transcript across a
            // voice→keyboard switch, so if the user then clears/sends the input
            // and re-enters voice mode, a stale transcript would otherwise
            // resurrect the old text here.
            viewModel.setTranscript(inputText)
            // Open expanded ONLY when the user just switched text→voice; otherwise
            // resume the remembered expand/compact state (cross-session memory).
            if voiceMode.enteredFromText {
                voiceMode.enteredFromText = false
                VoiceLog.log("enteredFromText → expand")
                expanded = true
            }
            // Don't auto-start: show "Tap to speak" and let the user tap the mic.
            viewModel.prepare()
        }
        // [voice-correction] No auto-correction .onChange here by design — correction is
        // manual, driven solely by the top-right AI-correction button (runManualCorrection).
        .onDisappear {
            VoiceLog.log("[panel-lifecycle] onDisappear expanded=\(expanded) transcript=\(viewModel.transcript.count)ch state=\(viewModel.state)")
            // [T-voice-panel-gap-after-edit] The panel can be torn down (voice→text
            // toggle, session switch) while the transcript editor still holds the
            // keyboard. Releasing focus here alone is not enough — the view is
            // already leaving — so force the responder down as well.
            room.toolPreviewYielded = false
            if editFocused {
                editFocused = false
                Self.releaseKeyboardResponder(reason: "panel-disappear")
            }
            viewModel.stopListening()
        }
        // [T-voice-panel-gap-after-edit] SINGLE authoritative teardown for the
        // transcript editor's keyboard.
        //
        // Root cause of the "composer floats ~48pt above the bottom with a black
        // gap under it, persists until the next keyboard cycle": when
        // `isEditingTranscript` flips false, the `if` branch in `transcriptArea`
        // — which OWNS the focused TextField — is removed from the view tree in
        // the SAME layout pass. If the TextField is still first responder at that
        // moment, UIKit never gets a clean resign, and SwiftUI's automatic
        // keyboard avoidance keeps a stranded bottom inset reserved on the window
        // (observed: composer bottom stuck at y=792 instead of the correct y=840
        // on an 874pt screen — an 82pt phantom keyboard inset). The in-view
        // dismiss paths (Done button, swipe-down) DO set `editFocused = false`,
        // but they set it in the same tick the branch disappears, so the resign
        // races the teardown; and the view-model-driven paths
        // (`clearAndRearm()` on send, any external `endEditing()`) never clear
        // `editFocused` at all — the view owns that @FocusState, the model can't
        // reach it. Same failure class as the offscreen-WebView phantom keyboard
        // (8232308a): a responder that goes away without resigning.
        //
        // Observing the model's flag covers EVERY path (button, gesture, send,
        // external) in one place, and the explicit responder release guarantees
        // the keyboard is actually gone even if the TextField is already unmounted.
        .onChange(of: viewModel.isEditingTranscript) { isEditing in
            let wasFocused = editFocused
            VoiceLog.log("[voice-edit] isEditingTranscript→\(isEditing) editFocused=\(wasFocused)")
            guard !isEditing else { return }
            // [FIX-261027-04] The tool preview comes back with the display layout.
            room.toolPreviewYielded = false
            editYieldSettled = false
            editFocused = false
            // Only force the responder down when OUR editor actually held it.
            // `editFocused` is true only for this panel's transcript TextField, so
            // this can never steal the keyboard from the text composer — which
            // matters on the voice→text mic toggle, where `reset()` clears
            // `isEditingTranscript` and the PastableTextView mounts and autofocuses
            // in the same beat. When the editor wasn't focused there is no stranded
            // responder to release, so the clear alone is sufficient.
            guard wasFocused else { return }
            Self.releaseKeyboardResponder(reason: "end-editing")
        }
        // Reverse mirror: when the composer's inputText is changed EXTERNALLY
        // (e.g. "add selected reply to input", share/paste injection), pull it
        // back into the voice transcript so the panel shows it. Guarded against the
        // transcript→inputText loop above (which leaves them already equal).
        .onChange(of: inputText) { newValue in
            if viewModel.transcript != newValue {
                viewModel.setTranscript(newValue)
                VoiceLog.log("external input → transcript sync: \"\(newValue.prefix(40))\"")
                if !expanded, !newValue.isEmpty {
                    VoiceLog.log("external input → expand (text=\(newValue.count) chars)")
                    withAnimation(.easeInOut(duration: 0.28)) { expanded = true }
                }
            }
        }
        // [FIX-261025-25] A cleared transcript starts again at full size.
        .onChange(of: viewModel.transcript.isEmpty) { isEmpty in
            if isEmpty, transcriptTier != 0 {
                transcriptTier = 0
                VoiceLog.log("[panel-font] transcript cleared → body")
            }
        }
        // [FIX-261025-25] A band that shrank may need a smaller style; one
        // that grew may fit a larger one again.
        .onChange(of: transcriptMaxHeight) { cap in
            guard !viewModel.isEditingTranscript, !viewModel.transcript.isEmpty else { return }
            if transcriptTier > 0, let fit = fittingTier(for: cap), fit < transcriptTier {
                VoiceLog.log("[panel-font] band now \(Int(cap))pt → \(Self.transcriptStyles[fit])")
                transcriptTier = fit
            } else {
                shrinkTranscriptIfOverflowing(height: transcriptContentHeight)
            }
        }
        .onChange(of: viewModel.transcript) { newValue in
            // Mirror the recognized text into the composer field ONLY. Never
            // auto-send — the user reviews then taps Send (or the swipe/return).
            if inputText != newValue {
                inputText = newValue
                VoiceLog.log("filled input field (no auto-send): \"\(newValue)\"")
            }
            // Recognized text while compact → expand immediately so the user sees
            // the transcript. (A send clears the transcript to "" first, so that
            // path won't re-expand.)
            if !expanded, !newValue.isEmpty {
                VoiceLog.log("transcript change → expand (text=\(newValue.count) chars)")
                withAnimation(.easeInOut(duration: 0.28)) { expanded = true }
            }
        }
        // [T-voice-asr-failure-retry-prompt] A failed transcription keeps its
        // audio and asks, one utterance at a time, instead of dropping it.
        .alert(
            AppLocalized("Transcription failed"),
            isPresented: Binding(
                get: { viewModel.retryPrompt != nil },
                set: { _ in }
            ),
            presenting: viewModel.retryPrompt
        ) { _ in
            Button(AppLocalized("Retry")) { viewModel.retryFailedUtterance() }
            Button(AppLocalized("Discard"), role: .destructive) { viewModel.discardFailedUtterance() }
        } message: { failed in
            Text(AppLocalized("\(Int(failed.seconds.rounded())) seconds of speech could not be transcribed (\(failed.reason)). Try again?"))
        }
        .onChange(of: viewModel.collapseAfterSendToken) { _ in
            // After a recognized utterance is sent, collapse to compact mode.
            // Deferred to the next runloop so a concurrent swipe-to-send drag
            // (which can also flip `expanded` via the in-panel drag gesture in the
            // SAME gesture sequence) can't win the race and leave it expanded.
            VoiceLog.log("collapseAfterSendToken → collapse to compact")
            DispatchQueue.main.async {
                withAnimation(.easeInOut(duration: 0.28)) { expanded = false }
            }
        }
        .onChange(of: voiceSelection.inputEntryId) { _ in
            // User switched the engine — re-resolve and relabel.
            refreshActiveLabels()
            viewModel.refreshInputProvider()
        }
        .sheet(isPresented: $showModelSelector) {
            NavigationStack {
                UnifiedModelPicker(config: .voiceInput())
            }
        }
    }

    private func refreshActiveLabels() {
        // The chip shows "Group · Model" — the group name is rendered separately,
        // so the model label omits the instance suffix to stay short.
        activeModelLabel = VoiceProviderResolver.inputModelLabel(includeInstance: false)
        activeGroupName = VoiceProviderResolver.inputGroupName()
    }

    /// [FIX-261027-03] The long-press menu's Paste: images when the pasteboard
    /// holds any (and the composer takes them), its text otherwise, nothing
    /// when it is empty. Read here, on the tap, never while building the view.
    private func pasteFromPasteboard() {
        let pasteboard = UIPasteboard.general
        if onPasteImage != nil, pasteboard.hasImages, let images = pasteboard.images, !images.isEmpty {
            for image in images { onPasteImage?(image) }
            VoiceLog.log("voice panel paste: \(images.count) image(s)")
            return
        }
        guard var text = pasteboard.string, !text.isEmpty else {
            VoiceLog.log("voice panel paste: pasteboard has no image or text, nothing pasted")
            return
        }
        // [T-paste-placeholder] Long paste: stash in the vm buffer and append
        // only the `[pasted#N]` literal to the transcript (it rides into the
        // composer text and expands at send). Threshold shared via
        // PastePlaceholder.
        if PastePlaceholder.isLong(text), let onPasteLongText {
            let chars = text.count
            if let placeholder = onPasteLongText(text) {
                VoiceLog.log("voice panel paste: long text (\(chars) chars) → \(placeholder)")
                text = placeholder
            } else {
                // [T-paste-huge-to-file] nil = the paste became a .txt
                // attachment; the transcript stays as it is.
                VoiceLog.log("voice panel paste: huge text (\(chars) chars) → file attachment, transcript unchanged")
                return
            }
        }
        let base = viewModel.transcript
        viewModel.setTranscript(base.isEmpty ? text : (base + text))
        if !expanded {
            VoiceLog.log("paste → expand")
            withAnimation(.easeInOut(duration: 0.28)) { expanded = true }
        }
        VoiceLog.log("voice panel paste: +\(text.count) chars")
    }

    // MARK: - Compact mode (just the centered mic, no hints / no chip)

    private var compactBody: some View {
        // Hint (when there's buffered text) sits ABOVE the mic; the whole stack is
        // vertically centered, so the mic shifts down just enough to make room for
        // the hint instead of overlapping it. No hint → mic is dead-centered.
        VStack(spacing: 6) {
            if !viewModel.transcript.isEmpty {
                Text("… \(viewModel.transcript.count) chars …", comment: "Compact voice buffered char count")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            micButtonWithSwitch
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Expanded mode (full status + controls + transcript space)

    private var expandedBody: some View {
        VStack(spacing: Self.expandedStackSpacing) {
            // ── Transcript — wraps, grows with content, then scrolls once the
            // panel hits the 60%-screen cap. Double-tap to correct by keyboard. ──
            if viewModel.isEditingTranscript || !viewModel.transcript.isEmpty {
                transcriptArea
                    .frame(height: transcriptBandHeight)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.panelSpace))
                    } action: { transcriptBandFrame = $0 }
            }

            // ── Status line (with Exit chip while editing). ──
            HStack(spacing: 8) {
                statusLineText
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if viewModel.isEditingTranscript {
                    Button {
                        viewModel.endEditing(resume: false)
                    } label: {
                        Text("Exit", comment: "Exit transcript editing")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                }
            }
            // [T-ios-context-usage-hint] Debounce + fixed display window for
            // the usage line, driven by the request's generation. A newer
            // generation restarts the task (cancelling the old window); the
            // task owns no stored closure capturing the view.
            .task(id: contextUsageHint?.generation) {
                guard let hint = contextUsageHint,
                      hint.generation != voiceUsageHintGeneration else { return }
                voiceUsageHintGeneration = hint.generation
                try? await Task.sleep(nanoseconds: UInt64(Self.usageHintDebounce * 1_000_000_000))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.25)) { voiceUsageHint = hint }
                try? await Task.sleep(nanoseconds: UInt64(Self.usageHintDuration * 1_000_000_000))
                guard !Task.isCancelled, voiceUsageHint?.generation == hint.generation else { return }
                withAnimation(.easeInOut(duration: 0.25)) { voiceUsageHint = nil }
            }
            // Starting a recording is the voice-panel analogue of "input
            // began": the line yields immediately instead of finishing its
            // window over the live recording tips.
            .onChange(of: viewModel.state) { newState in
                if newState == .recording, voiceUsageHint != nil {
                    withAnimation(.easeInOut(duration: 0.2)) { voiceUsageHint = nil }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.state)
            .animation(.easeInOut(duration: 0.2), value: viewModel.isEditingTranscript)
            // [FIX-261027-04] For `editChrome`.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                guard h > 0, abs(h - editStatusRowHeight) > 0.5 else { return }
                editStatusRowHeight = h
            }

            // [FIX-261027-04] The edit layout ends with the status row: the
            // mic, the model chip and the error pill are for dictating.
            if !viewModel.isEditingTranscript {
            // Absorbs spare vertical space so the controls below are pushed to the
            // bottom of the panel. When transcript text grows, this spacer shrinks
            // first — controls stay pinned — before the panel expands upward.
            //
            // [T-voice-status-mic-gap] Capped: uncapped it also absorbed the slack
            // of the EMPTY state, leaving a ~14pt void under the status line with
            // nothing above it to justify the space. `effectiveHeight` was trimmed
            // by the same budget, so the panel closes up instead of the gap merely
            // relocating.
            Spacer(minLength: 0)
                .frame(maxHeight: Self.expandedStatusSlack)

            // ── Transcription error tip ──
            // [T-voice-asr-failure-retry-prompt] Retry is offered by the alert
            // (see `retryPromptAlert`), which keeps the audio until the user
            // decides; this pill only states the last error.
            if let error = viewModel.transcribeError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.orange.opacity(0.12)))
                .transition(.opacity)
            }
            // [voice-correction] Non-error one-off status ("No corrections
            // needed" / "Correction failed…") now shows as a window-level
            // MinisToast instead of an inline pill here — the pill inserted a
            // row into this VStack and shifted the mic button every time it
            // appeared (user feedback: don't consume panel space).

            // ── Central focal mic / waveform button, with a delete control to
            // its right (only when there's text). ──
            ZStack {
                micButtonWithSwitch
                // [T-voice-asr-stall-skip] Delete and the Switch Model pill
                // share the right-hand side and are mutually exclusive: both
                // key off the ONE flag `isASRStalled` (pill when true, delete
                // when false), so they can never show together. The flag drops
                // back as soon as the stall ends — the user switched (skip
                // clears it), the attempt finished or failed on its own, or it
                // was cancelled — and delete returns with it.
                if !viewModel.transcript.isEmpty && !viewModel.isASRStalled {
                    HStack {
                        Spacer()
                        VoiceDeleteButton(
                            onDeleteOne: { viewModel.deleteLastCharacter() },
                            onClearAll: { viewModel.clearTranscript() },
                            isEmpty: { viewModel.transcript.isEmpty }
                        )
                        .padding(.trailing, max(0, (micDiameter / 2) - 6))
                    }
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
                }
            }
            // Cross-fade the swap (the pill animates on the same flag).
            .animation(.easeInOut(duration: 0.2), value: viewModel.isASRStalled)

            // ── Active ASR model chip. ──
            modelChip
            }
        }
        .padding(.top, 6)
    }

    /// Compact↔expand toggle. Mirrors the globe's pill styling.
    private var expandCollapseButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.28)) { expanded.toggle() }
        } label: {
            Image(systemName: expanded ? "chevron.down" : "chevron.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 30, height: 30)
                .background(Circle().fill(ChatColors.inputIconBg))
                .overlay(Circle().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
        .accessibilityLabel(expanded
            ? Text("Collapse voice panel", comment: "Voice panel collapse")
            : Text("Expand voice panel", comment: "Voice panel expand"))
    }

    // MARK: - Transcript area (display ↔ editable)

    @ViewBuilder
    private var transcriptArea: some View {
        // Wrapped in a Group so the extra horizontal inset below applies to
        // both branches uniformly (if/else is a statement, not chainable).
        Group {
        if viewModel.isEditingTranscript {
            // [T-voice-edit-nested-scroll] NO outer ScrollView here: the
            // editor is a UITextView, which scrolls itself. Nesting it in a
            // SwiftUI ScrollView made the text above the caret unreachable by
            // either scroller.
            //
            // [FIX-261027-04] A UITextView of our own instead of
            // `TextField(axis: .vertical)`: it fills the band and scrolls in
            // it, reports its content height (the band follows the text, at
            // least `editMinLines` lines), starts with the caret at the end
            // of the transcript scrolled into view, and keeps the caret in
            // view whenever the selection or the band's height changes - the
            // keyboard coming up shrinks the band under the caret. The
            // keyboard's Done bar is gone: on iOS 26 it floats over the
            // composer's button row, and the status row's Exit does the same.
            TranscriptEditor(
                text: viewModel.transcript,
                font: UIFont.preferredFont(
                    forTextStyle: Self.transcriptUIStyles[transcriptTier],
                    compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))),
                inset: Self.editTextInset,
                isFocused: $editFocused,
                onTextChange: { viewModel.setTranscript($0); inputText = $0 },
                onContentHeight: { h in
                    guard abs(h - editContentHeight) > 0.5 else { return }
                    editContentHeight = h
                }
            )
                .onAppear { editFocused = true }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                // [T-voice-scroll-gesture-priority] Boundary probe (zero-size,
                // non-interactive) — reports the text view's scroll position to
                // the panel gesture.
                .background(TranscriptScrollProbe(state: transcriptScroll).frame(width: 0, height: 0))
            // [T-voice-edit-gesture-exclusive] NO drag recognizer on the editor.
            // While editing, the panel installs no gesture (PanelDragGestureModifier
            // isEditing:true) and this branch adds none either — so the ONLY things
            // recognizing touches here are the text view's own native gestures
            // (caret, selection, internal scroll). Exiting edit is an explicit
            // action, not a drag: the status row's Exit (and the top-right
            // control / send).
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    Text(viewModel.transcript)
                        .font(transcriptFont)
                        .foregroundStyle(ChatColors.primaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: TranscriptContentHeightKey.self,
                                                   value: geo.size.height)
                        })
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { transcriptTextWidth = $0 }
                        .contextMenu {
                            Button(role: .destructive) {
                                viewModel.clearTranscript()
                                VoiceLog.log("cleared transcript via long-press")
                            } label: {
                                Label(AppLocalized("Clear", comment: "Clear transcript context menu"), systemImage: "trash")
                            }
                        }
                        // [T-voice-scroll-gesture-priority] Same boundary probe as
                        // the editing branch — the read-only transcript (used while
                        // dictating / reviewing) must be scrollable too. Overlay
                        // rather than background: the background slot here already
                        // carries the content-height GeometryReader.
                        .overlay(TranscriptScrollProbe(state: transcriptScroll).frame(width: 0, height: 0))
                        .id("voiceTranscriptTail")
                }
                .onPreferenceChange(TranscriptContentHeightKey.self) { h in
                    if abs(h - transcriptContentHeight) > 1 {
                        VoiceLog.log("[panel-lifecycle] transcriptContentHeight \(Int(transcriptContentHeight))→\(Int(h)) effectiveH=\(Int(effectiveHeight))")
                        // [T-voice-inputbar-collapse-selfheal] Mark the LARGE
                        // single-frame collapse specifically. The 2026-08-18
                        // 01:29 blank-composer failure began with 262→42 (a
                        // short transcript replacing a tall dictation band) in
                        // one frame, immediately followed by an intermediate
                        // panel frame past the window bottom and then permanent
                        // silence from the composer's geometry reporting.
                        // Grepping [panel-collapse] gives the next investigation
                        // the trigger instant directly instead of having to
                        // reconstruct it from the height stream.
                        if transcriptContentHeight - h > 120 {
                            VoiceLog.log("[panel-collapse] LARGE transcript shrink \(Int(transcriptContentHeight))→\(Int(h)) (Δ\(Int(transcriptContentHeight - h))) effectiveH=\(Int(effectiveHeight)) — watch the next [InputBarHealth] line for a stalled composer")
                        }
                    }
                    transcriptContentHeight = h
                    // Next turn: a style change made inside this callback
                    // re-measures the text in the same frame, and SwiftUI
                    // drops that second update of the preference - the band
                    // then kept the old, taller height around smaller text.
                    DispatchQueue.main.async { shrinkTranscriptIfOverflowing(height: transcriptContentHeight) }
                }
                // [FIX-261025-25] Keep the newest text in view across a size step.
                .onChange(of: transcriptTier) { _ in
                    proxy.scrollTo("voiceTranscriptTail", anchor: .bottom)
                }
                // Auto-scroll to the newest text as it streams in.
                .onChange(of: viewModel.transcript) { _ in
                    withAnimation(.linear(duration: 0.12)) {
                        proxy.scrollTo("voiceTranscriptTail", anchor: .bottom)
                    }
                }
            }
            // Double-tap to correct by keyboard (pauses VAD).
            .onTapGesture(count: 2) { viewModel.beginEditing() }
        }
        }
        // Extra horizontal inset so wrapped text never reaches under the
        // top-left/top-right circular overlay buttons (expand toggle + language
        // menu, 30pt each at x=[12,42]). The panel has 16pt outer horizontal
        // padding; 32pt more → text starts at 48pt, clearing the 42pt button
        // edge by 6pt on each side.
        .padding(.horizontal, 32)
    }

    // MARK: - Controls

    /// Active ASR engine + its group, tappable to open the model selector.
    private var modelChip: some View {
        Button {
            showModelSelector = true
        } label: {
            HStack(spacing: 5) {
                if let g = activeGroupName {
                    Text(g)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("·").font(.caption2).foregroundStyle(.quaternary)
                }
                Text(activeModelLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.secondary.opacity(0.1)))
        }
    }

    /// Recognition-language switcher (options from the system's preferred locales).
    private var languageMenu: some View {
        Menu {
            ForEach(VoiceLanguages.options) { opt in
                Button {
                    viewModel.language = opt.code
                } label: {
                    if viewModel.language == opt.code {
                        Label(opt.label, systemImage: "checkmark")
                    } else {
                        Text(opt.label)
                    }
                }
            }
        } label: {
            // Globe-only, like the keyboard's language switch key. Matches the
            // other controls: black fill, white icon, subtle border.
            Image(systemName: "globe")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 30, height: 30)
                .background(Circle().fill(ChatColors.inputIconBg))
                .overlay(Circle().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
        .accessibilityLabel(Text("Recognition language: \(VoiceLanguages.option(for: viewModel.language).label)", comment: "Inline voice language switch"))
    }

    // MARK: - Voice correction — design §15.3

    /// Top-right slot: globe (switch recognition language) ⇄ manual AI-correction button.
    ///
    /// [voice-correction] MANUAL by design. Correction is user-initiated: the button is a
    /// standing affordance whenever a transcript exists, and nothing runs until the user
    /// taps it. There is NO automatic background pass and NO auto glyph swap — the earlier
    /// auto-on-transcript flow was removed because a correction should happen when the user
    /// asks for it, not on its own.
    @ViewBuilder
    private var voiceCorrectionOrLanguageMenu: some View {
        if viewModel.isEditingTranscript {
            // Editing: the user's attention is on the keyboard. Show nothing here rather
            // than a button competing for it.
            Color.clear.frame(width: 30, height: 30)
        } else if !viewModel.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A transcript exists → offer manual AI correction. Switching the RECOGNITION
            // language is meaningless once the audio is already transcribed, so this slot is
            // free to host the correction button.
            correctionButton
                .transition(.scale.combined(with: .opacity))
        } else {
            languageMenu
                .transition(.scale.combined(with: .opacity))
        }
    }

    /// Standing "AI correction" button. Tap → run correction on the current transcript;
    /// apply the result in place if the model changed anything, otherwise tell the user
    /// there was nothing to fix.
    private var correctionButton: some View {
        Button {
            // One-time collection-consent prompt on the very first tap
            // (T-voice-correction-collection-consent). After the user answers
            // once — either way — it never shows again; the correction itself
            // runs regardless of the choice.
            if !VoiceCorrectionCollectionConsent.shared.hasPrompted {
                showCollectionConsentPrompt = true
            } else {
                runManualCorrection()
            }
        } label: {
            // Same 30×30 pill as the globe so swapping the glyph never reflows the layout.
            ZStack {
                if isCorrecting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(ChatColors.secondaryText)
                }
            }
            .frame(width: 30, height: 30)
            .background(Circle().fill(ChatColors.inputIconBg))
            .overlay(Circle().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
        .disabled(isCorrecting)
        .accessibilityLabel(Text("Correct transcript with AI", comment: "Voice manual-correction button"))
        .alert(AppLocalized("Improve voice corrections?",
                      comment: "One-time prompt: enable correction data collection"),
               isPresented: $showCollectionConsentPrompt) {
            Button(AppLocalized("Enable", comment: "Enable correction data collection")) {
                VoiceCorrectionCollectionConsent.shared.isEnabled = true
                VoiceCorrectionCollectionConsent.shared.hasPrompted = true
                runManualCorrection()
            }
            Button(AppLocalized("Not Now", comment: "Decline correction data collection"),
                   role: .cancel) {
                VoiceCorrectionCollectionConsent.shared.hasPrompted = true
                runManualCorrection()
            }
        } message: {
            Text("Minis can store your transcript fixes (original → corrected pairs) and accepted AI corrections in a local on-device database to make future voice corrections smarter. Nothing is uploaded. You can change this or clear the data anytime in Settings → Permissions.",
                 comment: "One-time prompt body: correction data collection")
        }
    }

    /// User tapped the AI-correction button. Run the engine on the current transcript and
    /// apply the result in place. Manual, one-shot: no debounce, no auto pass.
    ///
    /// Applying a real change is ALSO the "accepted" signal for learning — the user asked
    /// for the correction and took it — so it records the acceptance the same way the old
    /// apply-suggestion button did. That is what lets the confusion dictionary grow (the
    /// prior auto-flow left acceptance at zero because it required a second explicit tap on
    /// a menu the user rarely opened).
    private func runManualCorrection() {
        let text = viewModel.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !viewModel.isEditingTranscript, !isCorrecting else { return }
        isCorrecting = true
        VoiceLog.log("[VoiceCorrection] manual correction requested transcript=\"\(text.prefix(40))\" len=\(text.count)")

        let context = conversationContext?() ?? .empty
        Task {
            let suggestion = await VoiceCorrectionEngine.shared.correct(
                transcript: text,
                locale: PhoneticNormalizerRegistry.normalizedLocaleKey(viewModel.language),
                context: context,
                trigger: "manual")
            await MainActor.run {
                isCorrecting = false
                // Bail if the transcript changed under us (re-recorded / edited / sent while
                // the model was running) — applying to text no longer on screen is wrong.
                guard viewModel.transcript.trimmingCharacters(in: .whitespacesAndNewlines) == text else {
                    VoiceLog.log("[VoiceCorrection] manual result discarded — transcript changed during run")
                    return
                }
                if suggestion.hasChange {
                    VoiceLog.log("[VoiceCorrection] manual applied: \(suggestion.diffSummary)")
                    withAnimation(.easeInOut(duration: 0.2)) {
                        viewModel.setTranscript(suggestion.corrected)
                    }
                    inputText = suggestion.corrected
                    // Taking a requested correction is the acceptance signal (learning).
                    Task.detached(priority: .utility) {
                        await VoiceCorrectionRecorder.shared.recordSuggestionAccepted(
                            original: suggestion.original,
                            corrected: suggestion.corrected,
                            summary: suggestion.diffSummary)
                    }
                } else {
                    let reason = suggestion.rejectedReason ?? "none"
                    VoiceLog.log("[VoiceCorrection] manual: no change (reason=\(reason))")
                    if reason == "llm_timeout" || reason.hasPrefix("llm_error") {
                        // Infrastructure failure (timeout / empty stream / API
                        // error) — the model never actually judged "no fix
                        // needed". Saying "No corrections needed" here disguises
                        // an outage as a semantic verdict (exactly how the
                        // adaptive-thinking token-burn bug stayed hidden).
                        // [T-voice-correction-fallback] The same notice, plus which
                        // models failed and why (the chat's existing reason words)
                        // when every candidate was tried.
                        let base = AppLocalized("Correction failed, original kept",
                                                comment: "Voice: AI correction call failed (timeout/error); transcript left unchanged")
                        let detail = suggestion.failureDetail ?? ""
                        MinisToast.show(detail.isEmpty ? base : base + "\n" + detail,
                                        duration: detail.isEmpty ? 1.6 : 4,
                                        systemImage: "exclamationmark.triangle.fill")
                    } else {
                        // Model genuinely found nothing to fix — tell the user so
                        // the tap doesn't read as "nothing happened".
                        MinisToast.show(AppLocalized("No corrections needed",
                                               comment: "Voice: AI found nothing to fix"),
                                        systemImage: "sparkles")
                    }
                }
            }
        }
    }

    /// True when the spinner is showing but mic is idle — tapping should cancel.
    ///
    /// [T-voice-asr-stall-skip] Stays the cancel button even when a
    /// transcription has stalled: cancelling is how the user throws the take
    /// away to record it again. Retrying on the next model is a separate
    /// control beside the button (`switchModelButton`).
    private var showCancelIcon: Bool {
        viewModel.isTranscribing && viewModel.state != .recording
    }

    /// The mic button plus, once a transcription has stalled, the
    /// "Switch Model" pill just to its right. The pill is an overlay, so the
    /// button stays exactly where it was (centered) whether or not it shows.
    private var micButtonWithSwitch: some View {
        micButton
            .overlay(alignment: .leading) {
                if viewModel.isASRStalled {
                    switchModelButton
                        .fixedSize()
                        .offset(x: micDiameter + 10)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.isASRStalled)
    }

    /// [T-voice-asr-stall-skip] Offered once a transcription has had no result
    /// for `VoiceInputViewModel.asrStallThreshold` and a next voice model
    /// exists: abandons the hung attempt and continues the same audio on the
    /// next model of the voice group (System recognition last). Only skips —
    /// it does not pause a running capture: the skip re-points later segments
    /// to the new model as well, so recording can simply continue.
    private var switchModelButton: some View {
        Button {
            viewModel.skipStalledTranscription()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Switch Model", comment: "Voice ASR stalled: short label of the button that retries on the next voice model")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(ChatColors.secondaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(ChatColors.inputIconBg))
            .overlay(Capsule().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Retry with the next voice model", comment: "Voice ASR: skip a stalled model button"))
    }

    private var micButton: some View {
        Button {
            if showCancelIcon {
                viewModel.cancelTranscription()
            } else {
                viewModel.handleMainButtonTap()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white)
                    .frame(width: micDiameter, height: micDiameter)
                    .shadow(color: .black.opacity(0.18), radius: expanded ? 7 : 5, y: expanded ? 3 : 2)

                if viewModel.isTranscribing {
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let angle = Angle(degrees: (t / 0.9).truncatingRemainder(dividingBy: 1) * 360)
                        // [T-voice-ring-inside] Inside the white disc, flush with
                        // its rim, fading toward its tail - see TranscribingRingArc.
                        TranscribingRingArc(color: .accentColor, disc: micDiameter)
                            .rotationEffect(angle)
                    }
                }

                switch viewModel.state {
                case .recording:
                    LiveInlineMiniWaveform(source: viewModel.waveform)
                        .frame(width: expanded ? 38 : 26, height: expanded ? 24 : 18)
                default:
                    if showCancelIcon {
                        Image(systemName: "xmark")
                            .font(.system(size: expanded ? 22 : 16, weight: .semibold))
                            .foregroundStyle(.black)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: expanded ? 24 : 18, weight: .medium))
                            .foregroundStyle(.black)
                    }
                }
            }
            .frame(width: micDiameter, height: micDiameter)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.permissionDenied)
        .accessibilityLabel(showCancelIcon
            ? Text("Cancel transcription", comment: "Voice cancel transcription")
            : Text("Toggle recording", comment: "Inline voice mic"))
    }

    // MARK: - [T-ios-context-usage-hint] Usage line in the status row

    /// The status text: the usage line while one is showing, else `stateLabel`.
    ///
    /// Unlike the text composer's placeholder (which now holds the line until
    /// the user types), the voice panel shows it for a fixed window and then
    /// returns to whatever `stateLabel` says at that moment — the user may be
    /// recording or reading a transcript by then, and the label must follow
    /// `viewModel.state`, not snap back to "Tap to speak". Starting a recording
    /// cuts the window short (see the onChange below).
    ///
    /// Number segments are tinted via AttributedString runs so the rest of the
    /// line keeps the `.secondary` style of the row. Colours are chosen for the
    /// panel's DARK surface — the composer's alpha-toned UIColors were tuned
    /// against a pale glass wall and would go muddy here — kept restrained so
    /// the line reads as a status note, not an alert.
    @ViewBuilder
    private var statusLineText: some View {
        if let hint = voiceUsageHint {
            Text(Self.highlightedUsageLine(hint))
                .transition(.opacity)
                .id("usage-\(hint.generation)")
        } else {
            Text(stateLabel)
                .transition(.opacity)
        }
    }

    /// Fixed display window for the usage line on the voice panel.
    static let usageHintDuration: TimeInterval = 3.5
    /// Same debounce as the composer: a burst of quick turns shows one line.
    static let usageHintDebounce: TimeInterval = 0.4

    /// Applies the panel-side tint to the number segments.
    static func highlightedUsageLine(_ hint: ContextUsageHint) -> AttributedString {
        var attributed = AttributedString(hint.text)
        if let tone = usageTint(for: hint.tier) {
            for segment in hint.highlights {
                guard let range = attributed.range(of: segment) else { continue }
                attributed[range].foregroundColor = tone
                attributed[range].font = .subheadline.weight(.medium)
            }
        }
        // [T-quota-composer-hint] The quota figure, tinted by its own tier.
        if let segment = hint.quotaHighlight, let tone = usageTint(for: hint.quotaTier),
           let range = attributed.range(of: segment, options: .backwards) {
            attributed[range].foregroundColor = tone
            attributed[range].font = .subheadline.weight(.medium)
        }
        return attributed
    }

    /// Tints for the dark voice surface. System hues at reduced opacity over
    /// the dark panel come out as a dimmed, desaturated version of themselves
    /// — visible, still clearly "warning" vs "danger", not glaring. Red keeps
    /// a touch more presence than orange so it reads as the more urgent tier.
    static func usageTint(for tier: ContextUsage.Tier) -> Color? {
        switch tier {
        case .normal: return nil
        case .warning: return Color(UIColor.systemOrange).opacity(0.70)
        case .critical: return Color(UIColor.systemRed).opacity(0.78)
        }
    }

    private var stateLabel: String {
        if viewModel.permissionDenied {
            return AppLocalized("Microphone access denied — enable it in Settings", comment: "Inline voice permission denied")
        }
        if let err = viewModel.startError {
            return AppLocalized("Couldn't start microphone: \(err)", comment: "Inline voice start error")
        }
        if viewModel.isEditingTranscript {
            return AppLocalized("Editing — tap mic to resume", comment: "Inline voice editing state")
        }
        // [T-voice-send-lock] Send was tapped; the message goes out as soon as
        // recognition has finished. Says why the send button is busy.
        if viewModel.isFinishingForSend {
            return AppLocalized("Transcribing, then sending…", comment: "Voice input: status while a tapped Send waits for speech recognition to finish")
        }
        switch viewModel.state {
        case .waiting:
            if !viewModel.transcript.isEmpty {
                let tips = [
                    AppLocalized("Double-tap text to edit", comment: "Voice tip: edit transcript"),
                    AppLocalized("Tap mic to continue", comment: "Voice tip: resume dictation"),
                    AppLocalized("Hold ⌫ to clear all", comment: "Voice tip: long press delete to clear"),
                ]
                return tips[viewModel.resultTipIndex % tips.count]
            }
            return AppLocalized("Tap to speak", comment: "Inline voice waiting")
        case .recording:
            let tips = [
                AppLocalized("Tap to transcribe", comment: "Voice tip: tap mic to stop and transcribe"),
                AppLocalized("Listening…", comment: "Voice tip: steady recording"),
                AppLocalized("Long press to paste", comment: "Voice tip: paste from clipboard"),
                AppLocalized("Listening…", comment: "Voice tip: steady recording"),
            ]
            return tips[viewModel.recordingTipIndex % tips.count]
        case .processing: return AppLocalized("Recognizing…", comment: "Inline voice processing")
        case .result:
            let tips = [
                AppLocalized("Double-tap text to edit", comment: "Voice tip: edit transcript"),
                AppLocalized("Tap mic to continue", comment: "Voice tip: resume dictation"),
                AppLocalized("Hold ⌫ to clear all", comment: "Voice tip: long press delete to clear"),
            ]
            return tips[viewModel.resultTipIndex % tips.count]
        }
    }
}

// MARK: - Delete control (tap = one char, long-press = repeat, swipe-up = clear all)

/// Holds the per-char repeat + 2s hold timers OUTSIDE the SwiftUI struct so they
/// survive body re-renders. A `@State var Timer?` lives in SwiftUI's backing
/// store and the gesture closures capture a stale `self` copy, so the timers
/// never fire reliably (long-press delete + Clear-all both silently break). A
/// reference-typed `@StateObject` is stable across re-renders, so the timers
/// stay live on the RunLoop.
private final class DeleteButtonState: ObservableObject {
    /// Becomes true after a 2s hold — gates the "Clear all" affordance. Drives
    /// UI, so it's @Published.
    @Published var canClearAll = false

    private var repeatTimer: Timer?
    private var holdTimer: Timer?

    func startRepeat(action: @escaping () -> Void) {
        stopRepeat()
        // .common run-loop mode: while a DragGesture is active the main run loop is
        // in .tracking mode, where a default-mode Timer never fires — that's why the
        // long-press repeat-delete silently broke. Adding it in .common makes it
        // fire during the press.
        let t = Timer(timeInterval: 0.12, repeats: true) { _ in
            VoiceLog.log("[delete] repeat tick")
            action()
        }
        RunLoop.main.add(t, forMode: .common)
        repeatTimer = t
    }

    func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    func startHoldTimer(after seconds: TimeInterval) {
        stopHoldTimer()
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            withAnimation(.easeInOut(duration: 0.2)) { self?.canClearAll = true }
        }
        RunLoop.main.add(t, forMode: .common)
        holdTimer = t
    }

    func stopHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = nil
    }

    /// Reset everything when the press ends.
    func reset() {
        stopRepeat()
        stopHoldTimer()
        canClearAll = false
    }
}

private struct VoiceDeleteButton: View {
    let onDeleteOne: () -> Void
    let onClearAll: () -> Void
    /// Called each repeat tick; returns true when the transcript is empty so the
    /// Timer auto-stops (prevents lingering deletes eating newly-arrived text).
    var isEmpty: () -> Bool = { false }

    @StateObject private var state = DeleteButtonState()
    @State private var pressing = false
    /// Diameter of the delete button.
    private static let diameter: CGFloat = 47

    var body: some View {
        Image(systemName: "delete.left.fill")
            .font(.system(size: 21, weight: .medium))
            .foregroundStyle(ChatColors.secondaryText)
            .frame(width: Self.diameter, height: Self.diameter)
            .background(Circle().fill(ChatColors.inputIconBg))
            .overlay(Circle().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))
            .scaleEffect(pressing ? 0.9 : 1.0)
            .overlay(
                DeletePressOverlay(
                    onBegan: { [state] in
                        pressing = true
                        onDeleteOne()
                        state.startRepeat {
                            if isEmpty() { state.reset(); return }
                            onDeleteOne()
                        }
                    },
                    onEnded: { [state] in
                        state.reset()
                        withAnimation(.easeInOut(duration: 0.15)) { pressing = false }
                    }
                )
            )
            .onDisappear { state.reset() }
            .accessibilityLabel(Text("Delete dictated text", comment: "Voice delete button"))
    }
}

/// UIKit-based press recognizer that fires immediately on touch-down and keeps
/// firing repeat-delete via the `DeleteButtonState` Timer until touch-up. Using
/// UIKit's `UILongPressGestureRecognizer(minimumPressDuration: 0)` completely
/// sidesteps SwiftUI's gesture priority — the parent's `highPriorityGesture`
/// (panel collapse drag) can no longer steal the delete button's press.
private struct DeletePressOverlay: UIViewRepresentable {
    let onBegan: () -> Void
    let onEnded: () -> Void

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let gr = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pressed(_:)))
        gr.minimumPressDuration = 0
        gr.cancelsTouchesInView = true
        v.addGestureRecognizer(gr)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onBegan = onBegan
        context.coordinator.onEnded = onEnded
    }

    func makeCoordinator() -> Coordinator { Coordinator(onBegan: onBegan, onEnded: onEnded) }

    final class Coordinator: NSObject {
        var onBegan: () -> Void
        var onEnded: () -> Void
        init(onBegan: @escaping () -> Void, onEnded: @escaping () -> Void) {
            self.onBegan = onBegan; self.onEnded = onEnded
        }
        @objc func pressed(_ gr: UILongPressGestureRecognizer) {
            switch gr.state {
            case .began:  onBegan()
            case .ended, .cancelled, .failed: onEnded()
            default: break
            }
        }
    }
}

// MARK: - Mini waveform (dark bars, sits inside the white mic button)

// Measures the transcript's intrinsic content height so the panel can grow
// with content and then cap-and-scroll.
private struct TranscriptContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Observes the level stream on its own, so a level update re-renders only the
/// bars, not `InlineVoiceInputView` or the chat screen around it.
private struct LiveInlineMiniWaveform: View {
    @ObservedObject var source: VoiceWaveformLevels

    var body: some View {
        InlineMiniWaveform(levels: source.levels)
    }
}

private struct InlineMiniWaveform: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(levels.suffix(7).enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: 3, height: max(5, CGFloat(level) * 26))
                    .animation(.spring(response: 0.18, dampingFraction: 0.6), value: level)
            }
        }
    }
}

// MARK: - Transcript scroll-boundary tracking
//
// [T-voice-scroll-gesture-priority] Shared mechanism for Conflicts I + H.
//
// The panel's outer `.highPriorityGesture(DragGesture(minimumDistance: 18))` sits
// on the OUTERMOST container, so it outranks any inner ScrollView's pan and used
// to hijack every vertical drag > 18pt — the user could never actually scroll a
// long transcript in EITHER mode: dragging to read simply collapsed the panel
// (or exited editing).
//
// The fix needs one reliable signal — "can this transcript still scroll in the
// direction the finger is moving?" — consulted by the panel gesture before it
// acts. SwiftUI's ScrollView exposes no offset on our deployment target (the app
// ships iOS 16.0, so iOS 17/18 ScrollPosition APIs are out), so we read it from
// UIKit: a zero-size probe planted inside the ScrollView walks up to the real
// UIScrollView backing it and observes contentOffset/contentSize/bounds.
//
// This deliberately does NOT rewrite the transcript editor as a
// UIViewRepresentable (the spec floated that): the editing branch is a
// `TextField(axis: .vertical)` whose focus/keyboard lifecycle we have just
// stabilised across several fixes (T-voice-panel-gap-after-edit). Swapping it for
// a custom UITextView would put all of that at risk for no added signal — the
// probe below yields the same contentOffset/contentSize facts without touching
// the editor.

/// Live scroll-boundary state for the transcript ScrollView, shared by the
/// panel's expand/collapse drag and the exit-edit drag.
@MainActor
final class TranscriptScrollState: ObservableObject {
    /// True when the content is taller than the viewport — i.e. there is anything
    /// to scroll at all. When false the panel gesture behaves exactly as it did
    /// before this change (immediate threshold, nothing to absorb).
    @Published var isScrollable = false
    /// True when the content is scrolled to (or past, via rubber-band) the top.
    @Published var atTop = true
    /// True when the content is scrolled to (or past) the bottom.
    @Published var atBottom = true

    /// [FIX-261025-25] Bumped each time a drag on the transcript is pulled
    /// down past its top by `pullToCollapse` or more; the panel collapses.
    @Published private(set) var pullDownCount = 0
    /// Finger travel past the top that counts as a pull, not a bounce.
    nonisolated static let pullToCollapse: CGFloat = 60

    func pulledDownAtTop() { pullDownCount += 1 }

    func update(isScrollable: Bool, atTop: Bool, atBottom: Bool) {
        if self.isScrollable != isScrollable { self.isScrollable = isScrollable }
        if self.atTop != atTop { self.atTop = atTop }
        if self.atBottom != atBottom { self.atBottom = atBottom }
    }
}

/// [FIX-261027-04] The voice panel's clip: its own bounds while the
/// transcript is edited, nothing (a rect far beyond them) otherwise. One
/// shape either way, so turning it on and off keeps the panel's identity.
private struct PanelEditClip: Shape {
    var active: Bool

    func path(in rect: CGRect) -> Path {
        Path(active ? rect : rect.insetBy(dx: -10_000, dy: -10_000))
    }
}

/// [FIX-261027-04] The transcript editor: a UITextView that fills the band
/// and scrolls in it, with the caret kept in view.
///
/// - Starts with the caret after the last character, scrolled into view.
/// - Scrolls the selection into view whenever it changes, and whenever the
///   view's height changes (the keyboard coming up shrinks the band).
/// - Reports its content height, for the band to follow the text.
/// - `isFocused` true focuses it; the view reports every begin and end of
///   editing back into it. Only a change of the binding moves the
///   responder, so a tap that starts editing before the binding catches up
///   is not undone.
private struct TranscriptEditor: UIViewRepresentable {
    let text: String
    let font: UIFont
    let inset: CGFloat
    @Binding var isFocused: Bool
    let onTextChange: (String) -> Void
    let onContentHeight: (CGFloat) -> Void

    func makeUIView(context: Context) -> EditorView {
        let view = EditorView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textColor = .label
        view.textAlignment = .center
        view.font = font
        view.adjustsFontForContentSizeCategory = false
        view.text = text
        view.isScrollEnabled = true
        view.textContainerInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.onLayout = { [weak coordinator = context.coordinator] view in coordinator?.didLayout(view) }
        view.wantsFocus = isFocused
        context.coordinator.requestedFocus = isFocused
        return view
    }

    func updateUIView(_ view: EditorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if view.font != font {
            view.font = font
            coordinator.reportHeight(of: view)
        }
        // A change from outside (a paste from the panel's menu): take it,
        // caret at the end. Not while the keyboard is composing.
        if view.text != text, view.markedTextRange == nil {
            view.text = text
            coordinator.placeCaretAtEnd(of: view)
        }
        view.wantsFocus = isFocused
        guard coordinator.requestedFocus != isFocused else { return }
        coordinator.requestedFocus = isFocused
        if isFocused {
            if view.window != nil, !view.isFirstResponder { view.becomeFirstResponder() }
        } else if view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    static func dismantleUIView(_ view: EditorView, coordinator: Coordinator) {
        view.onLayout = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class EditorView: UITextView {
        var wantsFocus = false
        var onLayout: ((EditorView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard wantsFocus, window != nil else { return }
            // Next turn: the view is in the window, but SwiftUI is still
            // placing it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus, self.window != nil, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?(self)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: TranscriptEditor
        /// The binding's value the responder was last moved for.
        var requestedFocus = false
        private var placedInitialCaret = false
        private var lastHeight: CGFloat = 0
        private var lastContentHeight: CGFloat = 0

        init(parent: TranscriptEditor) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !placedInitialCaret {
                placedInitialCaret = true
                placeCaretAtEnd(of: textView)
            }
            setFocused(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            setFocused(false)
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.onTextChange(textView.text)
            reportHeight(of: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            textView.scrollRangeToVisible(textView.selectedRange)
        }

        func didLayout(_ view: UITextView) {
            reportHeight(of: view)
            guard abs(view.bounds.height - lastHeight) > 0.5 else { return }
            lastHeight = view.bounds.height
            if view.isFirstResponder { view.scrollRangeToVisible(view.selectedRange) }
        }

        func placeCaretAtEnd(of view: UITextView) {
            view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
            view.scrollRangeToVisible(view.selectedRange)
        }

        /// The text's height with its insets, reported on the next turn (it
        /// changes during layout and typing, when SwiftUI state must not).
        func reportHeight(of view: UITextView) {
            guard view.bounds.width > 0 else { return }
            let height = ceil(view.contentSize.height)
            guard abs(height - lastContentHeight) > 0.5 else { return }
            lastContentHeight = height
            DispatchQueue.main.async { [weak self] in self?.parent.onContentHeight(height) }
        }

        /// Mirror the responder into the binding, on the next turn: the
        /// delegate is called while SwiftUI may be updating the view.
        private func setFocused(_ focused: Bool) {
            requestedFocus = focused
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isFocused != focused else { return }
                self.parent.isFocused = focused
            }
        }
    }
}

/// Zero-size probe placed INSIDE a SwiftUI ScrollView. Walks up the UIKit view
/// tree to the UIScrollView that backs it and keeps `state` in sync with its
/// scroll position. Purely an observer — it installs no gesture recognizer and
/// never alters hit-testing, so it cannot disturb the scroll it is measuring.
private struct TranscriptScrollProbe: UIViewRepresentable {
    @ObservedObject var state: TranscriptScrollState

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        context.coordinator.attach(to: v)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.state = state
        // Re-resolve on every update: the transcript grows/shrinks as text
        // arrives, and the editing/non-editing branch swap rebuilds the tree.
        context.coordinator.attach(to: uiView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    final class Coordinator: NSObject {
        var state: TranscriptScrollState
        private weak var scrollView: UIScrollView?
        private var observations: [NSKeyValueObservation] = []

        init(state: TranscriptScrollState) {
            self.state = state
        }

        func attach(to view: UIView) {
            // Defer one runloop turn: at makeUIView time the probe is not yet in
            // the window, so the UIScrollView ancestor does not exist to find.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                guard let sv = Self.enclosingScrollView(of: view) else { return }
                guard sv !== self.scrollView else {
                    self.publish(from: sv)   // same scroll view, refresh metrics
                    return
                }
                self.detach()
                self.scrollView = sv
                // [FIX-261025-25] Watch the scroll view's own pan for a pull
                // past the top. An added target observes only; it does not
                // change how the pan recognizes or what it scrolls.
                sv.panGestureRecognizer.addTarget(self, action: #selector(Coordinator.pan(_:)))
                // Observe the three properties that define the boundary state.
                // KVO (not a delegate) so we never take over UIScrollView's
                // delegate, which SwiftUI itself owns.
                let keyPaths: [KeyPath<UIScrollView, CGPoint>] = [\.contentOffset]
                for kp in keyPaths {
                    self.observations.append(sv.observe(kp, options: [.new, .initial]) { [weak self] sv, _ in
                        MainActor.assumeIsolated { self?.publish(from: sv) }
                    })
                }
                self.observations.append(sv.observe(\.contentSize, options: [.new, .initial]) { [weak self] sv, _ in
                    MainActor.assumeIsolated { self?.publish(from: sv) }
                })
                self.observations.append(sv.observe(\.bounds, options: [.new, .initial]) { [weak self] sv, _ in
                    MainActor.assumeIsolated { self?.publish(from: sv) }
                })
                self.publish(from: sv)
            }
        }

        func detach() {
            observations.forEach { $0.invalidate() }
            observations.removeAll()
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(Coordinator.pan(_:)))
            scrollView = nil
            pullAnchor = nil
        }

        /// [FIX-261025-25] Finger translation at the moment this drag found
        /// the content at its top, or nil while it is not there.
        private var pullAnchor: CGFloat?

        /// [FIX-261025-25] Only what the finger travels down AFTER the
        /// content reached its top counts toward a collapse - a drag that
        /// scrolls back up through the text and keeps going hands over at
        /// the boundary, and the scroll it did first is not counted.
        @objc func pan(_ pan: UIPanGestureRecognizer) {
            guard let sv = scrollView else { return }
            let ty = pan.translation(in: sv).y
            switch pan.state {
            case .began, .changed:
                let atTop = sv.contentOffset.y <= -sv.adjustedContentInset.top + 1
                if !atTop {
                    pullAnchor = nil
                } else if pullAnchor == nil {
                    pullAnchor = ty
                }
            case .ended:
                if let anchor = pullAnchor, ty - anchor >= TranscriptScrollState.pullToCollapse {
                    MainActor.assumeIsolated { state.pulledDownAtTop() }
                }
                pullAnchor = nil
            default:
                pullAnchor = nil
            }
        }

        @MainActor
        private func publish(from sv: UIScrollView) {
            // Viewport height net of insets is the true visible extent.
            let viewport = sv.bounds.height - sv.adjustedContentInset.top - sv.adjustedContentInset.bottom
            let content = sv.contentSize.height
            // 1pt of slack absorbs sub-point layout rounding, which would
            // otherwise leave a fully-scrolled view reporting "not at bottom"
            // and permanently swallow the hand-off drag.
            let scrollable = content > viewport + 1
            let minY = -sv.adjustedContentInset.top
            let maxY = max(minY, content - viewport + minY)
            let y = sv.contentOffset.y
            state.update(
                isScrollable: scrollable,
                // `<=` / `>=` so a rubber-band overscroll still counts as "at the
                // boundary" — otherwise a bounce would re-swallow the hand-off.
                atTop: !scrollable || y <= minY + 1,
                atBottom: !scrollable || y >= maxY - 1
            )
        }

        private static func enclosingScrollView(of view: UIView) -> UIScrollView? {
            var v: UIView? = view.superview
            while let cur = v {
                if let sv = cur as? UIScrollView { return sv }
                v = cur.superview
            }
            return nil
        }
    }
}

/// [T-voice-scroll-gesture-priority] Attaches the panel's collapse/expand/
/// exit-edit drag at a priority that depends on the transcript's scroll state.
///
/// SwiftUI cannot change a gesture's priority in place, so the two cases are
/// distinct modifiers applied by a branch:
///   • `absorbedByScroll` — the transcript still has scrolling to do in this
///     region, so attach with `.gesture` (DEFAULT priority). The inner
///     ScrollView's pan outranks it and the content scrolls normally; the panel
///     stays put.
///   • otherwise — attach with `.highPriorityGesture`, the original behaviour, so
///     the panel reliably claims the drag (necessary because a bouncing
///     ScrollView holds onto the touch even at its boundary, and a default-
///     priority parent would never fire).
///
/// The branch changes the gesture's identity, so SwiftUI tears the old recognizer
/// down and installs the new one.
///
/// [T-voice-edit-gesture-exclusive] EDIT MODE INSTALLS NO PANEL GESTURE AT ALL.
/// When `isEditing` is true this modifier attaches nothing, so the transcript
/// TextField's own native gestures (caret placement, selection, internal scroll)
/// are the ONLY thing recognizing touches — there is no panel drag to arbitrate
/// with, race, or suppress. This replaces the earlier approach of keeping the
/// drag installed and rejecting its synthetic/mid-touch callbacks
/// (`panelDragInFlight`): the user asked for true mutual exclusion in edit mode,
/// not a per-trigger patch. Removing the recognizer is exclusion at the source —
/// the edit-entry double-tap can no longer flip the gesture's identity mid-touch
/// (the recognizer isn't there), and no in-edit drag can reach the panel.
///
/// Exit-edit is NOT lost: it moves to the transcript editor's own swipe-down
/// (see the editing branch in transcriptArea), which is a gesture ON the text
/// area, consistent with "only the text box's gestures respond while editing."
private struct PanelDragGestureModifier: ViewModifier {
    let isEditing: Bool
    let absorbedByScroll: Bool
    let onDragChanged: () -> Void
    let onDragEnded: (DragGesture.Value) -> Void

    private var drag: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { _ in onDragChanged() }
            .onEnded(onDragEnded)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEditing {
            // Mutual exclusion: no panel-level gesture competes with the editor.
            content
        } else if absorbedByScroll {
            content.gesture(drag)
        } else {
            content.highPriorityGesture(drag)
        }
    }
}

// BEGIN TranscribingRingGeometry
/// [T-voice-ring-inside] Where the blue "transcribing" arc sits on the white
/// mic disc: on the inside, flush with the rim. `.stroke` centres its line on
/// the path, so the path is the disc minus the line width; the line's outer
/// edge then coincides with the rim, round caps included (a cap only extends
/// along the path, never outward).
///
/// History: in the very first version the path WAS the rim, so half the line
/// hung outside the button (an outer ring); 836201306 / d8e937e0e then left a
/// 3pt / 5pt white gap, which is not what was asked - the arc belongs flush
/// against the inside of the edge (08a40ddc9). [T-voice-ring-soft] The ends
/// looked hard at 2.5pt: the line is 3pt (rounder caps). [T-voice-ring-ends]
/// The arc is solid colour; only a short stretch at each end fades a little
/// (ec549d0c3 faded the whole arc from tail to head, which was too much).
enum TranscribingRingGeometry {
    static let line: CGFloat = 3
    /// A quarter point, not 0: at 3pt the line's antialiased outer fringe
    /// crossed the rim by up to 0.17pt (0.5px @3x) at some angles in the
    /// rendered test. 0.25pt keeps every blue pixel on the disc and still
    /// reads as flush.
    static let gap: CGFloat = 0.25
    /// Arc length; one turn takes 0.9s (the caller's rotation).
    static let sweepDegrees: Double = 75
    /// Share of the arc, at EACH end, over which the colour fades out
    /// (0.1 of 75 degrees = 7.5 degrees); the rest is solid.
    static let endFadeFraction: Double = 0.1
    /// Opacity at the very tips of both ends.
    static let endOpacity: Double = 0.35

    /// Opacity at `fraction` (0 = tail tip, 1 = head tip) along the arc:
    /// `endOpacity` at the tips, eased (smoothstep) up to 1 over
    /// `endFadeFraction`, 1 in between. Symmetric.
    static func opacity(atFraction fraction: Double) -> Double {
        let fromEnd = min(max(fraction, 0), max(1 - fraction, 0))
        guard fromEnd < endFadeFraction else { return 1 }
        let t = fromEnd / endFadeFraction
        return endOpacity + (1 - endOpacity) * t * t * (3 - 2 * t)
    }

    /// Fractions where the gradient gets a stop: each fade sampled finely
    /// enough that the eased curve shows no kinks, plus its two ends.
    static let stopFractions: [Double] = {
        let steps = 6
        let fade = (0...steps).map { endFadeFraction * Double($0) / Double(steps) }
        return fade + fade.reversed().map { 1 - $0 }
    }()

    static func pathDiameter(disc: CGFloat) -> CGFloat {
        disc - 2 * gap - line
    }

    /// Distance from the disc's rim to the line's outer edge.
    static func clearance(disc: CGFloat) -> CGFloat {
        disc / 2 - (pathDiameter(disc: disc) / 2 + line / 2)
    }
}

/// [T-voice-ring-soft] The arc itself, unrotated; the caller spins it.
///
/// The trimmed circle runs clockwise from 0 degrees (3 o'clock) to
/// `sweepDegrees`. The AngularGradient spans exactly the arc in the shape's
/// own coordinates, so it turns with the arc: no seam, no jump. The round
/// caps reach a little past both ends; SwiftUI fills the angles outside a
/// partial angular gradient with its end colours, so both caps keep the
/// `endOpacity` of their tips.
struct TranscribingRingArc: View {
    let color: Color
    let disc: CGFloat

    var body: some View {
        let d = TranscribingRingGeometry.pathDiameter(disc: disc)
        Circle()
            .trim(from: 0, to: TranscribingRingGeometry.sweepDegrees / 360)
            .stroke(
                AngularGradient(
                    stops: TranscribingRingGeometry.stopFractions.map {
                        .init(color: color.opacity(TranscribingRingGeometry.opacity(atFraction: $0)), location: $0)
                    },
                    center: .center,
                    startAngle: .degrees(0),
                    endAngle: .degrees(TranscribingRingGeometry.sweepDegrees)),
                style: StrokeStyle(lineWidth: TranscribingRingGeometry.line, lineCap: .round))
            .frame(width: d, height: d)
    }
}
// END TranscribingRingGeometry
