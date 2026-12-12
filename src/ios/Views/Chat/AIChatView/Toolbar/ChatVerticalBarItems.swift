//
//  ChatVerticalBarItems.swift
//  Minis
//
//  [UI-261025-03] The chat page's bottom group in iPhone Duo's vertical bar:
//  the two scroll jumps and read replies.
//

import SwiftUI

/// [UI-261025-03] What the vertical bar's bottom group shows. Equatable so
/// the host only rebuilds its toolbar when one of these changes - never per
/// streamed token (the same gate ChatToolbarHost relies on).
struct ChatVerticalBarKey: Equatable {
    var usesVerticalBar = false
    /// "Previous Message": off the bottom with an earlier turn to walk to.
    var showsScrollUp = false
    /// "Scroll to Bottom": off the bottom.
    var showsScrollDown = false
    /// [FEAT-261030-09] The chat, for "Questions Waiting" (the item itself
    /// follows the pending asks).
    var sessionId: String? = nil
}

/// [UI-261025-03] In iPhone Duo's vertical bar, the chat page's floating
/// scroll buttons and the composer's read-replies capsule become bar items of
/// the column's bottom group - the floating buttons covered the transcript
/// and the capsule is a custom view the system cannot place there. Top to
/// bottom: Previous Message, Scroll to Bottom, Read replies. The scroll items
/// come and go with the scroll position above the read-replies item, which
/// stays put at the bottom, and the top group (Back, Search, Share, "...")
/// never moves for them. Outside the vertical bar this view adds nothing, and
/// the floating buttons and the capsule are as they were.
///
/// Read replies is ReadRepliesBarItem: an icon with a title whose controls
/// - all of the floating capsule's - open in a popover. While the bar owns
/// the controls the capsule steps aside (SpeechCapsulePlacement.
/// barOwnsControls).
struct ChatVerticalBarItems: View, Equatable {
    let key: ChatVerticalBarKey
    let onScrollUp: () -> Void
    let onScrollDown: () -> Void
    /// Read replies on / off, through the chat's own switch.
    let onSetReadReplies: (Bool) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .toolbar {
                if key.usesVerticalBar {
                    // One group, no spacers, default placement; it outranks
                    // every other item, so the top group's "..." and the rest
                    // overflow before these.
                    ToolbarItemGroup(placement: .bottomBar) {
                        // [FEAT-261030-09] Above the scroll jumps, as the
                        // floating button is above the scroll buttons.
                        PendingAskBarItem(sessionId: key.sessionId)
                        if key.showsScrollUp {
                            Button(action: onScrollUp) {
                                Label("Previous Message", systemImage: "arrow.up.to.line")
                            }
                        }
                        if key.showsScrollDown {
                            Button(action: onScrollDown) {
                                Label("Scroll to Bottom", systemImage: "chevron.down")
                            }
                        }
                        ReadRepliesBarItem(onSetEnabled: onSetReadReplies)
                    }
                    .minisVisibilityPriority(.highest)
                }
            }
    }

    /// "1×", "1.25×" - as the floating capsule's speed chip.
    static func speedLabel(_ speed: Float) -> String {
        let text = speed == speed.rounded() ? String(Int(speed)) : String(format: "%g", speed)
        return text + "×"
    }
}

/// [UI-261025-05] Read replies as an item of iPhone Duo's vertical bar,
/// shared by the chat page's bottom group (ChatVerticalBarItems) and the home
/// list's: the floating capsule (SpeechPlayerControl) is a custom draggable
/// view the system cannot put in its bar. An icon with a title; a tap opens
/// ReadRepliesControlPanel in a popover (which the system keeps clear of the
/// fold), as a tap on the compact capsule opens its controls. The icon shows
/// what the capsule's speaker does: muted or not, and red for a moment when
/// synthesis fails. The capsule's speed badge does not fit a bar item; the
/// speed is the panel's first row.
struct ReadRepliesBarItem: View {
    /// Read replies on / off. The chat page passes its own switch (the
    /// composer toggle's writes); elsewhere the global state.
    var onSetEnabled: ((Bool) -> Void)?

    @ObservedObject private var state = VoiceOutputState.shared
    @ObservedObject private var player = VoiceOutputPlayer.shared
    @State private var showsPanel = false
    @State private var failureFlash = false

