//
//  AIChatView+MessagesArea.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, message area: the message list container with its top inset,
//  scroll-to-top / bottom buttons, the floating tool preview, and the content
//  width cap for regular size classes.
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

extension AIChatView {
    // MARK: - Messages

    /// [T-scheduled-banner] On iOS 26 the content runs behind the navigation
    /// bar and the top banners, so the list adds their height to its top
    /// inset; earlier iOS lays the list out below both.
    static func listTopInset(forTopBanners height: CGFloat) -> CGFloat {
        if #available(iOS 26, *) { return height }
        return 0
    }

    var messagesArea: some View {
        // [T-ios-crash-objectdestroy-sendbutton-uaf] The list stores every
        // closure below. Written as `{ vm.retry() }` each one captured the
        // whole AIChatView (`vm` is a property of it), and iOS 16 crashed
        // destroying that stale copy (`destroy for CollectionViewMessageListV3`).
        // Now they capture one class reference each: `vm`, or the channel for
        // the four that need this view's state.
        let vm = vm
        return ZStack {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                onRetryMessage: { [vm] in vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { [vm] in vm.retry(); vm.forceScrollToBottom.send() },
                // [T-ios-assistant-header-open-soul] Routed through the same
                // handler every `minis://` link in the transcript uses, so the
                // identity row and an agent-authored
                // `[Soul](minis://settings/soul)` link land identically —
                // no second navigation path to keep in sync.
                onOpenSoulSettings: { [composerActions] in _ = composerActions.send(.openSoulSettings) },
                onEdit: { [composerActions] msgId in _ = composerActions.send(.editMessage(msgId)) },
                onDeleteFrom: { [vm] in vm.deleteFromMessage($0) },
                onWithdraw: { [vm] in vm.withdrawQueuedMessage($0) },
                onResume: { [vm] in vm.resume(); vm.forceScrollToBottom.send() },
                onStop: { [vm] in vm.stopCurrentCommand() },
                onBrowserTakeover: { [vm] in vm.browserTakeoverActive = true },
                onTakeoverDone: { [vm] in vm.resumeFromBrowserTakeover() },
                onCompact: { [composerActions] msgId in _ = composerActions.send(.compactMessage(msgId)) },
                onRevertCompact: { [vm] in Task { await vm.revertCompact() } },
                onForceSync: { [vm] in
                    guard let sid = vm.sessionId else { return }
                    Task {
                        let count = await ChatStore.shared.forceSyncSession(sid)
                        if #available(iOS 17.0, *), count > 0 {
                            SyncCore.shared.scheduleSend(delay: 1)
                        }
                    }
                },
                onShareMessages: { [composerActions] messageId in _ = composerActions.send(.shareMessage(messageId)) },
                maxContentWidth: maxContentWidth ?? 0,
                floatingBarHeight: floatingBarHeight,
                inputBarHeight: inputBarHeight,
                // [FIX-261025-06] The composer's vertical-bar drop (0 when none).
                composerDrop: verticalBarComposerOffset,
                // [FEAT-261025-03] The trailing thumbnail, in the list's space.
                previewDock: toolPreviewDock?.shifted(byX: -messageListGlobalMinX),
                extraTopInset: Self.listTopInset(forTopBanners: topBannersHeight),
                composerLiveHeight: composerLiveHeight,
                // [PERF-261103-01] Rows are on screen: the loading dots go.
                // No fade: the rows are already drawn under the card, and a
                // 0.28 s fade left the dots over the text (vphone frames).
                onFirstFill: { sid in
                    guard listFilledSessionId != sid else { return }
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { listFilledSessionId = sid }
                },
                // [FIX-261104-14] The fill starts: a reopen may show its dots
                // if rows are still missing after the grace.
                onFirstFillDue: { sid in armReopenDots(sid) }
            )
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .global).minX
            } action: { minX in
                messageListGlobalMinX = minX
            }
            // Empty/loading overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty || vm.isLoadingSession {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/minis/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0 {
                EmptyChatDirectoryTimeline(onBrowse: { showFileBrowser = true })
                    .padding(.horizontal, 24)
            }
        }
        .overlay(alignment: .bottom) {
            // Open the overlay only when at least one button will actually
            // render — i.e. the gate is the OR of the two buttons' own
            // conditions. Otherwise an in-between state (e.g. far from top but
            // within one screen of the bottom, at rest) would mount an empty
            // VStack.
            // [UI-261025-03] In the vertical bar these are bar items instead.
            if !chatUsesVerticalBar && !vm.messages.isEmpty && !vm.isNearBottom {
                VStack(spacing: 10) {
                    // Up-button: walk back one user turn at a time. Visible when
                    // off the bottom AND there's still an earlier turn to jump to
                    // (isAtFirstTurn == false). Once the user has walked all the
                    // way up to the first turn, it hides — nothing further up.
                    if !vm.isAtFirstTurn {
                        Button {
                            vm.forceScrollToTop.send()
                        } label: {
                            // arrow.up.to.line: "jump to a top anchor" reads truer
                            // for the turn-walk / scroll-to-top action than a plain
                            // chevron, and distinguishes it from the down button's
                            // chevron.down. Available since iOS 16 (both our legacy
                            // and iOS 26 floors).
                            scrollFloatingButtonLabel("arrow.up.to.line")
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    // Scroll to bottom — ORIGINAL behavior: shown whenever not
                    // near the bottom (within the 20pt nearBottom threshold), so
                    // it appears as soon as you leave the bottom.
                    Button {
                        vm.forceScrollToBottom.send()
                    } label: {
                        scrollFloatingButtonLabel("chevron.down")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // [FEAT-261108-03 G6] The buttons' own frame for the floating
                // bubble (the capsule's "scrollButtons" below spans the width).
                .floatingBubbleObstacle("scrollButtons")
                .padding(.trailing, 4)
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.bottom, inputBarHeight + (hasFloatingPreview ? 80 : 12))
                .animation(.easeInOut(duration: 0.2), value: vm.isNearBottom)
                .animation(.easeInOut(duration: 0.2), value: vm.isAtFirstTurn)
                .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
                // The capsule must not cover these floating scroll-jump buttons.
                .capsuleProtectedFrame("scrollButtons")
            }
        }
        // [T-browser-download-ux-v2] Floating download button — same visual
        // family as the scroll buttons, stacked ABOVE their slot (the scroll
        // group can show up to two 36pt buttons + spacing, so offset by 92pt)
        // so the two never overlap regardless of scroll state. Hidden while
        // the session has no download records.
        .overlay(alignment: .bottom) {
            BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                showDownloadsPanel = true
            }
            // [FEAT-261108-03 G6] Its own frame for the floating bubble.
            .floatingBubbleObstacle("downloadButton")
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            // [FIX-261025-06] Follows the composer down in the vertical bar.
            .padding(.bottom, max(0, inputBarHeight - verticalBarComposerOffset) + (hasFloatingPreview ? 80 : 12) + 92)
            .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
            .capsuleProtectedFrame("downloadButton")
        }
    }

    /// Shared label style for the floating scroll buttons (up / down).
    /// Surface lives in `FloatingCircleButtonSurface` (glass on iOS 26+).
    private func scrollFloatingButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
            .frame(width: 36, height: 36)
            .modifier(FloatingCircleButtonSurface())
    }

    // MARK: - Floating Tool Preview

    @ViewBuilder
    var floatingToolPreview: some View {
        let allToolBlocks = vm.messages
            .filter { $0.role == .assistant && !$0.isCompactedHistory }
            .flatMap { $0.blocks.filter { $0.toolStatus != nil } }
        if !allToolBlocks.isEmpty {
            // [T-ios-crash-objectdestroy-composer-uaf] Capture `vm` itself, not
            // `self`: these closures are stored in FloatingToolBar, and a
            // captured AIChatView copy crashed in `destroy for FloatingToolBar`
            // (build 25, iOS 16.6).
            let vm = self.vm
            FloatingToolBar(toolBlocks: allToolBlocks, toolSnapshots: vm.toolSnapshots, browserPool: vm.browserTabPool, onBrowserTakeover: { [vm] in
                vm.browserTakeoverActive = true
            }, onTakeoverDone: { [vm] in
                vm.resumeFromBrowserTakeover()
            })
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, 12)
                // [T-ios-geometry-observer-crash] onGeometryChange replaces the
                // GeometryReader+onAppear+onChange scaffold: writing state from
                // onChange(of: geo.*) inside the geometry-observer path re-drives
                // layout and trips a precondition on the iOS 18 async renderer
                // (ViewGraphGeometryObservers.needsUpdate SIGTRAP). The action
                // also fires with the initial value, covering the old onAppear.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newH in
                    floatingBarHeight = newH
                }
                // [FEAT-261025-03] Where the thumbnail rests, when trailing.
                .onPreferenceChange(ToolPreviewDockKey.self) { dock in
                    toolPreviewDock = dock
                }
                .onDisappear {
                    floatingBarHeight = 0
                    toolPreviewDock = nil
                }
        }
    }

    /// Whether the floating tool preview is visible.
    private var hasAnyToolBlocks: Bool {
        vm.messages.contains(where: {
            $0.role == .assistant && !$0.isCompactedHistory && $0.blocks.contains { $0.toolStatus != nil }
        })
    }

    // MARK: - Floating Speech Button

    /// Floating read-replies player control (compact ↔ expanded capsule), shown
    /// only when read-replies is enabled.
    @ViewBuilder
    // The read-replies speech capsule is now a SINGLE app-root instance (mounted
    // in MinisApp beside AudioPiPCapsule) so it persists across chat → home. No
    // per-session copy is rendered here anymore.
    var floatingSpeechButton: some View { EmptyView() }

    /// Height the floating scroll-jump button stack occupies right now (0 when
    /// hidden), used to lift the speech control so the two never overlap. Mirrors
    /// the visibility conditions of the jump-button overlay above.
    private var scrollJumpButtonsHeight: CGFloat {
        guard !vm.messages.isEmpty else { return 0 }
        // Up and down buttons now share one condition (!isNearBottom): both are
        // present together or both hidden.
        guard !vm.isNearBottom else { return 0 }
        // Sized for the TALLEST case (both buttons: 2×36 + 10 spacing = 82pt). The
        // control already rests +48pt above the buttons' baseline, so lift the
        // excess over that head start, plus a 10pt gap.
        let maxStack: CGFloat = 2 * 36 + 10
        return max(0, maxStack + 10 - 48)
    }

    /// Whether the floating tool preview is visible.
    private var hasFloatingPreview: Bool {
        hasAnyToolBlocks
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }

    /// [PERF-261103-01] The loading dots wait for the list's first fill
    /// (`listFilledSessionId`). Should that report never come - a session
    /// whose messages all filter out of the list, say - the dots go 3 s after
    /// the messages arrived instead of covering the page for good. A list
    /// busy filling holds the main thread, so this cannot fire in the middle
    /// of a fill.
    func armListFillFallback() {
        guard sessionId != nil, !vm.messages.isEmpty else { return }
        let sid = vm.sessionId ?? "nil-session"
        guard listFilledSessionId != sid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [vm] in
            guard !vm.messages.isEmpty, (vm.sessionId ?? "nil-session") == sid,
                  listFilledSessionId != sid else { return }
            AppLogger(category: "MessageList").warning("[FirstFill] no fill report 3 s after messages arrived sid=\(sid.prefix(8)) msgs=\(vm.messages.count) - dots off")
            listFilledSessionId = sid
        }
    }

    /// [FIX-261104-14] A reopened chat (`CachedViewModel.openedWithMessagesSid`)
    /// keeps its dots back while its first fill waits for the push; they show
    /// only if the list still has no rows `SessionLoadingDots.reopenGrace`
    /// after the fill started (or a reload began). A fill holds the main
    /// thread, so the check is queued one more turn: a report queued during
    /// the fill runs first and the dots never flash before the rows. Called
    /// from inside the list's apply: it only schedules.
    func armReopenDots(_ sid: String) {
        guard cached.openedWithMessagesSid == sid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionLoadingDots.reopenGrace) {
            DispatchQueue.main.async {
                guard listFilledSessionId != sid, reopenDotsDueSessionId != sid,
                      (vm.sessionId ?? "nil-session") == sid else { return }
                AppLogger(category: "MessageList").info("[FirstFill] reopen still has no rows \(Int(SessionLoadingDots.reopenGrace * 1000)) ms after its fill started sid=\(sid.prefix(8)) loading=\(vm.isLoadingSession) - dots on")
                reopenDotsDueSessionId = sid
            }
        }
    }
}

// BEGIN SessionLoadingDots
/// [FIX-261104-14] When a chat that has messages, but no rows on screen yet,
/// may show the loading dots. A first open (messages just loaded) shows them
/// at once and keeps them until the rows are drawn (PERF-261103-01). A reopen
/// from the view model cache does not: its fill only waits for the push, and
/// dots there read as a reload of a chat that was already loaded. It shows
/// them only once the fill has gone `reopenGrace` without rows, or a reload
/// began; from then on they stay until the rows are drawn, like a first open.
enum SessionLoadingDots {
    static let reopenGrace: TimeInterval = 0.3

    static func reopenMayShow(sid: String, openedWithMessagesSid: String?, dueSid: String?) -> Bool {
        openedWithMessagesSid != sid || dueSid == sid
    }
}
// END SessionLoadingDots
