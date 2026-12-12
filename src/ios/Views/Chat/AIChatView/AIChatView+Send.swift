//
//  AIChatView+Send.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, sending: whether the composer can send or enqueue, waiting for
//  voice recognition to finish before sending, and performEnqueue /
//  performSend.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private let minisLogger = AppLogger(category: "MinisURL")

extension AIChatView {
    var canSend: Bool {
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = vm.isReady
        // [T-ios-photo-pick-placeholder] Block sending while any picked photo is
        // still loading. Only count `.ready` attachments as sendable content, so
        // a composer holding ONLY failed/loading chips (and no text) can't send.
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        return ready && !vm.hasLoadingAttachments && (hasText || hasReadyAttachment || voiceOwesText)
    }

    var canEnqueue: Bool {
        vm.isProcessing && (!vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || voiceOwesText)
    }

    /// [T-voice-send-waits-for-asr] Voice mode has captured speech that is not
    /// text yet. Send must be tappable then — tapping it is how the user says
    /// "I'm done" — even though the composer may still be empty.
    private var voiceOwesText: Bool {
        voiceInputActive && (voiceVM.hasUntranscribedAudio || voiceVM.isFinishingForSend)
    }

    /// [T-voice-send-lock] Send was tapped and the message is on its way, but
    /// not out yet: the mic is being stopped and recognition has to finish
    /// first. The send button shows this as busy and takes no taps - and only
    /// for this: every way the wait can end (sent, failed, timed out,
    /// cancelled, text edited, recording restarted, voice mode or the chat
    /// left) clears `isFinishingForSend` in one place, VoiceInputViewModel's
    /// `concludeFinishForSend`.
    var isWaitingToSendVoice: Bool {
        voiceInputActive && voiceVM.isFinishingForSend
    }

    /// [T-voice-send-waits-for-asr] If voice input still owes text, stop the
    /// mic, let every captured sample finish recognition, then come back
    /// through `submitAfterVoice` to send (or queue). Returns true when the
    /// send was deferred and the caller must stop.
    ///
    /// The completion captures only the action channel, never this view (see
    /// ComposerActionChannel for why that matters).
    private func deferSendUntilVoiceFinished() -> Bool {
        guard voiceInputActive,
              voiceVM.hasUntranscribedAudio || voiceVM.isFinishingForSend else { return false }
        voiceVM.finishCaptureForSend { [composerActions] ok in
            if ok { composerActions.send(.submitAfterVoice) }
        }
        return true
    }

    /// [T-voice-send-waits-for-asr] Second half of a deferred voice send. The
    /// transcript reaches `inputText` through a SwiftUI onChange, i.e. on a
    /// later render, so copy the final transcript over explicitly before
    /// deciding what to do; then send or queue exactly as the tap would have.
    ///
    /// [T-voice-send-lock] This runs once per wait (VoiceSendGate), and what it
    /// starts must not wait again: `afterVoice` skips the deferral, so a
    /// capture that would not stop, or audio that arrived in the meantime,
    /// cannot turn one tap into a second wait and a second send. Whether there
    /// is anything to send is decided by what the composer holds NOW, not by
    /// "voice still owes text" - recognition can come back empty.
    func submitAfterVoice() {
        guard voiceInputActive else {
            minisLogger.info("[voice-send] recognition finished after voice mode was left — not sending")
            return
        }
        let transcript = voiceVM.transcript
        if !transcript.isEmpty, vm.inputText != transcript {
            vm.inputText = transcript
        }
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        if vm.isProcessing && hasText {
            performEnqueue(afterVoice: true)
        } else if vm.isReady && !vm.hasLoadingAttachments && (hasText || hasReadyAttachment) {
            performSend(afterVoice: true)
        } else {
            minisLogger.info("[voice-send] nothing to send after recognition finished (text=\(hasText) attachment=\(hasReadyAttachment) ready=\(vm.isReady))")
        }
    }