    var body: some View {
        Button {
            showsPanel = true
        } label: {
            Label {
                // [UI-261025-07] The capsule badges its speaker with the speed
                // above 1x; a bar item takes no badge, so the speed follows
                // the title (the bar's large-content view, overflow menu).
                if state.speechSpeed > 1.0 {
                    Text("Read replies") + Text(verbatim: " · " + ChatVerticalBarItems.speedLabel(state.speechSpeed))
                } else {
                    Text("Read replies")
                }
            } icon: {
                Image(systemName: state.isMuted || !state.isEnabled ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(failureFlash ? Color.red : Color.primary)
            }
        }
        .accessibilityValue(Text(verbatim: ChatVerticalBarItems.speedLabel(state.speechSpeed)))
        .popover(isPresented: $showsPanel) {
            ReadRepliesControlPanel(onSetEnabled: onSetEnabled)
                .modifier(CompactPopoverAdaptation())
        }
        // As the capsule's speaker: red for 3 s after a synthesis failure.
        .onChange(of: player.synthFailureTick) { _ in
            failureFlash = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { failureFlash = false }
        }
    }
}

/// [UI-261025-05] Everything the floating capsule (SpeechPlayerControl) does,
/// as a panel: read replies on / off (the capsule's close), the TTS model
/// (the model chip; the same picker sheet), pause / resume and stop while
/// reading, the speed (the chip's steps), mute and the read-aloud volume
/// (the volume row, 0 - 200%). A synthesizing spinner stands for the
/// capsule's loading ring. Each control calls the same VoiceOutputState /
/// VoiceOutputPreferences API as the capsule.
struct ReadRepliesControlPanel: View {
    var onSetEnabled: ((Bool) -> Void)?

    @ObservedObject private var state = VoiceOutputState.shared
    @ObservedObject private var player = VoiceOutputPlayer.shared
    @State private var showsModelPicker = false
    @State private var modelLabel = ""

    private var reading: Bool {
        state.isReadingAloud || state.speechPaused || player.isPlaying
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { state.isEnabled }, set: setEnabled)) {
                HStack(spacing: 8) {
                    Text("Read replies").font(.headline)
                    if player.isSynthesizing && !state.isMuted {
                        ProgressView().controlSize(.small)
                    }
                }
            }

            Button {
                showsModelPicker = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "waveform").foregroundStyle(.secondary)
                    Text(modelLabel.isEmpty ? "Voice" : modelLabel)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Voice"))
            .accessibilityValue(Text(verbatim: modelLabel))

            if reading {
                HStack(spacing: 12) {
                    Button {
                        state.togglePause()
                    } label: {
                        state.speechPaused ? Label("Resume", systemImage: "play.fill")
                                           : Label("Pause", systemImage: "pause.fill")
                    }
                    Button(role: .destructive) {
                        state.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                }
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Speed").font(.subheadline).foregroundStyle(.secondary)
                Picker(selection: Binding(get: { state.speechSpeed }, set: setSpeed)) {
                    ForEach(VoiceOutputPreferences.speedSteps, id: \.self) { step in
                        Text(verbatim: ChatVerticalBarItems.speedLabel(step)).tag(step)
                    }
                } label: {
                    Text("Speed")
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 8) {
                Button {
                    state.isMuted.toggle()
                } label: {
                    Image(systemName: state.isMuted || state.readAloudVolume <= 0 ? "speaker.slash.fill" : "speaker.wave.1.fill")
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(state.isMuted ? "Unmute" : "Mute"))
                Slider(value: Binding(
                    get: { Double(state.readAloudVolume) },
                    set: { state.readAloudVolume = Float($0) }
                ), in: 0...Double(ReadAloudVolume.maxValue), step: 0.05)
                .accessibilityLabel(Text("Read-aloud volume"))
                .accessibilityValue(Text(verbatim: "\(ReadAloudVolume.percent(state.readAloudVolume))%"))
                Text(verbatim: "\(ReadAloudVolume.percent(state.readAloudVolume))%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    // Above 100% the speech is amplified.
                    .foregroundStyle(state.readAloudVolume > 1 ? Color.accentColor : Color.secondary)
                    .frame(width: 44, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .padding(16)
        .frame(width: 300)
        .onAppear(perform: refreshModelLabel)
        .onChange(of: player.activeModelLabel) { _ in refreshModelLabel() }
        .sheet(isPresented: $showsModelPicker, onDismiss: refreshModelLabel) {
            NavigationStack {
                UnifiedModelPicker(config: .voiceOutput())
            }
        }
    }

    private func setEnabled(_ on: Bool) {
        if let onSetEnabled { onSetEnabled(on); return }
        if on {
            state.isMuted = false
            state.isEnabled = true
        } else {
            // The capsule's close (x).
            state.disable()
        }
    }

    /// The state only steps through its speeds (the capsule's chip); step to
    /// the one picked, at most one lap.
    private func setSpeed(_ target: Float) {
        for _ in VoiceOutputPreferences.speedSteps where state.speechSpeed != target {
            state.nextSpeed()
        }
    }

    /// As the capsule's model chip: the model synthesizing now (after a
    /// fail-over), else the configured one.
    private func refreshModelLabel() {
        modelLabel = player.activeModelLabel ?? VoiceProviderResolver.outputModelLabel()
    }
}

/// [UI-261025-05] Keeps a popover a popover on iPhone (iOS 16.4+); before
/// that the system shows it as a sheet, which holds the same panel.
private struct CompactPopoverAdaptation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}
