//
//  AIChatView.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView - the chat page: message list, composer, navigation bar, banners,
//  sheets and full-screen previews for one session (or a draft / a remote
//  device's read-only session).
//
//  Map of the AIChatView files
//  ===========================
//
//    AIChatView/AIChatView.swift            this file: CachedViewModel (the
//        @StateObject that resolves the cached AIChatViewModel), AIChatView's
//        stored state (@State, @StateObject, @AppStorage, ...), init, and `body`
//        (the type-erased page content plus its sheet / alert / onChange /
//        onReceive chain)
//    AIChatView/AIChatView+<Concern>.swift  AIChatView members by concern:
//        QuickActions       home-screen Quick Actions (camera, workflow handoff)
//        ShareInjection     share-extension items and Move-to transfers dropped
//                           into the composer; Provider-export JSON detection
//        TrailingMenu       the "..." menu, share picker, New Chat from the
//                           menu, Force Sync / Force Pull
//        NavigationTitle    principal toolbar content: title, model selector,
//                           speed tier / fast mode gates, thinking badge, and
//                           the session title snapshot
//        Banners            kernel boot overlay, top banners (scheduled task,
//                           error, notice), error card, DEBUG fork banner
//        MessagesArea       message list container, scroll buttons, floating
//                           tool preview, content width
//        LinkAndDrop        markdown image taps -> gallery, minis:// and web
//                           link routing, full-screen cover reset, drag & drop
//        ComposerControls   composer buttons and rows: attachments "+", slash,
//                           read-aloud, language, mic, send, field / waveform,
//                           iPad resize handle
//        InputBar           keyboard handlers (ComposerActionChannel) and the
//                           `inputBar` view with its height bookkeeping
//        InputPopups        slash-command and @-mention popups, their rows and
//                           chrome, attachment grid
//        Send               canSend / canEnqueue, voice-then-send, enqueue, send
//    AIChatView/Composer/   types the composer is built from: surfaces / glow,
//        send button, mic button, action channels, voice correction context
//    AIChatView/Toolbar/    navigation bar modifiers, the equatable-gated
//        toolbar host and "..." menu, SpeedTier display strings
//    AIChatView/Sheets/     provider import prompt, Move to Session, speech
//        language, compact summary, token usage
//    AIChatView/Overlays/   Face ID lock gate, empty-chat directory timeline,
//        session loading card
//    AIChatView/Support/    ChatColors, SystemResourceMonitor, sheet item
//        targets, ViewWillDisappearHook, UIView helper
//
//  Rules that keep this split working
//  ==================================
//
//  - Stored properties (@State, @StateObject, @ObservedObject, @AppStorage,
//    @Environment, ...) stay in this file's struct body: Swift extensions cannot
//    hold them. New state goes here too.
//  - `body` stays one expression in this file. It is type-erased with AnyView
//    before its modifier chain on purpose (see [T-ios-chat-body-stack-erase]);
//    move new sub-views into an AIChatView+<Concern> file as computed
//    properties instead of growing it.
//  - Declarations used from another file are module-internal (they were
//    `private` while AIChatView was one file); treat them as private to the
//    chat page. Types used by a single file stay `private` there.
//  - `minisLogger` is file-private, one copy per file that logs, matching the
//    rest of the app (AppLogger only holds its category, so copies are equal).
//  - Source-scanning tests (MinisTests/Standalone) read every file under
//    Views/Chat/AIChatView/, so code may move between these files freely.
//
//  History: until the split all of this was Views/Chat/AIChatView.swift (~7.7k
//  lines). The code was moved verbatim; the differences are the repeated import
//  list, the per-file logger copies, the dropped `private` / `fileprivate` and
//  the `extension AIChatView { }` wrappers.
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

/// Wrapper that resolves an AIChatViewModel from the cache.
/// Used as @StateObject so SwiftUI creates it once per AIChatView lifetime,
/// but the underlying `vm` is the cached (possibly still-running) instance.
@MainActor
final class CachedViewModel: ObservableObject {
    let vm: AIChatViewModel
    /// True if this ViewModel was freshly created (not found in cache).
    let isNew: Bool
    /// [FIX-261104-14] The session, when this page opened on a cached view
    /// model that already holds its messages and is not loading: a reopen,
    /// whose loading dots wait (see `SessionLoadingDots`). nil otherwise.
    private(set) var openedWithMessagesSid: String?
    /// Forwards the VM's objectWillChange to this wrapper so SwiftUI
    /// observes all @Published changes through the @StateObject.
    private var cancellable: AnyCancellable?

    init(sessionId: String?, initialGroupId: String? = nil) {
        if let sessionId {
            let (cached, isNew) = ViewModelCache.shared.getOrCreate(for: sessionId)
            self.vm = cached
            self.isNew = isNew
            // If the cached VM is stale (iCloud merged new MessageV2 rows
            // for this session while we were on a DIFFERENT session and
            // the foreground reload signal never reached us), trigger a
            // fresh loadSession so the bubble list matches SQLite
            // (T-inbound-message-cached-vm-stale). Cache HIT only —
            // `isNew` already loads from scratch.
            if !isNew, ViewModelCache.shared.consumeStaleFlag(sessionId: sessionId) {
                minisLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) — STALE flag consumed, scheduling reload")
                Task { @MainActor [weak vm = cached] in
                    await vm?.loadSession()
                }
            }
            minisLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) vm=\(cached.vmInstanceId) isNew=\(isNew)")
        } else if let parked = ViewModelCache.shared.takeParkedNewChat(groupId: initialGroupId) {
            // [OpenMinis#433] The new chat the user left with unsent text: pick
            // it up again, text, pasted-text buffer and attachments included.
            self.vm = parked
            self.isNew = true
            minisLogger.info("🔑DRAFT CachedViewModel.init DRAFT resumed parked vm=\(parked.vmInstanceId)")
        } else {
            let draft = ViewModelCache.shared.createDraft()
            self.vm = draft
            self.isNew = true
            minisLogger.info("🔑DRAFT CachedViewModel.init DRAFT vm=\(draft.vmInstanceId)")
        }
        openedWithMessagesSid = !isNew && !vm.messages.isEmpty && !vm.isLoadingSession ? vm.sessionId : nil
        // Forward VM's objectWillChange → this wrapper's objectWillChange
        // so that SwiftUI re-renders when any @Published property on `vm` changes.
        cancellable = vm.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        // iOS 16 fix: When NavigationStack recreates the @StateObject, the new
        // CachedViewModel may wrap a VM that already has messages loaded. Force
        // a re-render so SwiftUI picks up the current state, since objectWillChange
        // events between the old and new subscription may have been lost.
        if !isNew {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
}

// MARK: - Main View

struct AIChatView: View {
    var sessionId: String? = nil
    /// The draft ID from the parent (e.g. "__new__<UUID>") for notification correlation.
    var draftId: String? = nil
    /// If non-nil, this is a read-only view of a remote device's session.
    var remoteDeviceId: String? = nil
    /// Model group to bind when creating a new session (from long-press FAB).
    var initialGroupId: String? = nil
    @EnvironmentObject var shareCoordinator: ShareCoordinator
    @StateObject var cached: CachedViewModel
    /// [T-ios-crash-objectdestroy-composer-uaf] Relay for the composer's key
    /// callbacks. See `ComposerActionChannel`.
    @State var composerActions = ComposerActionChannel()
    /// [FIX-261025-25] The page's visible area, measured below; caps the
    /// voice panel. Not observed here.
    @State var composerRoom = ComposerRoom()
    /// [FIX-261025-25] The voice panel's transcript scroll position, which
    /// decides when an upward drag in the panel turns into swipe-to-send.
    /// Read at gesture time, not observed here.
    @State var voiceTranscriptScroll = TranscriptScrollState()
    /// [T-send-longpress-return-mode] Observed so that switching the Return
    /// mode from the send button's long-press menu re-renders the composer:
    /// PastableTextView re-reads the preference in updateUIView and reloads
    /// the keyboard, so the Return key's label ("send" vs "return") and
    /// behaviour change immediately, not after the next focus cycle.
    @AppStorage("returnKeyBehavior") var returnKeyBehavior: Int = 0

    /// The actual ViewModel — always derived from the @StateObject to avoid
    /// the @ObservedObject re-init-on-body-recompute problem.
    /// CachedViewModel is ObservableObject and forwards objectWillChange from its vm,
    /// so SwiftUI observes changes through `cached`.
    var vm: AIChatViewModel { cached.vm }

    /// Whether this view is in read-only mode (remote session).
    private var isReadOnly: Bool { remoteDeviceId != nil }

    /// Binding to vm.inputText, routed through the stable @StateObject.
    /// [FIX-261020-13] The closures capture the view model, not `self`: a
    /// `self` capture puts a whole AIChatView copy in the binding's location,
    /// and destroying that copy during graph teardown is the iOS 16 UAF of
    /// `ios_objectdestroy_bigview_closure_uaf`.
    var inputTextBinding: Binding<String> {
        let vm = cached.vm
        return Binding(
            get: { vm.inputText },
            set: { vm.inputText = $0 }
        )
    }