    /// Whether the composer actually holds something worth moving to another
    /// session — non-blank text or at least one attachment. Gates the
    /// "Move to…" pill so it never appears over an empty composer.
    var hasMovableShareContent: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.attachments.isEmpty
    }


    /// `afterVoice`: the call that follows a finished voice wait (see
    /// `submitAfterVoice`) - it must not start another one.
    func performEnqueue(afterVoice: Bool = false) {
        if !afterVoice, deferSendUntilVoiceFinished() { return }
        // [FEAT-261027-13] Queuing clears the composer, so the button turns
        // into Stop for the running turn: a second tap must not stop it.
        vm.stopTapLockedUntil = StopTapGuard.lockedUntil(sentAt: Date())
        // Dismiss the software keyboard on enqueue. With a hardware keyboard,
        // keep focus so the user can continue typing the next candidate.
        // [T-send-keyboard-stale-hardware] Decided by what is on screen and
        // by hardware keys seen: see ComposerKeyboardRules.
        if SoftKeyboardTracker.shared.shouldDismissAfterSend(caller: "enqueue") {
            releaseKeyboardRoomForSend()
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        vm.forceScrollToBottom.send()
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        vm.enqueuePrompt()
        // [inline-voice] Enqueue consumed the text — clear the voice transcript
        // too, otherwise it lingers in the panel (the "residual after swipe-send"
        // bug). performSend already does this; the enqueue path (taken while the
        // agent is processing) was missing it.
        if voiceInputActive {
            voiceVM.clearAndRearm()
        }
    }

    /// [FIX-261027-32] A send that puts the keyboard away in the vertical bar
    /// stops avoiding the keyboard now, animated with the composer's 22 pt
    /// drop: composer and list come down together, instead of the list
    /// showing rows in the keyboard's old place while the composer waits for
    /// the system's late "keyboard hidden" and then drops in one frame. See
    /// `ComposerKeyboardRules.releaseKeyboardRoomOnSend`. Ends when the
    /// composer is focused again (`.onChange(of: inputFocused)`) or after
    /// `sendReleaseTimeout`.
    func releaseKeyboardRoomForSend() {
        guard ComposerKeyboardRules.releaseKeyboardRoomOnSend(
            usesVerticalBar: chatUsesVerticalBar, dismissesKeyboard: true) else { return }
        sendKeyboardReleaseToken &+= 1
        let token = sendKeyboardReleaseToken
        withAnimation(.easeInOut(duration: ComposerKeyboardRules.sendSettleDuration)) {
            sendReleasedKeyboardRoom = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + ComposerKeyboardRules.sendReleaseTimeout) {
            guard sendKeyboardReleaseToken == token,
                  ComposerKeyboardRules.endKeyboardRoomRelease(
                    inputFocused: inputFocused, elapsed: ComposerKeyboardRules.sendReleaseTimeout) else { return }
            sendReleasedKeyboardRoom = false
        }
    }

    /// Dismiss keyboard (commit dictation/marked text) before sending.
    func performSend(afterVoice: Bool = false) {
        if !afterVoice, deferSendUntilVoiceFinished() { return }
        // Intercept slash commands — execute instead of sending to LLM
        if vm.tryExecuteInputAsSlashCommand() { return }
        // [FEAT-261027-13] Stamped first, in the tap's own run loop turn:
        // the hitch that follows delays the button's change to Stop, not this.
        // A voice send gets here when recognition is done and the message
        // really goes out (the button was a spinner until then).
        vm.stopTapLockedUntil = StopTapGuard.lockedUntil(sentAt: Date())

        // [SendPerf] PERF-261020-03: step timings up to the bubble's first frame.
        SendPerf.begin(origin: "performSend")
        defer { SendPerf.endSync() }
        minisLogger.info("🔑DRAFT performSend vm=\(vm.vmInstanceId) vm.sessionId=\(vm.sessionId ?? "nil") draftId=\(draftId ?? "nil") inputText='\(String(vm.inputText.prefix(50)))' isProcessing=\(vm.isProcessing)")
        // Keep SwiftUI focus when a hardware keyboard is connected — dropping
        // it would force the user to tap the field again before typing the
        // next message. With only the software keyboard, clear focus and
        // dismiss it so the @FocusState binding stays in sync.
        // [T-send-keyboard-stale-hardware] "A hardware keyboard is connected"
        // used to be `GCKeyboard.coalesced != nil`. That stays non-nil after
        // iPhone Mirroring ends or a Bluetooth keyboard goes away, so the
        // software keyboard that was really on screen was never dismissed.
        // Now decided by what is on screen and by hardware keys the composer
        // received [FIX-261103-06]: see ComposerKeyboardRules.
        SendPerf.step("performSendEntry")
        let dismissKeyboard = SoftKeyboardTracker.shared.shouldDismissAfterSend(caller: "send")
        SendPerf.step("shouldDismissAfterSend", "dismiss=\(dismissKeyboard)")
        if dismissKeyboard {
            releaseKeyboardRoomForSend()
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            SendPerf.step("resignFirstResponder")
        }
        // User actively sending — force scroll-to-bottom so the response scrolls into view
        vm.forceScrollToBottom.send()
        SendPerf.step("forceScrollToBottom")
        // Stop recording and clear recognized text so it doesn't linger after send
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        hasInjectedShareContent = false
        SendPerf.step("stopSpeech")
        // Send FIRST while inputText still holds the recognized text. Clearing the
        // voice transcript here (clearAndRearm) mirrors "" into inputText via the
        // onChange binding, so doing it before send() left send() with empty text
        // → "send() GUARD FAILED" and nothing was sent. send() consumes and clears
        // inputText itself; we re-arm voice listening only AFTER it has run.
        vm.send()
        // Covers the tail of send() after beginBackgroundProcessing: creating
        // the turn's Task and returning.
        SendPerf.step("sendTail")
        // [inline-voice] Stay in voice mode after sending — clear the recognized
        // text and re-arm listening for the next utterance (close with ✕).
        if voiceInputActive {
            voiceVM.clearAndRearm()
            SendPerf.step("voiceRearm")
        }
    }
}

// MARK: - Software keyboard on screen? [T-send-keyboard-stale-hardware]

// BEGIN ComposerKeyboardRules
/// Whether sending should put the keyboard away, and whether a hardware
/// keyboard is really the one in use. Pure: the tracker below feeds it.
///
/// A hardware keyboard counts as in use once one of its keys has reached the
/// composer, until the software keyboard comes up again. Key presses
/// (`UIPress.key`) and hardware key commands only come from a real keyboard
/// (Bluetooth, Smart Connector, iPhone Mirroring); the software keyboard sends
/// neither.
///
/// [FIX-261103-06] This used to ask GameController (`GCKeyboard.coalesced`,
/// `.GCKeyboardDidConnect`). That kept GameController's keyboard event
/// handling running in the app, and on iPadOS 26.0.1 it crashed there
/// (`GCKeyboardInput _handleKeyboardEvent:` messaging a freed object, no app
/// frame). The app no longer links GameController at all. `GCKeyboard` also
/// stayed non-nil after iPhone Mirroring ended or a Bluetooth keyboard went
/// away, which is why the software keyboard on screen was already the
/// deciding witness (T-send-keyboard-stale-hardware).
enum ComposerKeyboardRules {
    /// The least keyboard height on screen that counts as the software
    /// keyboard. With a hardware keyboard iOS still reports a frame when a
    /// field takes focus - nothing, or only the shortcut bar (about 55-70 pt
    /// on iPad). The smallest real keyboard (iPhone landscape) is about
    /// 160 pt, a floating iPad keyboard about 250.
    static let minimumSoftwareKeyboardHeight: CGFloat = 120

    /// How much of `keyboardFrame` (screen coordinates) is on the screen.
    static func visibleHeight(keyboardFrame: CGRect, screenBounds: CGRect) -> CGFloat {
        let shown = keyboardFrame.intersection(screenBounds)
        return shown.isNull ? 0 : shown.height
    }

    static func isSoftwareKeyboard(visibleHeight: CGFloat) -> Bool {
        visibleHeight >= minimumSoftwareKeyboardHeight
    }

    /// A hardware keyboard is doing the typing: one of its keys reached the
    /// composer, and the software keyboard is not on screen now. The tracker
    /// forgets the key once the software keyboard comes up.
    static func hardwareKeyboardInUse(hardwareKeySeen: Bool, softwareKeyboardVisible: Bool) -> Bool {
        hardwareKeySeen && !softwareKeyboardVisible
    }

    /// After a send or an enqueue: put the keyboard away?
    ///  - the software keyboard is on screen: always, whatever keys came before;
    ///  - it is not, and a hardware keyboard is in use: no - the focus stays
    ///    so the next message can be typed at once;
    ///  - otherwise: yes, as before (clearing focus keeps @FocusState and
    ///    UIKit in step, and nothing visible changes).
    static func dismissAfterSend(softwareKeyboardVisible: Bool, hardwareInUse: Bool) -> Bool {
        softwareKeyboardVisible || !hardwareInUse
    }

    /// [FIX-261027-32] How long the composer and the message list take to
    /// come down when a send puts the keyboard away in the vertical bar: the
    /// curve and length of the composer's own vertical-bar drop
    /// (`verticalBarComposerOffset`), so both moves are one.
    static let sendSettleDuration: Double = 0.2

    /// [FIX-261027-32] The longest the page goes on ignoring the keyboard
    /// after such a send. The system's "keyboard hidden" for a third-party
    /// keyboard came about 0.2 s after it left the screen (user video, 120 fps);
    /// this only has to outlast that.
    static let sendReleaseTimeout: Double = 1.0

    /// [FIX-261027-32] Give the keyboard's room back at the moment of the send,
    /// instead of when the system reports the keyboard gone? Only in the
    /// vertical bar (iPhone Duo), and only when the send puts the keyboard away.
    ///
    /// Composer and list are laid out by SwiftUI's keyboard avoidance, which
    /// follows the system's keyboard notifications. With a third-party
    /// keyboard (GBoard) those came about 0.2 s after the keyboard had left
    /// the screen, and without an animation: the list showed rows in the
    /// keyboard's old place first, then the composer dropped in one frame.
    /// The send itself is the earlier, certain signal.
    static func releaseKeyboardRoomOnSend(usesVerticalBar: Bool, dismissesKeyboard: Bool) -> Bool {
        usesVerticalBar && dismissesKeyboard
    }