    /// [FIX-261020-13] `isPresented` for an alert driven by an optional
    /// @State: true while it holds a value, false clears it. Built from the
    /// state's projected Binding so it captures no AIChatView copy.
    static func presence<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        )
    }

    init(sessionId: String? = nil, draftId: String? = nil, remoteDeviceId: String? = nil, initialGroupId: String? = nil) {
        self.sessionId = sessionId
        self.draftId = draftId
        self.remoteDeviceId = remoteDeviceId
        self.initialGroupId = initialGroupId
        // [UI-261102-07] The title is right from the first frame of the push.
        _titlePillSession = State(initialValue: sessionId.flatMap { ViewModelCache.sessionSeeds[$0] })
        // [T-ios-aichatview-eager-cachedvm] Build the CachedViewModel INSIDE the
        // StateObject autoclosure so SwiftUI only constructs it the first time
        // this view's StateObject is created — NOT on every struct re-init.
        // ContentView re-evaluates its body (and thus re-inits AIChatView)
        // whenever ANYTHING it observes changes — a sync recentFetchTimer fire,
        // a scenePhase.active transition, an unrelated @Published — none of
        // which should rebuild the view model. The previous `let c =
        // CachedViewModel(...)` ran eagerly before the autoclosure, so every
        // such re-init did a ViewModelCache lookup + Combine sink + an
        // objectWillChange.send (which itself re-triggered updateUIViewController
        // / applySubViewportCompensation). The MLTRACE idle-window capture showed
        // AIChatView.init firing 8× with no user navigation, each tracking a
        // recentFetchTimer / scenePhase event. Deferring construction makes the
        // re-init a no-op when the StateObject already exists. CachedViewModel.init
        // logs its own creation (🔑DRAFT), so the redundant per-init [SessionLoad]
        // line is dropped.
        _cached = StateObject(wrappedValue: CachedViewModel(sessionId: sessionId, initialGroupId: initialGroupId))
        AIChatViewModel.onAppearTimestamp = CFAbsoluteTimeGetCurrent()
    }
    @StateObject private var oauth = ClaudeOAuthManager.shared
    @StateObject private var geminiOAuth = GeminiOAuthManager.shared
    // Face ID lock state moved into `SessionLockGateOverlay` (separate
    // struct) — keeping the @State / @ObservedObject here pushed the
    // body's generic-type depth past iOS 26's runtime metadata budget
    // and triggered an EXC_BAD_ACCESS stack-overflow during
    // `__swift_instantiateConcreteTypeFromMangledNameV2`.
    @StateObject var speechManager = SpeechRecognitionManager.shared
    @ObservedObject private var mentionIndex = FileMentionIndex.shared
    @ObservedObject var configStore = ProviderConfigStore.shared
    @ObservedObject private var fontSettings = FontSettings.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    @State var inputFocused: Bool = false
    /// [T-in-chat-search] The search bar is open (mirrors vm.chatSearch.isActive):
    /// it shows under the navigation bar and the composer is hidden.
    @State var isChatSearchActive = false
    /// [T-ipad-floating-keyboard] True while the iPad keyboard is visible but
    /// NOT docked across the bottom of the screen (floating mini keyboard,
    /// split / undocked keyboard). The composer then keeps its own position
    /// instead of rising by the keyboard's height (see `.ignoresSafeArea`).
    @State private var keyboardUndocked: Bool = false
    /// [FIX-261027-32] A send in the vertical bar has put the keyboard away:
    /// the page stops avoiding it now instead of when the system reports it
    /// gone (see `releaseKeyboardRoomForSend`). Animated on, ended without
    /// animation once nothing is left to avoid.
    @State var sendReleasedKeyboardRoom: Bool = false
    /// [FIX-261027-32] Pairs a release with its timeout, so an older timeout
    /// never ends a newer release.
    @State var sendKeyboardReleaseToken: Int = 0
    @State var inputHasSelection: Bool = false
    @State var inputIsScrollable: Bool = false
    /// [T-ios-composer-swipe-send-at-bottom] True when the composer's text is
    /// scrolled to its end (or is short enough not to scroll). Combined with
    /// `inputIsScrollable` to decide whether a vertical drag belongs to the
    /// text's inner scroll or to swipe-to-send. Starts `true` because an empty
    /// composer has nothing to scroll.
    @State var inputAtScrollBottom: Bool = true
    @State var inputBarHeight: CGFloat = 0
    @State var inputBarHeightDebounce: Task<Void, Never>?
    /// [T-voice-inputbar-anim-tail] The most recent ON-SCREEN composer height
    /// reported by onGeometryChange. The debounced commit reads THIS instead of
    /// the height captured when its 300ms timer was armed: the panel's
    /// expand/collapse + transcript-band animations are 280ms, so the value that
    /// arms the timer is routinely a mid-animation sample, and committing it
    /// froze the bottom inset at a transitional height (log 07-14 15:34:
    /// settled=312.67 / 363 while the panel was really 232 → 210). Writing every
    /// callback here and committing the freshest one makes the debounce a
    /// genuine trailing edge.
    @State var latestInputBarFrameH: CGFloat = 0
    /// [T-send-composer-shrink-absorb] The same measurement, handed to the
    /// message list the moment it is made (a reference box: writing it does not
    /// re-evaluate this body). See `ComposerShrinkAbsorption`.
    @State var composerLiveHeight = ComposerLiveHeight()
    /// [T-voice-inputbar-collapse-selfheal] Liveness signal for the composer's
    /// geometry reporting: bumped on EVERY onGeometryChange callback (including
    /// off-screen ones, which still prove the host is laying out), plus the wall
    /// clock of the last one. The foreground health probe compares the tick
    /// across a 900ms window to tell "the composer woke up" apart from "the host
    /// is silent and the bottom of the screen is blank" — the 2026-08-18 01:29
    /// failure, where the last callback preceded the blank bar by minutes.
    @State var inputBarGeometryTick: Int = 0
    @State var inputBarLastGeometryAt: CFAbsoluteTime?
    @State private var inputBarHealthProbe: Task<Void, Never>?
    /// [T-voice-inputbar-stale-height] False until the FIRST non-zero
    /// inputBarHeight lands. The first write (session open / initial composer
    /// layout) is applied IMMEDIATELY (leading edge) so the message list computes
    /// the correct bottom inset on its very first pass and snaps straight to the
    /// bottom — no visible "scroll, pause, scroll" from a late debounced correction
    /// (regression from pure trailing-edge debounce). Only SUBSEQUENT height
    /// changes (voice compact↔expanded transitions that sample mid-animation
    /// frames) go through the 300ms trailing debounce that fixes the stuck
    /// stale-height voice-panel-blank bug.
    @State var didSeedInputBarHeight = false
    /// [FIX-261030-10] Set when a fresh chat page appears; the composer takes
    /// VoiceOver focus once its messages have loaded.
    @State var composerVoiceOverFocusPending = false
    /// Swipe-up-to-send drag progress in 0...1. Drives the floating send-arrow
    /// hint opacity / scale and acts as the threshold check on gesture end.
    /// Only updated while the input field has non-empty text.
    @State var sendSwipeProgress: CGFloat = 0
    /// Live finger location within the input-bar coordinate space while a
    /// swipe-up-to-send drag is in progress. Drives the floating send-arrow
    /// hint position so it visually follows the user's finger.
    @State var sendSwipeLocation: CGPoint = .zero
    /// [T-ios-composer-swipe-send-at-bottom] Drag translation at the moment
    /// swipe-to-send took over from the composer's inner scroll, so send
    /// progress is measured from THERE rather than from the drag's origin.
    ///
    /// Without this, one continuous drag that scrolls a long value to its end
    /// would hand off to send with the whole scroll distance already banked in
    /// `value.translation.height` — instantly past the 120pt threshold, sending
    /// a message the user never asked to send. Reset to nil whenever the gesture
    /// ends or the send branch is not active, so each hand-off re-anchors.
    @State var sendSwipeAnchor: CGFloat?
    /// Vertical drag distance (points) above which a swipe-up release fires
    /// `performSend()`. Below this, the hint animates away with no action.
    static let kSendSwipeThreshold: CGFloat = 120
    /// Progress fraction (0...1) at which the release-to-send threshold
    /// engages: haptic tick fires, capsule is fully opaque, and lifting the
    /// finger sends. Set below 1.0 so users get earlier confirmation that
    /// they've reached the trigger zone.
    static let kSendSwipeArmFraction: CGFloat = 0.8

    /// [T-ios-composer-swipe-send-at-bottom] Whether a vertical drag on the
    /// input bar belongs to swipe-to-send rather than the composer text's own
    /// inner scroll.
    ///
    /// Previously this was just `!inputIsScrollable`: the moment the text
    /// overflowed, swipe-to-send was disabled outright and every vertical drag
    /// went to the scroll view — even once the user had already read to the end
    /// and further dragging could not move the content. Now the scroll gets
    /// first claim only while it still has somewhere to go: the user scrolls the
    /// long text through to the bottom, and from there another upward drag
    /// arms the send, matching how a short (non-overflowing) value behaves.
    ///
    /// `inputAtScrollBottom` is trivially true when the text does not overflow,
    /// so the short-text path is unchanged by construction.
    var swipeToSendAllowed: Bool {
        !inputIsScrollable || inputAtScrollBottom
    }

    /// [FIX-261025-25] Whether a drag at `location` (input-bar space) may
    /// drive swipe-to-send in voice mode.
    ///
    /// Before, only once the finger had left the input bar (`location.y < 0`)
    /// - with a long transcript filling the expanded panel that meant
    /// dragging from the text all the way up past the panel's top before a
    /// send even began, and the transcript's bounce absorbed most of the way.
    /// In the expanded panel an upward drag has no other job (expanding is
    /// already done), so it now sends the way the text composer does: at once
    /// when the transcript does not scroll, and once it is scrolled to its end
    /// otherwise - the scrolling before that is not counted (`sendSwipeAnchor`).
    /// Not while the transcript is being edited, and the compact panel keeps
    /// the old rule: its upward drag expands it.
    func voiceSwipeMayEngage(at location: CGPoint) -> Bool {
        if location.y < 0 { return true }
        guard VoiceModePreference.shared.expanded, !voiceVM.isEditingTranscript else { return false }
        return !voiceTranscriptScroll.isScrollable || voiceTranscriptScroll.atBottom
    }

    @State var floatingBarHeight: CGFloat = 0
    /// [FIX-261027-04] `ComposerRoom.toolPreviewYielded`, mirrored (the room
    /// is held, not observed).
    @State var toolPreviewYielded = false
    /// [FEAT-261025-03] The tool preview thumbnail on the trailing side
    /// (global space; nil otherwise), and the message list's global x, which
    /// together place it in the list's space for the preview tuck.
    @State var toolPreviewDock: ToolPreviewDock?
    @State var messageListGlobalMinX: CGFloat = 0
    // [T-p2-agent-in-toolbar] Agent blocks now live in the floating tool bar
    // like every other tool; this sheet target only serves the notification-
    // tap / debug-RPC `openHelperSheet` route.
    @State private var helperSheetTarget: HelperSheetTarget?
    // [T-p3-agent-callback-cell] Detail sheet for a tapped agent callback cell.
    @State private var agentCallbackDetail: AgentCallbackDetailTarget?
    @State var showFileBrowser = false
    // [T-browser-download-ux-v2] Downloads panel + "Show in Files" locate target.
    @State var showDownloadsPanel = false
    @State private var locateDownloadTarget: DownloadLocateTarget?
    /// [T-minis-folder-link] A tapped minis:// link that names a folder.
    @State var browseMinisFolder: MinisFolderBrowseTarget?
    /// Total session count snapshot (persisted in DB) — used to decide
    /// whether to show the New-Chat onboarding directory grid. Only the
    /// "first-time, no sessions yet" case shows it; returning users with
    /// any prior chat skip the grid even when starting a new draft.
    /// Populated lazily on first appearance.
    @State var totalSessionCount: Int? = nil
    @State var showBrowserSheet = false
    @State var showTerminal = false
    /// [FIX-261107-16] Bumped when the terminal cover closes; part of
    /// ChatToolbarKey so the toolbar registers again (see overlayCloseEpoch).
    @State var toolbarOverlayCloseEpoch = 0
    @State private var terminalInitCommand: String?
    @State var showAttachmentMenu = false
    @State private var isDropTargeted = false
    @State var showCamera = false
    @State var showPhotoPicker = false
    @State var showDocumentPicker = false
    @State var showMoveToSheet = false
    @State var showClearChatConfirm = false
    /// [T-new-chat-menu-entry] Confirmation gate for "New Chat" from the "…"
    /// menu while the current session is still streaming: stopping the task is
    /// destructive enough to warrant an explicit confirm.
    @State var showNewChatStopConfirm = false
    /// [T-stop-scope] Sub agents or scheduled tasks were running when that
    /// confirmation opened: it then offers stopping only the turn as well.
    @State var newChatStopHasBackground = false
    @State var showForcePullConfirm = false
    // [inline-voice] Inline voice input mode: the composer's text area becomes a
    // VAD waveform + live transcript when active. Backed by a shared in-memory
    // preference so the voice/text choice carries across sessions (reset on cold
    // start), like an input method's current state.
    @ObservedObject private var voiceMode = VoiceModePreference.shared
    var voiceInputActive: Bool {
        get { voiceMode.isVoiceActive }
        nonmutating set { voiceMode.isVoiceActive = newValue }
    }
    @StateObject var voiceVM = VoiceInputViewModel()
    /// Global read-replies state — observed so the voice-mode "Read replies" toggle
    /// reflects enabled/muted in lockstep with the global voice-output capsule.
    @ObservedObject var voiceOutput = VoiceOutputState.shared
    /// [UI-261025-03] The system shows this page's bars in its vertical bar
    /// (iPhone Duo's outer screen, its inner screen in landscape): the scroll
    /// jumps and read replies are bar items then (ChatVerticalBarItems).
    @State var chatUsesVerticalBar = false
    /// [FIX-261030-15] True while the bar-item installer has not got its "..."
    /// onto the navigation item: the toolbar's SwiftUI "..." is shown instead.
    @State var navMenuFallbackShown = false
    /// [UI-261025-04] How far the composer moves down in the vertical bar so
    /// its button row's centre meets the bar's bottom item's. Measured on the
    /// iPhone Duo screenshots: 24pt on the outer screen, 21pt on the inner
    /// one; the system does not expose the item's frame.
    static let verticalBarComposerDrop: CGFloat = 22
    @AppStorage("cloudSync.v2.enabled") var iCloudSyncEnabled: Bool = false
    /// [T-codex-fast-mode] Codex Fast Mode toggle ("..." menu, OpenAI OAuth
    /// only). Same key OpenAIProvider reads at request-build time; @AppStorage
    /// so the toolbar (menu checkmark + nav bolt badge) re-renders on flip.
    @AppStorage(OpenAIProvider.fastModeDefaultsKey) var codexFastModeEnabled: Bool = false
    /// [T-codex-speed-tier] The tier key. Both keys are observed so the menu
    /// and the badge follow a value written by either (SpeedTierSettings
    /// writes both; a value from the old Bool alone still reads as Fast).
    @AppStorage(SpeedTierSettings.tierDefaultsKey) var speedTierRaw: String = ""
    /// [T-always-on] Mirrors AlwaysOnController.visibleEffective for the …
    /// menu. Fed by onReceive of one de-duplicated Bool: observing the whole
    /// controller would re-run this body every second while the overlay is up.
    @State var keepAwakeThisChat = false
    /// [T-always-on-now] "Use Screen Saver" row checked. Same one-Bool
    /// feeding as above. [T-keepawake-submenu] No "running" flag any more: the
    /// row is usable with or without a task.
    @State var screenSaverNowThisChat = false
    // Observe the in-app language so the view's body re-runs the moment
    // the user switches it. Without this, parts of the chat surface that
    // hold UIKit-bridged strings (PastableTextView placeholder, etc.)
    // keep their captured-at-makeUIView text until the next unrelated
    // state change forces a re-evaluate. The body re-eval propagates the
    // new `String(localized:)` result through to `updateUIView`, which
    // already syncs the placeholder UILabel via its viewWithTag(999) path.
    @AppStorage("appLanguage") private var observedAppLanguage: String = ""
    @State var isForcePulling = false
    @State var forcePullToast: String?
    @State var compactConfirmMessageId: UUID?
    /// True while unsent share-extension content is in the input bar.
    @State var hasInjectedShareContent = false
    @State var showModelPicker = false
    @State var showThinkingLevelSheet = false
    @State var showSessionSkills = false
    @State var showSessionMCPs = false
    @State var showSessionMemory = false
    @State var showEnhancedCacheAlert = false
    @State var showTokenUsage = false
    // [T-ios-json-open-provider-import-prompt] A shared/opened JSON file that
    // looks like a Provider export (providerType + credentialType + models)
    // prompts the user to choose: import as a provider, or add as a chat
    // attachment. Captured here while the confirmationDialog is up — the JSON
    // string for import + a temp-copied file URL for the attachment path
    // (the original shared file is cleaned up right after ingestion).
    @State var pendingProviderImport: PendingProviderImport?
    @State private var providerImportResult: String?
    /// [T-multi-select-share] The open share picker (long-press "Share…" or "…" → Share…).
    @State var shareRequest: ChatShareRequest?
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State var attachmentGridHeight: CGFloat = 0
    @State var transcriptHeight: CGFloat = 0
    /// Tracks how much of recognizedText has already been appended to inputText.
    @State var lastRecognizedLength: Int = 0
    /// Intent-based auto-scroll: stays true until the user actively scrolls up
    @State private var topSafeAreaInset: CGFloat = 59
    /// [T-scheduled-banner] [T-error-banner-under-navbar] Measured height of
    /// everything in `topBanners` together — what the list must start below.
    @State var topBannersHeight: CGFloat = 0
    @Environment(\.horizontalSizeClass) var hSizeClass

    /// [T-ios-de-voice-toolbar] Measured width of the composer's bottom row,
    /// used to decide whether the read-aloud toggle can afford its text label.
    /// 0 until the first geometry callback; `showReadAloudLabel` treats that
    /// as "assume there is room", so the label is never missing on the first
    /// frame of the common (wide) case.
    @State var inputBottomRowWidth: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase
    /// [UI-261029-01] Whether the list is a drawer open over this chat (split
    /// view's detail column only; nil elsewhere). Read, never changed here.
    @Environment(\.listDrawerPresence) var listDrawerPresence

    // MARK: - [T-ipad-composer-resize] Draggable composer height (iPad only)

    /// Persisted composer height as a FRACTION of screen height (e.g. 0.5).
    /// 0 = never resized, so the composer keeps its natural content-driven
    /// height. Stored as a fraction rather than points so the preference
    /// survives rotation, Split View resizes and a move to another iPad.
    @AppStorage("chat.composer.heightFraction") var composerHeightFraction: Double = 0
    /// Live drag, in POINTS: where the text view's height started and how far
    /// the finger has moved up. Kept separate from the persisted fraction so an
    /// in-progress drag never writes to defaults; as @GestureState it resets
    /// by itself, so a cancelled gesture leaves no trace.
    @GestureState var composerDrag: ComposerDrag? = nil
    /// [FIX-261105-18] The text view's measured height (written by layout, read when a
    /// drag starts). A reference, so measuring never re-renders this view.
    @State var composerFieldProbe = ComposerFieldProbe()
    /// [FIX-261026-01] The visible area's height (`ComposerRoom`), mirrored
    /// so the cap re-renders this view, and the rows measured for
    /// `composerChromeHeight`.
    @State var composerVisibleHeight: CGFloat = 0
    @State var composerBottomRowHeight: CGFloat = 0
    @State var composerPastedRowHeight: CGFloat = 0

    /// The drag handle is offered only in a regular-width window (iPad,
    /// iPhone Duo's inner screen): in a compact one the composer is already
    /// close to the keyboard and a 50%-height composer would leave no readable
    /// transcript. [UI-261024-01] The size class, not the device idiom, so a
    /// folded iPhone Duo or an iPad in Slide Over follows the window it is in.
    var composerResizeEnabled: Bool { hSizeClass == .regular }

    /// Upper bound for the composer's text field.
    ///
    /// [FIX-261026-01] The whole composer box (attachments, text, button row)
    /// may take at most `ComposerRoom.composerShare` (85%) of the chat page's
    /// visible area - below the bars, above the home indicator and the
    /// keyboard - the rule that also caps the voice panel; and with the tool
    /// preview above it the whole stack stays on the page. It was half the
    /// SCENE, which ignored the keyboard: with it up, a composer dragged to
    /// the cap filled the page from the bar to the keyboard and no message
    /// could be seen. The cap follows the visible area (animated, see
    /// `composerVisibleHeight`); a composer taller than a new, smaller cap
    /// glides down to it, and the height the user chose
    /// (`composerHeightFraction`) is kept, so it comes back when the room
    /// does. Half the scene stands in until the visible area has been
    /// measured; never below the default height.
    var composerMaxHeight: CGFloat {
        let visible = composerVisibleHeight
        guard visible > 0 else { return max(SceneMetrics.bounds.height * 0.5, Self.composerDefaultHeight) }
        let chrome = composerChromeHeight
        let share = ComposerRoom.maxHeight(visibleHeight: visible, chrome: chrome)
        // The tool preview above and the input bar's 16pt of padding too.
        let onPage = ComposerRoom.maxHeight(visibleHeight: visible, chrome: chrome + floatingBarHeight + 16, share: 1)
        return max(min(share, onPage), Self.composerDefaultHeight)
    }

    /// [FIX-261026-01] Height of the composer box less its text field: the
    /// rows and padding around it, summed from parts that do not change as
    /// the field grows. Measuring it as "box minus field" fed back - once the
    /// page is full the box stops growing while the field still does, so
    /// each reading moved the cap and the cap the next reading (seen: the
    /// cap alternating 797 / 892 every frame) - and a field's bottom edge
    /// is no fixed point either, so neither is used.
    var composerChromeHeight: CGFloat {
        let hasAttachments = !vm.attachments.isEmpty || vm.loadingVideoCount > 0
        // inputFieldOrWaveform's top padding, composerBody's bottom padding,
        // the button row with its own bottom padding.
        var height: CGFloat = (hasAttachments ? 11 : 16) + 10 + composerBottomRowHeight
        var rows: CGFloat = 2
        if hasAttachments { height += min(attachmentGridHeight, 160) + 8; rows += 1 }
        if !vm.pastedTexts.isEmpty { height += composerPastedRowHeight; rows += 1 }
        return height + (rows - 1) * 5   // the box's VStack spacing
    }

    /// The resolved text-view height, or nil to let the composer size itself.
    ///
    /// nil is the untouched default — the composer grows with its content up to
    /// the built-in ~120pt cap, exactly as before this feature. Once the user
    /// drags, the stored fraction becomes a FLOOR that the text view is pinned
    /// to, clamped to [default, 50% of screen].
    ///
    /// [FIX-261105-18] While a drag is in flight the height is the drag's origin (the
    /// height the text view really had) plus the finger's travel, so the
    /// handle stays under the finger from the first point.
    var composerTextHeight: CGFloat? {
        guard composerResizeEnabled else { return nil }
        if let drag = composerDrag {
            return ComposerResizeMath.dragHeight(
                origin: drag.origin, dragUp: drag.up,
                defaultHeight: Self.composerDefaultHeight, maxHeight: composerMaxHeight)
        }
        guard composerHeightFraction > 0 else { return nil }
        return min(max(SceneMetrics.bounds.height * composerHeightFraction,
                       Self.composerDefaultHeight), composerMaxHeight)
    }

    /// The composer's natural cap when it has never been resized. Also the
    /// LOWER bound for a drag, per the requirement that the default height is
    /// the minimum.
    static var composerDefaultHeight: CGFloat { PastableUITextView.defaultMaxHeight }
    /// Face ID lock state — observed so the navbar title can blur in
    /// lockstep with the chat-body SessionLockGateOverlay (both read
    /// `lockStore.isVisuallyLocked(sid)` rather than recomputing the
    /// 4-guard expression independently).
    @ObservedObject var lockStore = SessionLockStore.shared
    /// Opacity for the fallback capsule highlight (animated 3× pulse on model switch).
    @State var fallbackPulseOpacity: Double = 0

    /// Snapshot of the current session's title + category, refreshed when the
    /// session updates (e.g. auto-generated title arrives). Nil until first load.
    @State var titlePillSession: ChatSession?
    /// [PERF-261103-01] Session whose messages the list has put on screen
    /// (CollectionViewMessageListV3.onFirstFill). Until it matches, a session
    /// that has messages still shows the loading dots.
    @State var listFilledSessionId: String?
    /// [FIX-261104-14] Reopened session whose list has been filling for a
    /// while (or is reloading) without rows yet: its dots may show now.
    @State var reopenDotsDueSessionId: String?
    /// Session being edited via the title-pill tap. Drives the SessionEditSheet.
    @State var titlePillEditSession: ChatSession?
    /// Default chat title for sessions without a generated title. Sourced
    /// from SOUL.md (`name`), falls back to "Minis". Refreshed on .soulMdChanged.
    @State var soulName: String = SoulDiag.nameForUI("AIChatView.init")

    /// True when any sheet or fullScreenCover is presented (suppress auto-focus to avoid keyboard bugs).
    var hasOverlayPresented: Bool {
        showFileBrowser || showBrowserSheet || showTerminal || showCamera
            || showPhotoPicker || showDocumentPicker || showModelPicker
    }

    /// Tracks whether this ChatView is the currently visible screen.
    /// Set to false in onDisappear (e.g. when another page is pushed),
    /// used to suppress auto-focus so the keyboard doesn't pop up behind other pages.
    @State var isChatViewVisible: Bool = false
    /// [T-pop-keyboard-late-autofocus] Set when the page commits to leaving;
    /// gates the delayed composer focus timers. See PageLeaveLatch.
    @State var pageLeaveLatch = PageLeaveLatch()


    // minis:// link preview sheet state — hoisted from MinisOpenURLHandler so
    // sheet presentation originates from a stable window-hierarchy root and
    // plays its slide-up transition correctly. See MinisOpenURLHandler for rationale.
    @State var previewImageFile: URL?
    @State var imageGallery: GalleryPresentation?
    @State var previewVideoFile: URL?
    @State var previewAudioFile: URL?
    @State var previewTextFile: URL?
    @State var previewMarkdownFile: URL?
    @State var previewHTMLFile: URL?
    @State var shareFile: URL?
    @State var safariURL: URL?
    @State var fullBrowserURL: URL?
    /// Filename to show in the "file missing" alert. Set by `handleMinisURLTap`
    /// when `resolveMinisFileURL` returns nil for a tapped `minis://` link
    /// (file was deleted, the session was pruned, or iCloud hasn't synced yet).
    @State var missingMinisFileName: String?

    var body: some View {
        // [T-ios-chat-body-stack-erase] Type-erase the page's content before
        // the ~80-modifier chain below. Most of those modifiers (.sheet,
        // .onChange, .onReceive, .alert, ...) return an opaque `some View`
        // from SwiftUI, whose size this module only learns at run time, so
        // each step's result lives in its own dynamically sized stack buffer
        // until body returns - and every one of those buffers held a full copy
        // of this ZStack (message list, input bar, overlays). The 1.15 build
        // has 98 such buffers in body alone; the 2026-10-02 13:34 crash was the
        // 1MB main-thread stack running out while this body was first
        // evaluated during a push (stack-guard SIGSEGV, 187 frames, ~80KB of
        // static frames - the rest was these copies). Behind AnyView each step
        // carries one pointer plus its own modifier instead. The content type
        // never changes, so AnyView keeps a stable identity and the subtree's
        // state is preserved.
        AnyView(ZStack {
            // [INV-261110-02] A (minimal): main-thread stack headroom here, new lows only.
            let _ = MainStackHeadroom.note("chat-body")
            // Messages — floating tool preview overlaid at bottom
            // [T-error-banner-under-navbar] The error banner and transient
            // notice used to sit in a top inset HERE, inside the content that
            // iOS 26 runs up behind the navigation bar — so they were drawn at
            // y = 0, under the status bar's clock and battery. They now live in
            // `topBanners`, below the bar, with the scheduled-task banner.
            messagesArea
                // [INV-261110-02] iOS 16 PropertyList probe on the chat page (nothing on 17+).
                .modifier(PlistProbeModifier(site: .chat))
                // [FIX-261025-25] The visible area the composer is laid out
                // in (below the bars, above the home indicator and, while the
                // composer rides it, the keyboard). Re-measured on every
                // change of window, screen, rotation or keyboard.
                .overlay { ComposerVisibleAreaProbe.measuring(room: composerRoom) }
                .overlay(alignment: .bottom) {
                    // Tool preview + input bar stacked at the bottom.
                    // Both overlay on top of the message list for immersive scrolling.
                    //
                    // The slash / mention popup is attached to THIS stack as
                    // a `.overlay(alignment: .bottom)` on a placeholder
                    // sitting just above the input bar — that way SwiftUI's
                    // own layout pins the popup's bottom edge to the input
                    // bar's top edge directly, with no `inputBarHeight`
                    // @State round-trip and no screen-bottom math. The
                    // popup follows the input bar automatically when
                    // attachments / waveform expand it, when the keyboard
                    // animates, or when safe-area insets change.
                    //
                    // Popup uses the EXACT same constraint toolbar uses
                    // with inputBar: bottom edge of popup = top edge of
                    // inputBar, with the SAME gap (i.e. whatever VStack
                    // spacing produces between toolbar and inputBar —
                    // which is 0 here, the visual gap toolbar exhibits
                    // comes from its own internal padding).
                    //
                    // To achieve this without re-implementing layout
                    // math: popup is an `.overlay(alignment: .top)` on
                    // the inputBar with `alignmentGuide(.top){$0[.bottom]}`
                    // — this anchors popup's BOTTOM to inputBar's TOP.
                    // The popup card carries its OWN bottom padding
                    // equal to what the toolbar's own internal bottom
                    // spacing produces, so the visual gap is identical
                    // whether toolbar is visible or not. Popup ALWAYS
                    // sits flush with inputBar top, covering the toolbar
                    // when it's also there.
                    // Wrap input stack in a ZStack so the popup can have a
                    // sibling-level frame (full ZStack size) with proper hit
                    // testing — `.overlay(alignment: .top)` on inputBar was
                    // failing to receive touches for the popup card because
                    // SwiftUI doesn't hit-test overlay content drawn outside
                    // the host's own frame.
                    //
                    // Layout structure (z-order bottom→top inside ZStack):
                    //   1. VStack { toolbar; inputBar } — anchored .bottom
                    //   2. Popup with alignmentGuide pinning its BOTTOM
                    //      edge to inputBar's TOP edge — also anchored
                    //      .bottom, but `alignmentGuide(.bottom) { d in
                    //      d[.bottom] + inputBarHeight }` would require
                    //      reading inputBar height again. Instead we use
                    //      `.padding(.bottom, inputBarHeight)` so the
                    //      popup's bottom edge sits exactly at inputBar's
                    //      top edge. inputBarHeight here is just the input
                    //      bar (NOT including toolbar) so popup covers
                    //      toolbar when both visible.
                    ZStack(alignment: .bottom) {
                        // Tap-outside catcher placed UNDER the popup (declared
                        // first → lower z-order). When the popup is visible,
                        // the catcher fills the ZStack and absorbs taps that
                        // land outside the popup card. Taps on the popup
                        // itself naturally fall through to the popup view
                        // because it sits on top in z-order.
                        if vm.showSlashMenu || vm.showMentionMenu {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if vm.showSlashMenu { vm.dismissSlashMenu() }
                                    else if vm.showMentionMenu { vm.dismissMentionMenu() }
                                }
                        }
                        VStack(spacing: 0) {
                            floatingToolPreview
                                // [T-in-chat-search] Leaves with the composer while searching.
                                .modifier(ChatSearchComposerHider(hidden: isChatSearchActive))
                                // [FIX-261027-04] Leaves the page while the voice
                                // transcript editor needs its room.
                                .modifier(ComposerYieldCollapse(collapsed: toolPreviewYielded))
                                .onReceive(composerRoom.$toolPreviewYielded) { yielded in
                                    guard yielded != toolPreviewYielded else { return }
                                    toolPreviewYielded = yielded
                                }
                                .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.25) : UIColor(white: 0, alpha: 0) }), radius: 6, x: 0, y: 4)
                            #if DEBUG
                            if isReadOnly {
                                forkBanner
                            } else {
                                inputBar
                                    .modifier(ChatSearchComposerHider(hidden: isChatSearchActive))
                                    // [FIX-261030-14] Its own container, so the text
                                    // field and the landing strip can be ordered
                                    // ahead of the row's buttons.
                                    .accessibilityElement(children: .contain)
                                    // [FIX-261030-10] Text field before the tool preview.
                                    .accessibilitySortPriority(1)
                            }
                            #else
                            inputBar
                                .modifier(ChatSearchComposerHider(hidden: isChatSearchActive))
                                .accessibilityElement(children: .contain)
                                .accessibilitySortPriority(1)
                            #endif
                        }
                        // [FIX-261030-10] The composer is its own accessibility
                        // container, sorted ahead of the message list it floats
                        // over: VoiceOver's swipe order used to reach the text
                        // field only after every message in the chat.
                        .accessibilityElement(children: .contain)
                        .accessibilitySortPriority(1)
                        // Register the composer (tool preview + input bar) as a
                        // region the global speech capsule must not cover.
                        .capsuleProtectedFrame("inputBar")
                        // [FIX-261025-25] Parts of the composer measure how far
                        // below the stack's top they sit, for their caps.
                        .coordinateSpace(name: ComposerRoom.stackSpace)
                        // [UI-261025-04] In the vertical bar its bottom item
                        // (read replies) is the system's, pinned near the
                        // window's bottom edge, and the composer's button row
                        // sat a line above it. With the keyboard down the
                        // composer moves down so the two rows share a centre;
                        // with it up the composer rides the keyboard as before.
                        // [UI-261025-06] verticalBarComposerOffset: also in voice mode.
                        .offset(y: verticalBarComposerOffset)
                        .animation(.easeInOut(duration: 0.2), value: verticalBarComposerOffset)
                        // [T-p1-delegate-task] Hosted on the stable VStack, not on
                        // the capsule itself: the capsule unmounts the moment the
                        // helper finishes, which would yank an open sheet away.
                        // [T-agent-transcript-halfsheet] Same resizable sheet as
                        // the tool-sheet route, so the transcript looks and
                        // behaves the same whichever way it was opened. This
                        // route now serves only openers that have no tool sheet
                        // of their own (notification tap, intent, debug RPC);
                        // opening from a tool sheet stacks on that sheet instead.
                        .sheet(item: $helperSheetTarget) { target in
                            HelperTranscriptPage(target: target)
                                .helperTranscriptSheetStyle()
                        }
                        .sheet(item: $agentCallbackDetail) { target in
                            if target.opensScheduledTaskPage {
                                // [T-scheduled-task-detail] A scheduled task's own
                                // page: parameters, status, run history.
                                ScheduledTaskDetailView(callback: target.callback,
                                                        hostSessionId: target.hostSessionId)
                            } else {
                                // [T-agent-result-display] Same frame as any other
                                // tool result (nav bar + bottom status bar), with
                                // HelperDetailCard as the body.
                                ToolLiveSheet(toolBlocks: [target.block], initialIdx: 0, browserPool: nil)
                            }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .openAgentCallback)) { note in
                            if let block = note.userInfo?["block"] as? AssistantBlock {
                                agentCallbackDetail = AgentCallbackDetailTarget(block: block)
                                return
                            }
                            guard let cb = note.userInfo?["callback"] as? AgentCallback else { return }
                            if let sid = note.userInfo?["sessionId"] as? String, !sid.isEmpty,
                               let mine = vm.sessionId, sid != mine { return }
                            agentCallbackDetail = AgentCallbackDetailTarget(callback: cb, hostSessionId: vm.sessionId)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .openHelperSheet)) { note in
                            guard let childId = note.userInfo?["childSessionId"] as? String else { return }
                            if let parent = note.userInfo?["parentSessionId"] as? String, !parent.isEmpty,
                               let mine = vm.sessionId, parent != mine { return }
                            let title = (note.userInfo?["title"] as? String) ?? ""
                            helperSheetTarget = HelperSheetTarget(id: childId, title: title)
                        }
                        inputPopupOverlay
                            // [FIX-261025-06] Minus the composer's vertical-bar
                            // drop, so the popup still sits on its top edge.
                            .padding(.bottom, max(0, inputBarHeight - verticalBarComposerOffset))
                    }
                }
                // [FIX-261030-10] One container for the list and its composer
                // overlay: sort priorities only order siblings of a container.
                .accessibilityElement(children: .contain)
                // Collapse the expanded speech player on a tap anywhere in the chat
                // area. Attached as a SIMULTANEOUS TapGesture directly on the content
                // (no full-screen hit-test overlay, which blocked scrolling) so a tap
                // collapses the player while scroll/drag still work normally. The tap
                // only acts when the player is expanded; otherwise it's a no-op.
                .simultaneousGesture(
                    TapGesture().onEnded {
                        if vm.speakEnabled && vm.speechPlayerExpanded {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                vm.speechPlayerExpanded = false
                            }
                        }
                    }
                )
                .overlay(alignment: .bottomTrailing) {
                    floatingSpeechButton
                }
                .overlay {
                    // Session-loading indicator, two flavors by scenario:
                    //  • ENTERING the session (first load, nothing rendered yet)
                    //    → centered soft loading card with a gentle fade+scale
                    //    exit, replacing the abrupt bare system spinner.
                    //  • Any LATER reload (iCloud sync, compaction, stale-cache
                    //    refresh) while content is on screen → keep the small
                    //    unobtrusive spinner; the big card must never cover
                    //    content the user is already reading.
                    ZStack {
                        // Pre-load window: isLoadingSession only flips once
                        // loadSession() actually begins (onAppear → Task →
                        // repairSessionIfNeeded → loadSession), so gating the
                        // card on it alone left a blank screen for that gap.
                        // Treat "real session, nothing loaded yet" as loading
                        // from the very first frame of the push.
                        let enteringUnloaded = sessionId != nil
                            && vm.messages.isEmpty
                            && !vm.hasCompletedInitialLoad
                        // [PERF-261103-01] Messages loaded is not messages
                        // shown. The first fill waits for the push to end
                        // (FIX-261102-19) and then measures the list, so the
                        // dots used to go as soon as `vm.messages` filled and
                        // left a blank page for that time: on every reopen of
                        // a cached chat (~1.1 s on the iPhone VM, a 463-
                        // message window) and on a cold open whose load beat
                        // the push. They stay until the list reports rows.
                        // [FIX-261104-14] A reopen (messages cached) shows
                        // them only once its fill has run 300 ms without rows:
                        // waiting out the push is not a reload.
                        let awaitingList = sessionId != nil
                            && !vm.messages.isEmpty
                            && listFilledSessionId != (vm.sessionId ?? "nil-session")
                            && SessionLoadingDots.reopenMayShow(
                                sid: vm.sessionId ?? "nil-session",
                                openedWithMessagesSid: cached.openedWithMessagesSid,
                                dueSid: reopenDotsDueSessionId)
                        if ((vm.isLoadingSession || enteringUnloaded) && vm.messages.isEmpty) || awaitingList {
                            // Entering: nothing rendered yet — show the dots.
                            // In-place reloads with content on screen (iCloud
                            // sync fetch → reloadMessagesFromDB → loadSession
                            // right after entry is the common case) show NO
                            // overlay at all: the content stays visible and
                            // interactive, and a centered gray "…" right after
                            // the blue entry dots read as a glitch, not
                            // feedback (user report 2026-07-06).
                            SessionLoadingCard()
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                                .accessibilityIdentifier("sessionLoadingCard")
                        }
                    }
                    .animation(.easeOut(duration: 0.28), value: vm.isLoadingSession)
                    .allowsHitTesting(false)
                    .onAppear { armListFillFallback() }
                    .onChange(of: vm.messages.isEmpty) { _ in armListFillFallback() }
                    .onChange(of: vm.isLoadingSession) { loading in
                        if loading { armReopenDots(vm.sessionId ?? "nil-session") }
                    }
                }
                .overlay {
                    SessionLockGateOverlay(sessionId: vm.sessionId)
                }
                .onChange(of: vm.isLoadingSession) { newValue in
                    // [FIX-261030-10] Entered chat loaded: VoiceOver to the
                    // composer. `hasCompletedInitialLoad` is not published;
                    // it flips together with this one.
                    if !newValue, vm.hasCompletedInitialLoad, composerVoiceOverFocusPending {
                        composerVoiceOverFocusPending = false
                        ComposerVoiceOverFocus.request(sessionId: vm.sessionId)
                    }
                    // [SpinnerTrace] Every transition of the
                    // session-loading overlay logged, so we can confirm
                    // whether a center-spinner report corresponds to
                    // this overlay or some other ProgressView in the
                    // chat.
                    minisLogger.warning("[SpinnerTrace] isLoadingSession → \(newValue) sid=\(vm.sessionId?.prefix(8) ?? "nil") msgs=\(vm.messages.count)")
                }

            // Full-screen kernel boot overlay
            kernelBootOverlay
        })
        .background(ChatColors.background)
        .onDrop(of: [.image, .movie, .fileURL, .data], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .background(Color.accentColor.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 16)))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.chatSessionId, vm.sessionId)
        .modifier(NavBarStyleModifier(topSafeAreaInset: $topSafeAreaInset))
        // [T-scheduled-banner] Next run of this chat's scheduled task, pinned
        // under the navigation bar. Outside NavBarStyleModifier on purpose:
        // on iOS 26 that modifier lets the content run up behind the bar, so
        // an inset placed inside it would sit behind the bar too (y = 0). Out
        // here the safe area's top IS the bar's bottom. The list is told the
        // banner's height (iOS 26 only; see `extraTopInset`) so it starts
        // below it. The banner observes the job registry and ticks in its own
        // view, so this body re-renders only when its height changes.
        .safeAreaInset(edge: .top, spacing: 0) {
            topBanners
                // [FEAT-261030-09] Full width even when empty (height stays
                // 0), so the overlay below gets the chat's width to place
                // its button in the scroll buttons' column.
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(height - topBannersHeight) > 0.5 { topBannersHeight = height }
                }
                // [FEAT-261030-09] "Questions waiting", right of the
                // scheduled-task capsule in the scroll buttons' column. In
                // the vertical bar it is a bar item instead.
                .overlay(alignment: .top) {
                    if !chatUsesVerticalBar {
                        PendingAskJumpSlot(sessionId: vm.sessionId, bannersHeight: topBannersHeight,
                                           maxContentWidth: maxContentWidth)
                    }
                }
        }
        .navigationBarTitleDisplayMode(.inline)
        // [FIX-261107-16] Say the bar is visible instead of leaving it to
        // SwiftUI's automatic choice. In the iPad / wide layout this page is
        // the ROOT of the detail column, and a root whose toolbar resolves to
        // nothing gets its bar hidden on a presentation event and never shown
        // again - the trap HelperSheet's transcript page pins the same way
        // (T-agent-transcript-navbar-lost). A pushed chat shows it anyway.
        .toolbar(.visible, for: .navigationBar)
        // [T-ios-navbar-toolbar-host] The ENTIRE toolbar now lives inside an
        // equatable-gated host child. Root cause of the mid-streaming "..."
        // menu refresh (4th attempt, this one from instrumentation): with
        // .toolbar attached on this (per-token re-evaluated) chain, the
        // ToolbarContent builder itself re-ran on EVERY streaming tick
        // (NavbarEval toolbarPass=34/stream) and handed the bridge a brand-new
        // ToolbarContent value each time — which it re-pushed to the
        // UINavigationItem, refreshing the OPEN UIMenu, even while both inner
        // Equatable gates provably held (titleEval=3, menuEval=2). Hosting the
        // toolbar in a child whose body is gated on the displayed inputs means
        // the builder simply never re-runs during a stream: no new
        // ToolbarContent, nothing to re-push, and the native SwiftUI Menu
        // (with the system's round Liquid-Glass chrome) can stay.
        // .equatable() is MANDATORY here, not an optimization hint: device
        // instrumentation (2026-07-17 23:53, == FALSE count 0 while
        // hostEval == toolbarPass) proved SwiftUI does NOT consult a plain
        // Equatable conformance for this generic closure-holding view in the
        // .background position — the gate silently never engaged. EquatableView
        // wrapping is the only guaranteed path to ==.
        .background(
            ChatToolbarHost(key: chatToolbarKey,
                            trailingCollapsed: ChatNavMenuBarItem.isEnabled && !navMenuFallbackShown, title: {
                chatNavPrincipalContent
            }, trailing: {
                trailingMenu
            })
            .equatable()
        )
        // [T-ios-navbar-menu-baritem] Outside the equatable host on purpose:
        // its update pass is what refreshes the menu's action closures.
        .background(navBarMenuInstaller)
        // [UI-261025-03] iPhone Duo's vertical bar: the scroll jumps and read
        // replies as the column's bottom group (nothing outside it).
        .background(chatVerticalBarItems)
        .background(VerticalBarProbe(usesVerticalBar: $chatUsesVerticalBar))
        // [FEAT-261108-03 G5] The minimized floating bubble's slot in the bar.
        .background(FloatingVerticalBarReporter(key: chatVerticalBarKey, visible: isChatViewVisible))
        .onChange(of: chatUsesVerticalBar) { owns in
            SpeechCapsulePlacement.shared.setBarOwnsControls(owns, owner: "chat")
        }
        .onDisappear { SpeechCapsulePlacement.shared.setBarOwnsControls(false, owner: "chat") }
        .sheet(item: $titlePillEditSession) { session in
            SessionEditSheet(session: session) { newTitle, newCategory in
                Task {
                    await ChatStore.shared.updateSessionTitle(session.id, title: newTitle, category: newCategory)
                    refreshTitlePillSession()
                }
                titlePillEditSession = nil
            }
        }
        .alert(AppLocalized("Force Pull Messages"), isPresented: $showForcePullConfirm) {
            Button(AppLocalized("Pull from iCloud"), role: .destructive) {
                runForcePull()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("This will delete all local messages for this chat and re-download them from iCloud. Local changes that haven't synced yet will be lost. Continue?"))
        }
        // [T-ios-json-open-provider-import-prompt] Shared/opened Provider-export
        // JSON: let the user choose import-as-provider vs add-as-attachment.
        // Extracted into a single modifier so the body's type-check stays cheap.
        .modifier(ProviderImportPromptModifier(
            pending: $pendingProviderImport,
            result: $providerImportResult,
            onImport: { json in configStore.importInstanceJSON(json) },
            onAttach: { url in vm.addFileAttachment(from: url) }
        ))
        .overlay(alignment: .top) {
            if let msg = forcePullToast {
                Text(msg)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.accentColor, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3), value: forcePullToast)
        // [T-browser-download-ux-v2] Downloads panel opened from the floating
        // download button (mounted next to the scroll buttons, see
        // downloadFloatingButton). Completed rows jump to the file browser
        // located at the downloaded file in the session workspace.
        .sheet(isPresented: $showDownloadsPanel) {
            BrowserDownloadPanelSheet(sessionId: vm.sessionId ?? "") { filename in
                showDownloadsPanel = false
                locateDownloadTarget = DownloadLocateTarget(filename: filename)
            }
        }
        .sheet(item: $browseMinisFolder) { target in
            NavigationStack {
                FileBrowserView(rootPath: target.root, initialPath: target.folder, rootLabel: target.label)
            }
        }
        .sheet(item: $locateDownloadTarget) { target in
            if let sid = vm.sessionId {
                NavigationStack {
                    FileBrowserView(
                        rootPath: AIChatViewModel.minisWorkspacePersistentDir(for: sid),
                        rootLabel: "/var/minis/workspace",
                        highlightFileName: target.filename
                    )
                }
            }
        }
        .alert("Enhanced Cache", isPresented: $showEnhancedCacheAlert) {
            Button("Enable") { [vm] in
                UserDefaults.standard.set(true, forKey: "enhancedCacheConfirmed")
                vm.enhancedCacheEnabled = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enhanced cache extends the cache TTL from 5 minutes to 1 hour. Cache writes cost more (2x vs 1.25x base price), but cache reads remain cheap (0.1x). Recommended for long coding sessions where request gaps may exceed 5 minutes.")
        }
        // [FIX-261020-13] The alerts below keep their bindings and actions in
        // the AlertModifier that this body stores; every closure there
        // captures `[vm]` (or a projected Binding), never `self`. The 1.16(5)
        // crash on iOS 16.0.1 faulted inside `destroy for AlertModifier` of
        // "Context Full", right after releasing its `isPresented` location,
        // whose get / set closures held AIChatView copies.
        .alert(AppLocalized("Context Near Capacity"), isPresented: Binding(get: { [vm] in vm.showCompactBeforeSendPrompt }, set: { [vm] in vm.showCompactBeforeSendPrompt = $0 })) {
            Button(AppLocalized("Compact & Send")) { [vm] in
                vm.compactAndSend()
            }
            // [T-chat-auto-compact-opt-in] One-tap opt-in: compact now AND
            // remember (globally, UserDefaults "autoCompactOnThreshold") to
            // auto-compact without prompting whenever the threshold fires in
            // future conversations.
            Button(AppLocalized("Compact & Enable Auto-Compact")) { [vm] in
                vm.autoCompactEnabled = true
                vm.compactAndSend()
            }
            Button(AppLocalized("Cancel"), role: .cancel) { [vm] in
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(AppLocalized("Conversation context is nearly full. Compact the history to free up space before sending. Enabling auto-compact will do this automatically from now on."))
        }
        .alert(AppLocalized("Context Full"), isPresented: Binding(get: { [vm] in vm.showContextExhaustedPrompt }, set: { [vm] in vm.showContextExhaustedPrompt = $0 })) {
            Button(AppLocalized("New Session")) { [vm] in
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(AppLocalized("Clear Chat"), role: .destructive) { [vm] in
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                vm.clearChat()
            }
            Button(AppLocalized("Cancel"), role: .cancel) { [vm] in
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(AppLocalized("The conversation context has reached its limit. Start a new session or clear the chat to continue."))
        }
        // [T-new-chat-menu-entry] Streaming guard for the "…" menu's New Chat:
        // confirm → stop the running task, then create; cancel → stay put.
        // [T-stop-scope] With sub agents or scheduled tasks running too, the
        // same choice as the composer's Stop: what keeps running reports
        // back to this chat, not the new one.
        .alert(AppLocalized("Task Running"), isPresented: $showNewChatStopConfirm) {
            if newChatStopHasBackground {
                Button(AppLocalized("Stop Current Turn & New Chat")) { [vm] in
                    vm.stopByUser(scope: .currentTurn)
                    NotificationCenter.default.post(name: .newChatRequested, object: nil)
                }
            }
            Button(newChatStopHasBackground ? AppLocalized("Stop Everything & New Chat") : AppLocalized("Stop & New Chat"), role: .destructive) { [vm] in
                vm.stopByUser()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(newChatStopHasBackground
                 ? AppLocalized("A task is running in this chat, and so are sub agents or scheduled tasks. Choose what to stop. Anything left running reports back to this chat.")
                 : AppLocalized("A task is running in this chat. Starting a new chat will stop it."))
        }
        .alert(AppLocalized("Clear Chat"), isPresented: $showClearChatConfirm) {
            Button(AppLocalized("Clear"), role: .destructive) { [vm] in vm.clearChat() }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("All messages in this session will be permanently deleted."))
        }
        // Bridge VM's slash-command "/clear" request into the local @State that
        // drives the confirmation alert above, so the menu and slash-command
        // entry points share one alert instance.
        .onChange(of: vm.clearChatConfirmRequested) { requested in
            if requested {
                showClearChatConfirm = true
                vm.clearChatConfirmRequested = false
            }
        }
        .alert(AppLocalized("Compact Above"), isPresented: Self.presence($compactConfirmMessageId)) {
            Button(AppLocalized("Compact"), role: .destructive) { [vm, compactConfirmMessageId] in
                if let id = compactConfirmMessageId {
                    // [T-ios-compact-task-binding] Must go through
                    // startCompactTask, not a bare Task: an unretained task is
                    // invisible to cancel()'s `compactTask?.cancel()`, so Stop
                    // could not interrupt a long-press compaction and a hung
                    // one wedged `isCompacting` for the rest of the session.
                    vm.startCompactTask(origin: .longPress) {
                        await vm.compactBefore(id)
                    }
                }
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("Messages above this point will be compacted into a summary. To undo it later, tap the info button on the divider and choose Revert Compact."))
        }
        .offloadPermissionDialog()
        .environment(\.openMinisURL, OpenMinisURLAction { url in
            handleMinisURLTap(url)
        })
        .environment(\.openImageGallery, OpenImageGalleryAction { presentation in
            imageGallery = presentation
        })
        .fullScreenCover(item: $previewImageFile) { fileURL in
            MinisImageFilePreviewView(fileURL: fileURL)
        }
        .alert(
            AppLocalized("File Not Found"),
            isPresented: Self.presence($missingMinisFileName),
            presenting: missingMinisFileName
        ) { _ in
            Button(AppLocalized("OK"), role: .cancel) { [missing = $missingMinisFileName] in missing.wrappedValue = nil }
        } message: { name in
            Text(AppLocalized("\(name) is unavailable. It may have been deleted or not yet synced from iCloud."))
        }
        .fullScreenCover(item: $imageGallery) { presentation in
            MessageImageGallery(items: presentation.items, startIndex: presentation.startIndex)
        }
        .onReceive(NotificationCenter.default.publisher(for: MarkdownImageTapRouter.tappedNotification)) { note in
            handleMarkdownImageTap(note)
        }
        .modifier(DismissImmersiveCoversListener(onDismiss: dismissAllOwnedImmersiveCovers))
        .onReceive(vm.requestComposerFocusSignal) {
            // VM fires this after filling the composer programmatically
            // (e.g. /skill tap) so the keyboard pops up immediately and
            // the user can keep typing without an extra tap on the field.
            inputFocused = true
        }
        .modifier(ChatInputAppendListener(vm: vm, inputFocused: $inputFocused))
        .modifier(RerunFromToolBlockListener(vm: vm))
        .modifier(ChatSearchHostModifier(search: vm.chatSearch, isActive: $isChatSearchActive,
                                         inputFocused: $inputFocused))
        .fullScreenCover(item: $previewVideoFile) { fileURL in
            MinisVideoFullscreenPlayer(fileURL: fileURL)
        }
        .sheet(item: $previewAudioFile) { fileURL in
            MinisAudioPreviewView(fileURL: fileURL)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        }
        .sheet(item: $previewTextFile) { fileURL in
            MinisTextPreviewView(fileURL: fileURL)
        }
        .sheet(item: $previewMarkdownFile) { fileURL in
            MinisMarkdownPreviewView(fileURL: fileURL, sessionId: vm.sessionId)
        }
        // [T-ios-office-preview-toolbar] Documents (pdf/docx/xlsx/…) present
        // QuickLook itself, full screen - never a QLPreviewController inside a
        // .sheet, which installs none of its system chrome (Done, share,
        // markup). [FEAT-261108-03 G12] FloatingQuickLookController, presented
        // by presentDocumentPreview, adds the Floating Window button that the
        // .quickLookPreview modifier used before could not take.
        .sheet(item: $shareFile) { fileURL in
            MinisShareSheet(url: fileURL)
        }
        .sheet(item: $safariURL) { url in
            MinisLinkPreviewView(url: url, browserPool: vm.browserTabPool, onExpand: { _ in
                let targetURL = url
                safariURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        // Auto-present the in-app preview when a shell tool's stdout emits
        // an OSC MinisOpenURL marker (via /usr/local/bin/minis-open).
        //
        // Dispatch by scheme:
        //  - http/https/about: in-chat WKWebView preview. ToolLiveSheet
        //    observes the same broker and takes priority for web URLs when
        //    it is on top (broker.toolSheetVisible).
        //  - minis://...: chat-resource file preview (image/markdown/html/
        //    pdf/...). Routed through handleMinisURLTap which already
        //    picks the right sheet by extension. Always dispatched here
        //    because ToolLiveSheet cannot host fullscreen file previews.
        //
        // `.dropFirst()` skips the current value that `@Published` delivers
        // to new subscribers on first attach — without it, a chat view
        // created after a previous OSC capture would re-present a stale URL.
        //
        // [FEAT-261108-03] The broker only publishes URLs of the chat on
        // screen (or of the terminal, which has no chat); a URL from another
        // chat waits for that chat (presentDeferredMinisOpenURLs on appear).
        .onReceive(MinisOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            let broker = MinisOpenURLBroker.shared
            if MinisOpenURLBroker.isWebScheme(url.scheme) {
                // Skip when a topmost host wants to present the web preview
                // itself: ToolLiveSheet (`toolSheetVisible`) or the
                // full-screen iSH terminal (`terminalVisible`). Otherwise
                // our sheet fights their presentation and the terminal's
                // fullScreenCover gets dismissed mid-animation.
                guard !broker.toolSheetVisible, !broker.terminalVisible else { return }
            }
            let owner = broker.pendingOwnerSessionId
            let float = broker.pendingFloat
            broker.consume()
            if let owner, owner != vm.sessionId {
                // The chat on screen changed under the URL: keep it for its own.
                broker.offer(url, ownerSessionId: owner, float: float, activeSessionId: nil)
                return
            }
            presentMinisOpenURL(url, float: float)
        }
        .sheet(item: $previewHTMLFile) { fileURL in
            MinisHTMLPreviewView(fileURL: fileURL, onExpand: { _ in
                let targetURL = fileURL
                previewHTMLFile = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        .fullScreenCover(item: $fullBrowserURL) { url in
            // [FIX-261102-06] From the URL, not from a @State set just before
            // the cover: only this closure read it, so body never depended on
            // it and the first presentation got the stale false. A local page
            // then lost its file access settings, and ES modules, blocked
            // from file://, never ran: the page stood on its static HTML.
            let wasLocal = url.isFileURL
            MinisSafariView(url: url, localFile: wasLocal, onCollapse: {
                fullBrowserURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if wasLocal {
                        previewHTMLFile = url
                    } else {
                        safariURL = url
                    }
                }
            })
        }
        .sheet(isPresented: $showFileBrowser) {
            NavigationStack {
                let base = RootfsManager.shared.dataPath
                FileBrowserView(rootPath: base, initialPath: base.appendingPathComponent("var/minis"), rootLabel: "/")
            }
        }
        .sheet(isPresented: $showBrowserSheet, onDismiss: {
            // [UI-261020-03] Closing the browser after a takeover hands control
            // back. Nothing resumed the paused agent loop on this path before,
            // so a takeover from here left the run parked until Stop.
            if vm.browserTakeoverActive { vm.resumeFromBrowserTakeover() }
        }) {
            BrowserSheetView(pool: vm.browserTabPool,
                             isTakeoverActive: vm.browserTakeoverActive,
                             onTakeover: { vm.browserTakeoverActive = true },
                             onHandBack: {
                                 vm.resumeFromBrowserTakeover()
                                 showBrowserSheet = false
                             })
        }
        .sheet(isPresented: $showModelPicker) {
            NavigationStack {
                // [INV-261108-02 round 3] Never creates a session: on a chat
                // without one the pick is kept on the draft (or bound to the
                // session a send is creating right now).
                SessionModelPicker(sessionId: vm.sessionId,
                                   existingSessionId: { await vm.existingOrPendingSessionId() },
                                   onDraftChoice: { vm.chooseModelForDraft($0) },
                                   draftGroupId: vm.initialGroupId, draftEntryId: vm.draftEntryId)
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showTokenUsage) {
            TokenUsageSheet(vm: cached.vm)
                .presentationDetents([.fraction(0.8), .large])
        }
        .sheet(item: $shareRequest) { request in
            ChatShareSelectionView(request: request)
        }
        // [T-multi-select-share] debug.chatShare.openPicker opens the picker as a
        // long-press "Share Chat…" would (only the DEBUG RPC posts this).
        .onReceive(NotificationCenter.default.publisher(for: .chatShareDebugOpen)) { note in
            guard let target = note.object as? (sessionId: String, messageId: UUID),
                  target.sessionId == vm.sessionId else { return }
            openSharePicker(selecting: target.messageId)
        }
        .sheet(isPresented: $showSessionSkills) {
            // Pass the real id (nil for a draft) plus an ensure-session closure
            // so a pre-first-message toggle binds its override to the session
            // the chat will actually persist under, instead of the "" phantom
            // key (T-ios-session-skill-override-init-timing).
            SessionSkillsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId(reason: .skillToggle)
            }
        }
        .sheet(isPresented: $showSessionMCPs) {
            SessionMCPsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId(reason: .mcpToggle)
            }
        }
        .sheet(isPresented: $showSessionMemory) {
            SessionMemoryView(vm: cached.vm)
        }
        .sheet(isPresented: $showMoveToSheet) {
            // [T-ios-moveto-seed] Seed the picker with the last list the
            // sidebar loaded. Read synchronously here because ViewModelCache is
            // @MainActor and so is this body — no actor hop, no await, so the
            // sheet has rows to draw on its very first frame. Its `.task` still
            // runs and replaces them with the authoritative query.
            MoveToSessionSheet(currentSessionId: vm.sessionId,
                               initialSessions: ViewModelCache.recentSessionsSeed) { targetId in
                // [T-ios-moveto-transfer-race] Stash bound to the target, so
                // only that session can consume it.
                let movedText = vm.inputText
                let movedAttachments = vm.attachments
                let stash = ViewModelCache.PendingTransfer(
                    targetId: targetId,
                    inputText: movedText,
                    attachments: movedAttachments
                )
                ViewModelCache.pendingTransfer = stash
                // Clear the source composer optimistically so the move reads as
                // instant, but keep a copy: if the target never consumes the
                // stash (navigation swallowed, wrong session opened), restore it
                // here rather than letting the user's content vanish. Attachment
                // files are NOT deleted on this path — both the stash and this
                // restore reference the same cacheURLs.
                vm.inputText = ""
                vm.attachments.removeAll()
                // The share content is no longer here — reset the flag that
                // gates the "Move to…" pill. Currently `hasMovableShareContent`
                // hides the pill anyway now the composer is empty, so this is
                // not user-visible, but leaving it true is a latent trap for
                // anything else that reads it.
                hasInjectedShareContent = false
                DispatchQueue.main.asyncAfter(deadline: .now() + ViewModelCache.PendingTransfer.staleAfter) {
                    // Match the exact stash we staged, not just its target: a
                    // second move to the same target within the stale window
                    // replaces the slot, and this timer must not restore that
                    // newer content out from under it.
                    guard let stranded = ViewModelCache.pendingTransfer,
                          stranded.targetId == targetId,
                          stranded.createdAt == stash.createdAt else { return }
                    // Still sitting in the slot → nobody consumed it.
                    ViewModelCache.pendingTransfer = nil
                    minisLogger.info("[MoveTo] Transfer to \(targetId) was never consumed — restoring content to source session")
                    if vm.inputText.isEmpty {
                        vm.inputText = movedText
                    } else if !movedText.isEmpty {
                        vm.inputText += "\n" + movedText
                    }
                    vm.attachments.append(contentsOf: movedAttachments)
                }
                // Dismiss keyboard first so it doesn't linger during transition
                inputFocused = false
                // Post navigation after sheet dismiss animation completes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NotificationCenter.default.post(
                        name: .moveInputToSession,
                        object: nil,
                        userInfo: ["targetId": targetId]
                    )
                }
            }
        }
        .fullScreenCover(isPresented: $showTerminal) {
            terminalInitCommand = nil
            // [FIX-261107-16] Closing the terminal could leave the chat with no
            // title and no top buttons (TestFlight report: open the terminal,
            // tap anything in it, close it). Run the toolbar builder once more
            // now the cover is gone, so a dropped registration is restored.
            toolbarOverlayCloseEpoch &+= 1
        } content: {
            NavigationStack {
                ISHTerminalView(sessionId: vm.sessionId, showCloseButton: true, initCommand: terminalInitCommand)
                    .onAppear {
                        if let sid = vm.sessionId {
                            minisLogger.info("🔍MOUNT Terminal onAppear — re-mounting minis for session \(sid)")
                            vm.mountMinis(for: sid)
                        } else {
                            minisLogger.info("🔍MOUNT Terminal onAppear — no sessionId, skipping mount")
                        }
                    }
            }
        }
        .fullScreenCover(isPresented: $showCamera, onDismiss: {
            minisLogger.info("[QuickAction] fullScreenCover(camera) onDismiss showCamera=\(showCamera)")
        }) {
            // AnyView erases the camera sheet's view tree from the
            // outer body's generic chain. Without it, AIChatView.body's
            // mangled type pushes Swift's runtime type decoder past its
            // recursion limit on cold launch via the share/quick-action
            // path — SIGSEGV in __swift_instantiateConcreteTypeFromMangledNameV2
            // with `attachmentMenuButton.getter` at the stack top (a
            // bystander; whichever leaf the decoder reached when the
            // stack ran out gets named). Same class of crash as the
            // 2026-04-17 `inputBar.getter` blow-up — the
            // `.observingQuickActions(modifier:)` modifier added by
            // T-quick-action-workflow tipped a chain that was already
            // sitting at the threshold. AnyView here is the minimal,
            // surgical cut: it sinks the largest closure in this
            // modifier (CameraPicker + .ignoresSafeArea + .onAppear)
            // into an erased subtree so the outer body type stays
            // demangle-able. Keep until the body is structurally split
            // into separate View structs (v1.10 follow-up).
            AnyView(
                CameraPicker { image in
                    minisLogger.info("[QuickAction] CameraPicker onCapture size=\(Int(image.size.width))x\(Int(image.size.height))")
                    vm.addImageAttachment(image)
                }
                .ignoresSafeArea()
                .onAppear {
                    minisLogger.info("[QuickAction] fullScreenCover(camera) content onAppear — notifying workflow")
                    QuickActionWorkflow.shared.markCoverPresented()
                }
            )
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems,
                      maxSelectionCount: 50, matching: .any(of: [.images, .videos]))
        .onChange(of: selectedPhotoItems) { items in
            guard !items.isEmpty else { return }
            // [T-ios-photo-pick-placeholder] 1) Insert a loading placeholder chip
            // for every picked item RIGHT NOW (one main-actor batch update), so the
            // user immediately sees how many they picked instead of watching photos
            // trickle in one-by-one. 2) Load all of them CONCURRENTLY via a
            // TaskGroup. 3) Resolve each placeholder in place as its bytes arrive
            // (success → real thumbnail, failure → error chip). The send button is
            // gated on `hasLoadingAttachments` until every item settles.
            let kinds = items.map { item -> InputAttachment.Kind in
                item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) ? .video : .image
            }
            let placeholderIDs = vm.addLoadingPlaceholders(kinds: kinds)

            // Snapshot per-item metadata synchronously (PHAsset fetch + UTI) so the
            // concurrent loaders don't touch SwiftUI state or PhotosUI mid-flight.
            struct PickJob { let id: UUID; let item: PhotosPickerItem; let isVideo: Bool; let ext: String?; let date: Date? }
            let jobs: [PickJob] = zip(placeholderIDs, items).map { pid, item in
                let isVideo = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                var assetDate: Date?
                if let aid = item.itemIdentifier,
                   let asset = PHAsset.fetchAssets(withLocalIdentifiers: [aid], options: nil).firstObject {
                    assetDate = asset.creationDate
                }
                let ext = item.supportedContentTypes
                    .first(where: { $0.conforms(to: .image) })?
                    .preferredFilenameExtension
                return PickJob(id: pid, item: item, isVideo: isVideo, ext: ext, date: assetDate)
            }
            selectedPhotoItems = []

            Task {
                await withTaskGroup(of: Void.self) { group in
                    for job in jobs {
                        group.addTask {
                            if job.isVideo {
                                if let videoURL = try? await job.item.loadTransferable(type: VideoFileTransferable.self) {
                                    await MainActor.run {
                                        vm.finalizeVideoPlaceholder(id: job.id, from: videoURL.url, originalDate: job.date)
                                    }
                                } else {
                                    await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                                }
                            } else if let data = try? await job.item.loadTransferable(type: Data.self) {
                                // Preserve original encoded bytes (PNG transparency,
                                // HEIC, animated GIFs, EXIF) — written verbatim.
                                await MainActor.run {
                                    vm.finalizeImagePlaceholder(id: job.id, data: data, fileExtension: job.ext, originalDate: job.date)
                                }
                            } else {
                                await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                            }
                        }
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showDocumentPicker,
            allowedContentTypes: [.image, .pdf, .plainText, .json, .sourceCode, .presentation, .spreadsheet, .data],
            allowsMultipleSelection: true
        ) { [vm] result in
            // [INV-261022-05] `[vm]`, not `self`: see the .onReceive pair below.
            switch result {
            case .success(let urls):
                for url in urls {
                    vm.addFileAttachment(from: url)
                }
            case .failure(let error):
                minisLogger.error("File import failed: \(error.localizedDescription)")
            }
        }
        // [T-minisurl-wrong-active-session] A draft opened from the UI has
        // sessionId nil at onAppear; when send() creates the real session,
        // adopt it as the frontmost one here — this view being mounted IS the
        // "user is looking at it" signal that ensureSessionReturningId (also
        // reachable from RPC/share/intents) can no longer provide.
        // [INV-261022-05] These write through the projected Bindings and the
        // importer above captures `[vm]`, so none of them holds an AIChatView
        // copy. 1.16(8) on iOS 16.6 crashed twice on the main thread in SwiftUI
        // `destroy for SubscriptionView` -> `destroy for ModifiedContent` ->
        // a closure context holding an AIChatView copy, faulting on the
        // released `keepAwakeThisChat` box - the iOS 16 stale-copy UAF of
        // FIX-261020-13.
        .onReceive(AlwaysOnController.shared.$visibleEffective.removeDuplicates()) { [keepAwake = $keepAwakeThisChat] in
            keepAwake.wrappedValue = $0
        }
        .onReceive(AlwaysOnController.shared.$visibleScreenSaverNow.removeDuplicates()) { [screenSaverNow = $screenSaverNowThisChat] in
            screenSaverNow.wrappedValue = $0
        }
        .onChange(of: vm.sessionId) { newId in
            if let newId { AIChatViewModel.activeSessionId = newId }
            // [T-always-on] Draft → real id on the first send: keep the chat's
            // Always On override and its place as the chat on screen.
            if let newId, isChatViewVisible {
                AlwaysOnController.shared.chatKeyChanged(from: vm.draftId, to: newId)
                // [FEAT-261108-03] The draft's floating windows move to the real id.
                if !isReadOnly { FloatingWindowStore.shared.chatKeyChanged(from: vm.draftId, to: newId) }
            }
        }
        .onAppear {
            wireComposerActions()
            // [T-unread-dot-while-viewing] This chat is on screen: its finish
            // must not raise the list's red dot, and a dot raised while a page
            // was pushed over it is read now that the user is back.
            vm.chatOnScreenCount += 1
            if let sid = vm.sessionId {
                SessionBadgeStore.shared.remove(.unread, for: sid)
            }
            // [OpenMinis#433] Back on screen with a page popped off it: this
            // new chat is in use again, so no other new chat may take it.
            ViewModelCache.shared.unparkNewChat(vm)
            // [T-always-on] This is the chat on screen now.
            AlwaysOnController.shared.chatAppeared(key: vm.sessionId ?? vm.draftId)
            let sinceInit = (CFAbsoluteTimeGetCurrent() - AIChatViewModel.onAppearTimestamp) * 1000
            minisLogger.info("[SessionLoad] onAppear T+\(String(format: "%.0f", sinceInit))ms isNew=\(cached.isNew) msgs=\(vm.messages.count)")
            // [T-inputbar-stale-across-reentry] Re-arm the leading-edge seed on
            // EVERY appear. AIChatView is keyed `.id(sessionId)` in ContentView,
            // so re-entering the SAME session reuses the same SwiftUI identity
            // and its @State survives — `inputBarHeight` keeps whatever (possibly
            // wrong) value it last held, and because `didSeedInputBarHeight` is
            // still true the synchronous seed never re-fires. If the composer's
            // geometry doesn't change on re-entry, onGeometryChange emits no new
            // callback either, so nothing ever reconciles it: a too-tall height
            // survives indefinitely across re-renders. Clearing the flag makes
            // the next (guaranteed) geometry callback re-seed authoritatively.
            didSeedInputBarHeight = false
            inputBarHeightDebounce?.cancel()
            inputBarHeightDebounce = nil
            AppLogger(category: "InputBarLayout").info("inputBarHeight re-arm seed on appear (was \(inputBarHeight))")
            vm.sessionId = sessionId
            vm.draftId = draftId
            vm.remoteDeviceId = remoteDeviceId
            vm.initialGroupId = initialGroupId
            // [FEAT-261108-03] Floating windows show only for the chat on
            // screen; a remote chat has none (its previews stay sheets).
            FloatingWindowStore.shared.chatAppeared(key: isReadOnly ? nil : (vm.sessionId ?? vm.draftId))
            if !isReadOnly, let sessionId { presentDeferredMinisOpenURLs(for: sessionId) }
            // Snapshot total session count once so the New-Chat onboarding
            // grid only appears for first-time users (no prior sessions).
            // [T-ios-session-coldload-listsessions-block] Use the bare
            // COUNT(*) query, NOT listSessions().count — the latter ran 4
            // un-indexable parts_json LIKE subqueries per session (~0.5s cold
            // on a 100k-message DB) and, on the serialized ChatStore actor,
            // head-of-line-blocked the loadSession() dispatched below, which
            // was the reported ~3s cold-open stall. The comment used to claim
            // "single SQLite COUNT" — now the code actually does one.
            if totalSessionCount == nil {
                Task.detached(priority: .utility) {
                    let count = await ChatStore.shared.sessionCount()
                    await MainActor.run { totalSessionCount = count }
                }
            }
            // [T-minisurl-wrong-active-session] This view (plus the onChange
            // below) is the ONLY writer of activeSessionId: the global means
            // "session whose chat UI is frontmost", and relative minis://
            // resolution depends on it. Background flows (RPC, share, sync)
            // used to write it from loadSession()/ensureSessionReturningId()
            // and steal resolution out from under the visible session.
            if let sessionId { AIChatViewModel.activeSessionId = sessionId }
            vm.ensureKernelBooted()
            // [FIX-261030-10] A chat just entered (fresh view model) or a new
            // chat: hand VoiceOver to the composer - a new chat at once, an
            // existing one when its messages have loaded. Not when a page
            // pushed over this chat pops back, which keeps the cached model.
            if sessionId == nil {
                if cached.isNew { ComposerVoiceOverFocus.request(sessionId: nil) }
            } else if cached.isNew {
                if vm.hasCompletedInitialLoad {
                    ComposerVoiceOverFocus.request(sessionId: sessionId)
                } else {
                    composerVoiceOverFocusPending = true
                }
            }
            if let sessionId {
                if cached.isNew || (vm.messages.isEmpty && !vm.isLoadingSession) {
                    // Load session if: (a) VM is freshly created, or (b) cache hit but messages
                    // are empty — this can happen on iOS 16 where NavigationStack may recreate
                    // @StateObject unexpectedly, causing isNew=false but an empty VM.
                    minisLogger.info("🔄SESSION AIChatView.onAppear loading session \(sessionId) isNew=\(cached.isNew) msgs=\(vm.messages.count)")
                    // [T-ios-session-coldload-listsessions-block] .userInitiated
                    // so the actual session-open work wins the serialized
                    // ChatStore actor queue over background sidebar-refresh
                    // listSessions() scans that would otherwise starve it.
                    Task(priority: .userInitiated) {
                        // Phase A: auto-repair any sortOrder / legacy marker anomalies
                        // before loading. Cheap no-op if the session is healthy.
                        _ = await ChatStore.shared.repairSessionIfNeeded(sessionId: sessionId)
                        await vm.loadSession()
                    }
                } else if vm.messages.isEmpty && vm.isLoadingSession {
                    // iOS 16 edge case: a previous view instance started loadSession()
                    // but this view appeared before it completed. Wait for it to finish,
                    // then reload if messages are still empty (objectWillChange may have
                    // fired between old and new CachedViewModel subscriptions).
                    minisLogger.info("🔄SESSION AIChatView.onAppear WAITING for in-flight load session=\(sessionId)")
                    Task {
                        // Wait for the in-flight load to complete (poll at short intervals)
                        for _ in 0..<20 {
                            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                            if !vm.isLoadingSession { break }
                        }
                        // If messages are still empty after the load completed, retry
                        if vm.messages.isEmpty && !vm.isLoadingSession {
                            minisLogger.warning("🔄SESSION AIChatView.onAppear RETRY load — messages still empty after in-flight load for \(sessionId)")
                            await vm.loadSession()
                        }
                    }
                } else {
                    let reuseStart = CFAbsoluteTimeGetCurrent()
                    minisLogger.info("🔄SESSION AIChatView.onAppear REUSING cached vm for \(sessionId) isProcessing=\(vm.isProcessing) msgs=\(vm.messages.count)")
                    // Remount minis for this session (in case another session took over)
                    vm.mountMinis(for: sessionId)
                    // While the user was off this view, an iCloud / LAN
                    // sync may have landed new messages (or applied a
                    // tombstone). reloadMessagesFromDB internally compares
                    // SQLite count + max(sort_order) + (id, sort_order)
                    // hash against the VM's last-known baseline and only
                    // re-renders on diff. Skip when isProcessing — the
                    // active stream owns messages right now and a reload
                    // would clobber the in-flight assistant turn.
                    if !vm.isProcessing && !vm.isCompacting {
                        Task { @MainActor in await vm.reloadMessagesFromDB(reason: "AIChatView.onAppear-reuse") }
                    }
                    vm.consumeDeferredSnapshotIfNeeded()
                    let mountElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    // Cached VM already has messages — trigger scroll-to-bottom
                    // since isLoadingSession won't transition and its onChange won't fire.
                    if !vm.messages.isEmpty {
                        vm.forceScrollToBottom.send()
                    }
                    let totalElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    minisLogger.info("[SessionLoad] \(sessionId) — REUSE: \(String(format: "%.1f", totalElapsed))ms [mount: \(String(format: "%.1f", mountElapsed)) | msgs: \(vm.messages.count)]")
                }
            } else {
                minisLogger.info("🔄SESSION AIChatView.onAppear nil sessionId — draft mode")
                // Draft session — auto-focus input for immediate typing
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard !hasOverlayPresented, canRunDelayedComposerFocus("draft") else { return }
                    inputFocused = true
                }
            }
            minisLogger.info("[Share] AIChatView.onAppear: sessionId=\(sessionId ?? "nil") bufferVersion=\(shareCoordinator.bufferVersion) hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
            injectPendingShareIfNeeded()
            injectPendingTransferIfNeeded()
            isChatViewVisible = true
            pageLeaveLatch.markAppeared()
            // [T-crash-breadcrumbs] Which page is on screen - a hash, never the title.
            let crumbChat = "chat:" + CrashBreadcrumbs.hash8(vm.sessionId ?? vm.draftId ?? "draft")
            CrashBreadcrumbs.record("page.show", detail: crumbChat)
            CrashBreadcrumbs.setSlot("page", value: crumbChat)
            refreshTitlePillSession()
            // Notify workflow that THIS view is mounted + visible. If
            // the workflow is waiting for our session id, it will
            // transition to chatReady — our state observer below picks
            // that up and flips `showCamera`. Transient draft views
            // (sessionId=nil) won't match the workflow's target and
            // are correctly skipped.
            tryMarkWorkflowChatReady(reason: "onAppear")
        }
        .observingQuickActions(modifier: quickActionObserver)
        .onChange(of: vm.sessionId) { _ in
            refreshTitlePillSession()
        }
        // [FEAT-261108-03] Floating windows stay clear of the composer.
        .onChange(of: inputBarHeight) { height in
            if isChatViewVisible { FloatingWindowStore.shared.setComposerHeight(height) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionDidUpdate)) { note in
            guard let sid = vm.sessionId,
                  let updatedId = note.object as? String,
                  updatedId == sid else { return }
            refreshTitlePillSession()
        }
        .onChange(of: shareCoordinator.bufferVersion) { newVersion in
            // Warm start: user is already in a session when share arrives
            minisLogger.info("[Share] AIChatView.onChange(bufferVersion)=\(newVersion) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
            injectPendingShareIfNeeded()
        }
        // [T-pop-keyboard-flash-home] Release the keyboard when the pop starts
        // (back button) or commits (swipe released) — see ViewWillDisappearHook.
        // onDisappear (below) only runs once the transition has finished, so on
        // iOS 16 the keyboard slid out with the chat page and then its dismiss
        // animation played over the home list — a keyboard fragment flashing in
        // the middle of the sessions list for a moment.
        //
        // Ending editing alone was not enough (device log, iOS 16.1): the
        // `inputFocused` state stayed true, the composer's focus sync re-called
        // becomeFirstResponder mid-pop, and onDisappear then dismissed that
        // keyboard over home. So the focus STATE is cleared too, via the action
        // channel (the hook must not capture this view — see
        // ComposerActionChannel).
        //
        // [T-pop-keyboard-late-autofocus] The same moment also latches the page
        // as leaving, so a delayed composer focus that fires after the pop is
        // over (but before onDisappear) is refused instead of raising the
        // keyboard over the home screen. Cleared when the page shows again.
        .background(ViewWillDisappearHook(action: { [composerActions, pageLeaveLatch] in
            pageLeaveLatch.markLeaving()
            _ = composerActions.send(.releaseFocus)
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            if let keyWindow, keyWindow.endEditing(true) {
                AppLogger(category: "InputBarLayout").info("chat viewWillDisappear — released the keyboard before the transition")
            }
        }, onWillAppear: { [pageLeaveLatch] in
            pageLeaveLatch.markAppeared()
        }))
        .onDisappear {
            isChatViewVisible = false
            vm.chatOnScreenCount = max(0, vm.chatOnScreenCount - 1)   // [T-unread-dot-while-viewing]
            CrashBreadcrumbs.record("page.hide",
                                    detail: "chat:" + CrashBreadcrumbs.hash8(vm.sessionId ?? vm.draftId ?? "draft"))
            AlwaysOnController.shared.chatDisappeared(key: vm.sessionId ?? vm.draftId)
            FloatingWindowStore.shared.chatDisappeared(key: isReadOnly ? nil : (vm.sessionId ?? vm.draftId))
            // [T-voice-inputbar-collapse-selfheal] The health probe must not
            // outlive the view — its report would describe a composer that no
            // longer exists.
            inputBarHealthProbe?.cancel()
            inputBarHealthProbe = nil
            // [T-voice-send-lock] A send still waiting for recognition does
            // not go out behind the user's back once they have left the page;
            // the transcript stays, and they send it when they return.
            voiceVM.abandonFinishForSend(.chatLeft)
            if speechManager.state == .recording {
                speechManager.stopRecording()
            }
            // [T-inputbar-keyboard-leaks-to-home] Cut the ONLY channel by which
            // chat composer geometry can reach the HOME screen.
            //
            // `inputBarHeight` is per-view @State and only feeds the message
            // list's bottom inset — it cannot touch home. What CAN is a stranded
            // first responder: leaving the chat while the composer (or the voice
            // transcript editor) still holds focus leaves the keyboard's inset
            // reserved on the WINDOW, and SwiftUI's automatic keyboard avoidance
            // applies that window-wide. The home screen's New/Search FAB row is a
            // `.safeAreaInset(edge: .bottom)` (ContentView 1213/1326) with no
            // `.ignoresSafeArea(.keyboard)` opt-out, so it reads that inflated
            // bottom safe area and floats upward — the reported symptom. Same
            // failure class as the offscreen-WebView phantom keyboard (8232308a)
            // and the voice-editor stranded responder (4c530bf4); this closes the
            // remaining door, the chat→home transition itself.
            //
            // Blanket-disabling keyboard avoidance on the home FAB row would be
            // the wrong fix — its inline search field legitimately needs to rise
            // with the keyboard. Releasing the responder at the source is correct
            // and is a no-op when nothing is focused.
            inputFocused = false
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            if let keyWindow, keyWindow.endEditing(true) {
                AppLogger(category: "InputBarLayout").info("chat onDisappear — released a lingering first responder (would have left a phantom keyboard inset on the window)")
            }
            // [OpenMinis#433] A new chat left with unsent text keeps it, like
            // an existing session does: the next new chat for the same group
            // resumes this VM. No-op once the chat has a session id. Runs after
            // the voice cleanup above so a transcript kept there counts.
            ViewModelCache.shared.parkNewChatIfUnsent(vm, groupId: initialGroupId)
            // Capsule auto-shows whenever audio is loaded — no manual activation needed.
            minisLogger.info("🔑DRAFT AIChatView.onDisappear vm=\(vm.vmInstanceId) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") vm.sessionId=\(vm.sessionId ?? "nil") vm.isProcessing=\(vm.isProcessing)")
        }
        // [T-voice-bg-fg-gap] Structural immunity: while the voice panel is up
        // and the transcript editor is NOT open, there is no legitimate keyboard
        // in this subtree — so ignore the keyboard safe-area entirely in that
        // state. Device log 2026-07-17 12:12 showed the panel shifting from
        // y=686…778 to y=638…730 (exactly 48pt, the keyboard-accessory height)
        // during the didEnterBackground layout pass: iOS re-asserted a keyboard
        // inset while snapshotting, the app suspended before the matching hide
        // was processed, and no keyboard event fires on foreground return — the
        // zombie inset persisted and the panel floated (the reported bottom
        // gap). Ignoring the keyboard edge in this state makes ANY such stale
        // inset harmless; edit mode (edges: []) keeps normal avoidance so the
        // panel still lifts above the keyboard while editing, and text mode is
        // untouched.
        //
        // [T-ipad-floating-keyboard] Same opt-out while the iPad keyboard
        // floats: SwiftUI's avoidance still lifted the composer by a docked
        // keyboard's height, leaving an empty band under it with the keyboard
        // somewhere else on screen. One modifier for all the conditions — a
        // second, outer `.ignoresSafeArea` could not undo an inner one that
        // respects the keyboard.
        //
        // [FIX-261027-32] And for a moment after a send in the vertical bar
        // that put the keyboard away (`sendReleasedKeyboardRoom`).
        .ignoresSafeArea(
            .keyboard,
            edges: ((voiceInputActive && !voiceVM.isEditingTranscript) || keyboardUndocked
                    || sendReleasedKeyboardRoom) ? .bottom : []
        )
        // [FIX-261027-32] The composer focused again: its keyboard is coming
        // back and must be avoided, whatever the send released.
        .onChange(of: inputFocused) { focused in
            if sendReleasedKeyboardRoom,
               ComposerKeyboardRules.endKeyboardRoomRelease(inputFocused: focused, elapsed: 0) {
                sendReleasedKeyboardRoom = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard UIDevice.current.userInterfaceIdiom == .pad,
                  let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // Keyboard frames are in screen coordinates; with Stage Manager the
            // window is smaller than the screen, so compare with the screen.
            let screen = (note.object as? UIScreen)
                ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
            guard let bounds = screen?.bounds else { return }
            let undocked = KeyboardDockRules.isUndocked(keyboardFrame: frame, screenBounds: bounds)
            if undocked != keyboardUndocked {
                keyboardUndocked = undocked
                AppLogger(category: "InputBarLayout").info("[FloatingKeyboard] keyboard \(undocked ? "undocked/floating — composer stays put" : "docked or hidden — normal avoidance") frame=\(frame) screen=\(bounds)")
            }
        }
        // No keyboardWillHide reset on purpose: iPadOS posts a "hide" when the
        // keyboard UNDOCKS, which would undo the flag at exactly the wrong
        // moment. A stale `true` after the keyboard is gone is harmless (no
        // keyboard, no inset to ignore), and every docked appearance posts a
        // frame change that clears it.
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // [T-voice-inputbar-fg-stale-debounce] iOS changes safe area
                // insets while backgrounded, causing onGeometryChange to fire
                // with shifted geometry. That measurement spawns a debounce
                // Task carrying stale height. Cancel it so the stale value
                // never lands. The post-foreground onGeometryChange re-fires
                // with the correct geometry and enters a fresh debounce.
                // NOTE: do NOT reset didSeedInputBarHeight here. The seed path
                // is synchronous (no debounce) so it would capture a mid-
                // animation frame if the panel is expanding/collapsing when the
                // app returns to foreground — the debounce path is the correct
                // one for an already-visible view.
                inputBarHeightDebounce?.cancel()
                inputBarHeightDebounce = nil
                // [T-voice-inputbar-collapse-selfheal] …EXCEPT when the composer
                // has stopped reporting geometry altogether, which is the one
                // state the note above cannot cover.
                //
                // Device 2026-08-18 01:29 (iPhone 17 Pro, no lock, no manual app
                // switch): a transcript landed and collapsed the panel band in a
                // single frame (transcriptContentHeight 262→42, an intermediate
                // panel frame reaching y=1119 on an 874pt window). The system
                // then drove six inactive↔active cycles in 20s on its own
                // (snapshot / audio-session interruption right after
                // `end(.capture)`), each logging `hadResponder=true`. After
                // `inputBarHeight settled=282.0` at 01:29:15.597 the composer's
                // onGeometryChange NEVER fired again: its SwiftUI host survived
                // with alpha=1 and zero subviews (confirmed live via
                // debug.viewTree — FloatingBarHostingView nkids=0), so the whole
                // bottom of the screen was empty black with no input bar.
                //
                // Nothing could wake it: this subtree deliberately ignores the
                // keyboard safe area while the voice panel is up
                // ([T-voice-bg-fg-gap], see the .ignoresSafeArea above), so the
                // inset churn that would normally force a re-layout is filtered
                // out by design, and onGeometryChange is the ONLY writer of
                // inputBarHeight. The user's own workaround — leave the session
                // and re-enter — worked precisely because `.onAppear` re-arms
                // the seed ([T-inputbar-stale-across-reentry]); this is that
                // same recovery, applied without making the user find it.
                //
                // Re-arm only when the composer is provably not reporting: the
                // last on-screen sample disagrees with the committed height, or
                // no sample was ever recorded. In the healthy case both values
                // match and this is a no-op, so the mid-animation hazard the
                // note above warns about is not reintroduced — a re-seed can
                // only happen where the alternative is a permanently wrong (or
                // missing) bar.
                let committedH = inputBarHeight
                let latestH = latestInputBarFrameH
                let sinceReport = inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                if didSeedInputBarHeight,
                   latestH <= 0 || abs(latestH - committedH) > 0.5 {
                    didSeedInputBarHeight = false
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — composer geometry stale (committed=\(committedH) latest=\(latestH) lastReport=\(String(format: "%.1f", sinceReport))s ago); re-arming seed so the next callback re-measures")
                }

                // [T-voice-inputbar-collapse-selfheal] Re-arming only makes the
                // seed ELIGIBLE to fire; it cannot make a host that has stopped
                // reporting geometry start again. In the observed failure that
                // host had zero subviews and emitted nothing for minutes, so
                // verify the wake-up actually happened and say so loudly when it
                // did not — this is the line that tells the next investigation
                // "the self-heal ran and was not enough" instead of leaving them
                // to re-derive it from a silent log.
                inputBarHealthProbe?.cancel()
                let probeBaseline = inputBarGeometryTick
                inputBarHealthProbe = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !Task.isCancelled else { return }
                    let ticked = inputBarGeometryTick != probeBaseline
                    let age = inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                    if ticked {
                        AppLogger(category: "InputBarLayout").info("[InputBarHealth] OK after foreground — composer re-reported geometry (h=\(latestInputBarFrameH) committed=\(inputBarHeight))")
                    } else {
                        AppLogger(category: "InputBarLayout").error("[InputBarHealth] STALLED — no geometry callback 900ms after foreground. committed=\(inputBarHeight) latest=\(latestInputBarFrameH) lastReport=\(String(format: "%.1f", age))s ago voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript) seeded=\(didSeedInputBarHeight). The composer host is not laying out; expect a blank bottom area. Leaving and re-entering the session rebuilds it.")
                    }
                }
                // [T-voice-bg-fg-gap] Foreground reseal: if we return to a
                // voice-mode-not-editing state, no responder should be armed.
                // Releasing here is a no-op when nothing is focused and clears
                // any responder UIKit resurrected during the background pass.
                if voiceInputActive && !voiceVM.isEditingTranscript {
                    let keyWindow = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap(\.windows)
                        .first(where: \.isKeyWindow)
                    if let keyWindow, keyWindow.endEditing(true) {
                        AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — released a resurrected responder (voice mode, not editing)")
                    }
                }
            }
            if phase != .active, voiceInputActive, !voiceVM.isEditingTranscript {
                // [T-voice-bg-fg-gap] Complete any in-flight keyboard dismissal
                // BEFORE the snapshot/suspend layout pass — but ONLY in the
                // voice-mode-not-editing state, where no responder is ever
                // legitimate (text mode keeps its focused composer across app
                // switches; edit mode keeps its editor keyboard — resigning
                // those would be a visible regression). If the edit→send
                // teardown's dismiss animation is still running when the app
                // backgrounds, iOS can freeze the window mid-dismissal with a
                // partial keyboard inset that survives into the next foreground.
                // Synchronous resign + no-animation layout guarantees the window
                // geometry is final before UIKit snapshots it.
                let keyWindow = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow)
                if let keyWindow {
                    let hadResponder = keyWindow.endEditing(true)
                    UIView.performWithoutAnimation { keyWindow.layoutIfNeeded() }
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene \(phase == .inactive ? "inactive" : "background") — forced keyboard-dismiss completion (hadResponder=\(hadResponder)) voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript)")
                }
            }
            // [UI-261029-01] Leaving the foreground over an open list drawer:
            // let the composer's focus go now, or UIKit brings its keyboard
            // back over the drawer on return.
            if phase != .active,
               ComposerKeyboardRules.releasesFocusLeavingForeground(
                   listDrawerOpen: listDrawerPresence?.isOpen ?? false, composerFocused: inputFocused) {
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                AppLogger(category: "InputBarLayout").info("scene \(phase == .inactive ? "inactive" : "background") — released the composer's focus (list drawer open over the chat)")
            }
            if phase != .active, speechManager.state == .recording {
                speechManager.stopRecording()
            }
        }
        .onChange(of: deepLink.showTerminal) { show in
            if show {
                terminalInitCommand = deepLink.terminalInitCommand
                showTerminal = true
                deepLink.showTerminal = false
                deepLink.terminalInitCommand = nil
            }
        }
        // [T-ios-voiceover-announce] Announce the end of a turn to VoiceOver.
        // Deliberately a SEPARATE observer from the auto-focus handler below:
        // that one returns early when the auto-focus setting is off, and a
        // blind user must still hear that the reply ended regardless of an
        // unrelated keyboard preference. The outcome closure is evaluated at
        // the end edge so it sees the final cancel/error state.
        .announceChatTurnEnd(isProcessing: vm.isProcessing) {
            if vm.userDidCancel { return .stopped }
            if vm.errorMessage != nil { return .failed }
            return .finished
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing {
                // Reply reading is handled INCREMENTALLY during streaming (the
                // SSE loop splits into sentences/titles + tool announcements and
                // queues them as they arrive — see speakQueued/extractNewSentences).
                // No whole-reply speak here; that would double-read everything.
                // [T-keyboard-auto-pop default flip] Gate behind a Settings
                // toggle. Default ON — most users want the composer ready
                // for a follow-up immediately. `object(forKey:)` lets us
                // distinguish "never toggled" (nil → use new ON default)
                // from "explicitly set OFF" (NSNumber(false) → respect).
                // Existing length-based skip is still applied so very long
                // replies still don't trigger the auto-focus.
                let autoFocusEnabled = (UserDefaults.standard.object(forKey: "chat.autoFocusAfterReply") as? Bool) ?? true
                guard autoFocusEnabled else { return }
                // [T-ios-retry-keyboard] Don't treat the end of a RETRIED turn
                // as "a reply arrived".
                //
                // Trigger chain being cut: the user taps Retry on a failure from
                // a while back -> retry() sets isProcessing=true -> the re-sent
                // request fails fast (kernel down, no concurrency slot, or an
                // immediate provider error) -> isProcessing flips back to false
                // -> this observer fires. The edge is indistinguishable from a
                // successful reply, and the delayed block's guards now all pass
                // (the user IS looking at the chat, nothing is queued, and the
                // errored message is short so the <600 length check succeeds) —
                // so the keyboard rises seconds after a tap that only meant
                // "try that again".
                //
                // Scoped to the turn's ORIGIN, not its outcome: auto-focus when
                // a fresh send fails is existing, accepted behaviour and is
                // deliberately left alone. Consumed (not just read) so it
                // governs exactly one turn.
                let wasRetry = vm.turnStartedByRetry
                vm.turnStartedByRetry = false
                guard !wasRetry else { return }
                // [T-subagent-callback-no-keyboard] Nor the end of a turn the
                // USER never started. A background sub agent reporting progress
                // (or its final result) arrives as a silent programmatic prompt
                // and drives a full parent turn, so this observer fired and
                // raised the keyboard mid-read — repeatedly, once per report.
                // Consumed like `wasRetry` so it governs exactly one turn.
                let wasSilent = vm.turnWasSilentProgrammatic
                vm.turnWasSilentProgrammatic = false
                guard !wasSilent else { return }
                // [T-send-keyboard-stale-hardware] "In use", not merely
                // connected: a stale GCKeyboard (after iPhone Mirroring or a
                // Bluetooth keyboard that went away) took this branch and
                // raised the software keyboard the moment every reply ended.
                // [FIX-261103-06] In use = a hardware key reached the composer.
                if SoftKeyboardTracker.shared.hardwareKeyboardInUse {
                    guard listDrawerAllowsAutoFocus("after-reply hardware") else { return }
                    AppLogger(category: "ContextUsageHint").info("[AutoFocus] immediate (hardware keyboard) → inputFocused=true")
                    inputFocused = true
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        guard !hasOverlayPresented, canRunDelayedComposerFocus("after-reply") else { return }
                        guard !vm.isProcessing, vm.promptQueue.isEmpty else { return }
                        // Re-check: a retry started during the 1.5s window would
                        // otherwise be focused by this older timer.
                        guard !vm.turnStartedByRetry else { return }
                        // Likewise a sub agent callback that landed in the gap.
                        guard !vm.isProcessing, !vm.turnWasSilentProgrammatic else { return }
                        let lastAssistantLength = vm.messages.last.flatMap {
                            $0.role == .assistant ? $0.blocks.reduce(0) { $0 + $1.content.count } : nil
                        } ?? 0
                        if lastAssistantLength < 600 {
                            AppLogger(category: "ContextUsageHint").info("[AutoFocus] +1.5s → inputFocused=true (lastAssistantLength=\(lastAssistantLength))")
                            inputFocused = true
                        }
                    }
                }
            }
        }
        // [T-ios-retry-hide-when-processing] Inject the view model so deep
        // descendants (e.g. ToolCapsuleView's long-press menu) can react to
        // `vm.isProcessing` without threading the vm through every level.
        .environmentObject(vm)
    }
}