    /// [FIX-261027-32] While the room is released: end it now? The composer
    /// taking focus again ends it at once (its keyboard must be avoided
    /// again), and so does the timeout. The system's "keyboard hidden" does
    /// not: it can arrive before SwiftUI drops the keyboard's inset, and
    /// ending then could lift the composer once more.
    static func endKeyboardRoomRelease(inputFocused: Bool, elapsed: Double) -> Bool {
        inputFocused || elapsed >= sendReleaseTimeout
    }

    /// [UI-261029-01] May the composer take focus - and raise the keyboard -
    /// now? Not by itself while the list is a drawer open over the chat
    /// (iPhone Duo's inner screen, portrait iPad): the keyboard covered half
    /// the drawer. That is every focus the page starts on its own - a new
    /// chat appearing, a reply ending (Auto-Focus Input After Reply), a share
    /// or a moved draft arriving. A focus the user asked for (a tap on the
    /// composer, the slash button, Edit, Add to Chat Input) always may. With
    /// the list side by side, in one column or hidden there is no drawer and
    /// nothing changes.
    static func shouldAutoFocus(listDrawerOpen: Bool, userInitiated: Bool) -> Bool {
        userInitiated || !listDrawerOpen
    }

    /// [UI-261029-01] The app leaving the foreground with the composer
    /// focused: let the focus go? Only over an open drawer. UIKit keeps the
    /// first responder through the background and brings its keyboard back on
    /// return, over the drawer; anywhere else the composer keeps its focus
    /// across app switches, as before.
    static func releasesFocusLeavingForeground(listDrawerOpen: Bool, composerFocused: Bool) -> Bool {
        listDrawerOpen && composerFocused
    }
}
// END ComposerKeyboardRules

/// Follows the keyboard's frame and the composer's hardware keys so the rules
/// above can be asked at any time. Started at launch (MinisApp.init): it has
/// to have seen the keyboard come up before the first send.
@MainActor
final class SoftKeyboardTracker {
    static let shared = SoftKeyboardTracker()

    /// The software keyboard is on screen now.
    private(set) var softwareKeyboardVisible = false
    /// A hardware key reached the composer since the software keyboard was
    /// last on screen.
    private(set) var hardwareKeySeen = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        let frameChanged: @Sendable (Notification) -> Void = { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            Task { @MainActor in SoftKeyboardTracker.shared.keyboardFrameChanged(to: end) }
        }
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main, using: frameChanged))
        }
        for name in [UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in SoftKeyboardTracker.shared.softwareKeyboardVisible = false }
            })
        }
    }

    /// Touch the tracker so it starts listening.
    func start() {}

    /// The composer got a key from a hardware keyboard (a press with a
    /// `UIPress.key`, or one of its hardware key commands).
    func noteHardwareKey() {
        guard !hardwareKeySeen else { return }
        hardwareKeySeen = true
        AppLogger(category: "ComposerKeyboard").info("[SendKeyboard] hardware key seen")
    }

    private func keyboardFrameChanged(to frame: CGRect) {
        let height = ComposerKeyboardRules.visibleHeight(keyboardFrame: frame, screenBounds: SceneMetrics.screenBounds)
        let software = ComposerKeyboardRules.isSoftwareKeyboard(visibleHeight: height)
        softwareKeyboardVisible = software
        // The software keyboard came up: whatever typed before, it is the
        // keyboard in use now.
        if software { hardwareKeySeen = false }
    }

    /// A hardware keyboard is doing the typing.
    var hardwareKeyboardInUse: Bool {
        ComposerKeyboardRules.hardwareKeyboardInUse(
            hardwareKeySeen: hardwareKeySeen, softwareKeyboardVisible: softwareKeyboardVisible)
    }

    func shouldDismissAfterSend(caller: String) -> Bool {
        let inUse = hardwareKeyboardInUse
        let dismiss = ComposerKeyboardRules.dismissAfterSend(
            softwareKeyboardVisible: softwareKeyboardVisible, hardwareInUse: inUse)
        // One line per send.
        AppLogger(category: "ComposerKeyboard").info(
            "[SendKeyboard] \(caller) dismiss=\(dismiss) softVisible=\(softwareKeyboardVisible) "
            + "hardwareKeySeen=\(hardwareKeySeen) hardwareInUse=\(inUse)")
        return dismiss
    }
}
