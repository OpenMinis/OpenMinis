import SwiftUI
import WebKit

/// Sheet view for observing the browser's live WKWebView(s) via a tab pool.
///
/// [UI-261020-03] Laid out like a modern multi-tab browser: tab strip, a
/// Safari-style address field, the page, and a bottom bar with back /
/// forward / share / tab overview / fullscreen. While an agent operates the
/// browser the page glows along its edges and a card in the middle names the
/// action in flight, with Take Over; once the user has taken over, a control
/// beside the address field offers Hand Back and leaves the page uncovered.
struct BrowserSheetView: View {
    @ObservedObject var pool: BrowserTabPool
    /// The user asked to take over from the agent driving this pool.
    var isTakeoverActive: Bool = false
    /// Asks the agent to pause after its current action. nil = no takeover
    /// from this presentation (the card then only shows the activity).
    var onTakeover: (() -> Void)? = nil
    /// Gives control back to the agent. nil = Hand Back is not offered.
    var onHandBack: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var addressText: String = ""
    @State private var showHistory = false
    @State private var showTabOverview = false
    @State private var isFullscreen = false
    @FocusState private var addressFocused: Bool

    private var manager: BrowserUseManager? { pool.activeManager }

    /// An action is executing right now.
    private var actionInFlight: Bool { !pool.agentActivities.isEmpty }

    /// The agent has the browser: an action is running, or it is between
    /// actions of its run (`isAgentBrowsing` lingers through a short grace).
    /// After a takeover only the action already in flight still counts.
    private var agentDriving: Bool {
        isTakeoverActive ? actionInFlight : (actionInFlight || pool.isAgentBrowsing)
    }

    private var userInControl: Bool { isTakeoverActive && !actionInFlight }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    BrowserTabStrip(pool: pool, enabled: !agentDriving, onNewTab: openNewTab)
                    HStack(spacing: 8) {
                        if let manager {
                            BrowserAddressField(manager: manager,
                                                text: $addressText,
                                                focused: $addressFocused,
                                                enabled: !agentDriving,
                                                onSubmit: { url in
                                                    pool.touchActivity()
                                                    manager.loadURL(url)
                                                    addressFocused = false
                                                },
                                                onReload: {
                                                    pool.touchActivity()
                                                    manager.reload()
                                                })
                        }
                        if userInControl, let onHandBack {
                            BrowserTakeoverControl(onHandBack: onHandBack)
                                .transition(.scale(scale: 0.8, anchor: .trailing).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 12)
                    .animation(.easeInOut(duration: 0.3), value: userInControl)
                }
                .padding(.bottom, 8)
                .background(Color(UIColor.secondarySystemBackground))

                // Live webview + agent overlay. [FIX-261104-05] While the
                // fullscreen cover is up it hosts the one WKWebView, so the
                // sheet steps aside instead of fighting it for the view.
                if isFullscreen {
                    Color(UIColor.systemBackground)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    BrowserPageStage(pool: pool,
                                     agentDriving: agentDriving,
                                     takeoverPending: isTakeoverActive,
                                     onTakeover: onTakeover)
                }

                // Download progress banner. The fullscreen cover shows its
                // own, so an in-flight download is never silent.
                if let manager {
                    BrowserDownloadBanner(manager: manager)
                }

                bottomBar
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 5) {
                        // The selected tab's own profile - what the page on
                        // screen was loaded with - not the global default,
                        // which only says what the NEXT tab will get.
                        Image(systemName: UserAgentProfile.panelProfile(
                            activeTab: pool.activeManager?.currentProfile,
                            globalDefault: pool.userAgentProfile).icon)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(navigationTitle)
                            .font(.headline)
                            .lineLimit(1)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showHistory = true
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .disabled(agentDriving)
                    .accessibilityLabel(Text("History"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button { addressFocused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
            }
            .sheet(isPresented: $showHistory) {
                BrowserHistoryView(historyStore: BrowserHistoryStore.shared) { url in
                    // Ensure a tab exists, then navigate
                    if pool.tabs.isEmpty {
                        pool.ensureTabForUI()
                    }
                    manager?.loadURL(url)
                }
            }
            .sheet(isPresented: $showTabOverview) {
                BrowserTabOverview(pool: pool, canEdit: !agentDriving, onNewTab: openNewTab)
            }
            // [FIX-261104-05] Full screen used to hide the bars inside the
            // sheet, which on iPad is a form sheet in the middle of the
            // screen: the page never got bigger. It now covers the screen.
            .fullScreenCover(isPresented: $isFullscreen) {
                BrowserFullscreenPage(pool: pool,
                                      isTakeoverActive: isTakeoverActive,
                                      onTakeover: onTakeover,
                                      onHandBack: onHandBack.map { handBack -> () -> Void in
                                          {
                                              // Close the cover first, so the
                                              // host never dismisses a sheet
                                              // with a cover still on it.
                                              isFullscreen = false
                                              DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { handBack() }
                                          }
                                      },
                                      onExit: { isFullscreen = false })
            }
            .onAppear {
                // Ensure at least one tab exists when opened manually
                if pool.tabs.isEmpty {
                    pool.ensureTabForUI()
                }
                addressText = manager?.currentURL ?? ""
            }
            .onDisappear {
                // The sheet stretched each tab's offscreen WKWebView to the
                // sheet width (~620pt), reflowing the page's CSS viewport away
                // from the configured size. Restore every tab's frame + force
                // a reflow so subsequent agent screenshots capture the page at
                // its intended viewport (e.g. 390) instead of a 620-wide
                // layout squeezed into a 390 rect.
                // (T-ios-browser-sheet-viewport-pollution)
                // [FIX-261104-05] A page on screen in the fullscreen cover is
                // left alone; the cover restores it when it closes.
                // [FEAT-261108-05] "On screen" = in a visible slot: every
                // tab now has a window (the hidden anchor) when not shown.
                for tab in pool.tabs where !(isFullscreen && WebViewPlacement.shared.isShownInSlot(tab.manager.webView)) {
                    tab.manager.restoreViewportFrame()
                }
            }
            .onChange(of: manager?.currentURL) { newURL in
                if !addressFocused {
                    addressText = newURL ?? ""
                }
            }
            .onChange(of: addressFocused) { focused in
                if !focused { addressText = manager?.currentURL ?? "" }
            }
            .onChange(of: pool.selectedTabId) { _ in
                addressText = manager?.currentURL ?? ""
            }
        }
    }

    private var navigationTitle: String {
        let title = manager?.pageTitle ?? ""
        return title.isEmpty ? "Browser" : title
    }

    private func openNewTab() {
        _ = pool.newTabForUI()
        addressText = ""
        addressFocused = true
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 0) {
            Button { pool.touchActivity(); manager?.goBack() } label: {
                Image(systemName: "chevron.backward")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .disabled(!(manager?.canGoBack ?? false))
            .accessibilityLabel(Text("Back"))

            Button { pool.touchActivity(); manager?.goForward() } label: {
                Image(systemName: "chevron.forward")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .disabled(!(manager?.canGoForward ?? false))
            .accessibilityLabel(Text("Forward"))

            Group {
                if let url = manager.flatMap({ URL(string: $0.currentURL) }), url.scheme?.hasPrefix("http") == true {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                } else {
                    Image(systemName: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .foregroundStyle(.tertiary)
                }
            }

            Button { showTabOverview = true } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(lineWidth: 1.6)
                        .frame(width: 22, height: 22)
                    Text(verbatim: "\(pool.tabs.count)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                }
                .frame(maxWidth: .infinity, minHeight: 32)
            }
            .accessibilityLabel(Text("Tabs"))

            Button {
                addressFocused = false
                isFullscreen = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .accessibilityLabel(Text("Full Screen"))
        }
        .font(.system(size: 18))
        .padding(.vertical, 6)
        .background(Color(UIColor.secondarySystemBackground))
        .overlay(alignment: .top) { Divider() }
        .disabled(agentDriving)
    }
}

// MARK: - Page stage

/// The live page with the agent overlay on it, shared by the sheet and the
/// fullscreen cover. Only one of them shows it at a time: they host the same
/// WKWebView.
private struct BrowserPageStage: View {
    @ObservedObject var pool: BrowserTabPool
    let agentDriving: Bool
    let takeoverPending: Bool
    let onTakeover: (() -> Void)?

    var body: some View {
        ZStack {
            if let manager = pool.activeManager {
                BrowserWebView(manager: manager)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(pool.selectedTabId)
                // [T-ios-webview-error-ui] Safari-style error overlay for
                // agent/manual navigation failures (blank page otherwise).
                BrowserLoadErrorOverlay(manager: manager)
            } else {
                Color(UIColor.systemBackground)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if agentDriving {
                ZStack {
                    // Blocks touches on the page without dimming it, so
                    // the user can watch what the agent does.
                    Color.clear
                        .contentShape(Rectangle())
                    BrowserAgentGlow()
                    BrowserAgentActivityCard(activity: pool.currentAgentActivity,
                                             takeoverPending: takeoverPending,
                                             onTakeover: onTakeover)
                        .padding(24)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: agentDriving)
    }
}

// MARK: - Fullscreen

/// [FIX-261104-05] The browser page covering the whole screen, like a page
/// opened from a minis:// link. Pull the handle at the top down, or tap the
/// button at the bottom right, to go back to the sheet. Same tabs, same page: the
/// WKWebView moves here and back, nothing reloads.
private struct BrowserFullscreenPage: View {
    @ObservedObject var pool: BrowserTabPool
    let isTakeoverActive: Bool
    let onTakeover: (() -> Void)?
    let onHandBack: (() -> Void)?
    let onExit: () -> Void

    @State private var pullOffset: CGFloat = 0
    @State private var leaving = false

    /// How far the handle has to travel, or be flung, to close.
    private static let exitDistance: CGFloat = 120
    private static let exitFling: CGFloat = 320

    private var actionInFlight: Bool { !pool.agentActivities.isEmpty }
    private var agentDriving: Bool {
        isTakeoverActive ? actionInFlight : (actionInFlight || pool.isAgentBrowsing)
    }
    private var userInControl: Bool { isTakeoverActive && !actionInFlight }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    BrowserPageStage(pool: pool,
                                     agentDriving: agentDriving,
                                     takeoverPending: isTakeoverActive,
                                     onTakeover: onTakeover)
                        .ignoresSafeArea(.container, edges: [.top, .bottom, .horizontal])
                    if let manager = pool.activeManager {
                        BrowserDownloadBanner(manager: manager)
                    }
                }
                .background(Color(UIColor.systemBackground).ignoresSafeArea())
                .overlay(alignment: .top) {
                    // Just under a notch or Dynamic Island, mostly in the
                    // band the page leaves free there: touches on the island
                    // itself go to the system. With no band (iPad) at the top.
                    pullHandle(screenHeight: proxy.size.height)
                        .padding(.top, max(0, proxy.safeAreaInsets.top - Self.handleIntoBand))
                        .ignoresSafeArea(.container, edges: .top)
                }
                .overlay(alignment: .bottomTrailing) { exitControls }
                .offset(y: pullOffset)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onDisappear {
            // The sheet is gone too (closed under the cover): the page is
            // offscreen again, so it gets its agent viewport back, as the
            // sheet does when it closes. Back in the sheet it has a window.
            for tab in pool.tabs where !WebViewPlacement.shared.isShownInSlot(tab.manager.webView) {
                tab.manager.restoreViewportFrame()
            }
        }
    }

    private static let handleHeight: CGFloat = 30
    /// How far the handle reaches up into the top safe-area band.
    private static let handleIntoBand: CGFloat = 10

    /// Bottom right, where minis:// pages keep their menu: the top corners
    /// are where pages put their own buttons.
    private var exitControls: some View {
        HStack(spacing: 8) {
            // The address field is not here, and Hand Back must stay
            // reachable.
            if userInControl, let onHandBack {
                BrowserTakeoverControl(onHandBack: onHandBack, overPage: true)
            }
            Button(action: onExit) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.ultraThinMaterial))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
            }
            .accessibilityLabel(Text("Exit Fullscreen"))
        }
        .padding(.trailing, 18)
        .padding(.bottom, 18)
        .animation(.easeInOut(duration: 0.3), value: userInControl)
    }

    /// A small strip at the top centre: dragging it down carries the page
    /// with it and closes past the threshold. Only this strip listens, so
    /// every other drag stays the page's, scrolls and inner scrollers too.
    private func pullHandle(screenHeight: CGFloat) -> some View {
        Capsule()
            .fill(Color.white.opacity(0.85))
            .frame(width: 40, height: 5)
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            .frame(width: 160, height: Self.handleHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        guard !leaving else { return }
                        pullOffset = max(0, value.translation.height)
                    }
                    .onEnded { value in
                        guard !leaving else { return }
                        if value.translation.height > Self.exitDistance
                            || value.predictedEndTranslation.height > Self.exitFling {
                            leave(screenHeight: screenHeight)
                        } else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pullOffset = 0 }
                        }
                    }
            )
            .onTapGesture(perform: onExit)
            .accessibilityElement()
            .accessibilityLabel(Text("Exit Fullscreen"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onExit() }
    }

    /// Finish the pull: the page slides off the bottom, then the cover goes
    /// without its own slide, which would start again from the top.
    private func leave(screenHeight: CGFloat) {
        leaving = true
        withAnimation(.easeOut(duration: 0.2)) { pullOffset = screenHeight }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { onExit() }
        }
    }
}

// [UI-261020-03] Building blocks of the browser sheet: a modern tab strip,
// a Safari-style address field, the tab overview grid, and the "Minis is
// operating" glow + centred action card shown while an agent drives the page.

// MARK: - Action labels

extension BrowserAction {
    /// User-facing verb for the action card.
    var activityLabel: LocalizedStringKey {
        switch self {
        case .navigate: return "Opening page"
        case .screenshot: return "Taking a screenshot"
        case .click: return "Clicking"
        case .type: return "Typing"
        case .getText: return "Reading text"
        case .scroll: return "Scrolling"
        case .getPageInfo: return "Reading page info"
        case .executeJS: return "Running a script"
        case .findElements: return "Finding elements"
        case .hover: return "Hovering"
        case .getReadable: return "Reading the page"
        case .setUserAgent: return "Switching user agent"
        case .setViewport: return "Resizing the page"
        case .getBackbone: return "Reading page structure"
        case .fetch: return "Fetching"
        case .newTab: return "Opening a tab"
        case .closeTab: return "Closing a tab"
        case .listTabs: return "Listing tabs"
        case .getCookies: return "Reading cookies"
        case .setCookies: return "Setting cookies"
        case .scrollAndCollect: return "Scrolling and collecting"
        case .waitForDomStable: return "Waiting for the page"
        }
    }

    var activitySymbol: String {
        switch self {
        case .navigate, .newTab: return "safari"
        case .screenshot: return "camera.viewfinder"
        case .click: return "cursorarrow.click"
        case .type: return "keyboard"
        case .scroll, .scrollAndCollect: return "arrow.up.and.down"
        case .hover: return "cursorarrow"
        case .executeJS: return "chevron.left.forwardslash.chevron.right"
        case .findElements: return "viewfinder"
        case .fetch: return "arrow.down.doc"
        case .closeTab: return "xmark.square"
        case .listTabs: return "square.on.square"
        case .getCookies, .setCookies: return "key"
        case .setUserAgent, .setViewport: return "rectangle.and.pencil.and.ellipsis"
        case .waitForDomStable: return "hourglass"
        case .getText, .getPageInfo, .getReadable, .getBackbone: return "doc.text.magnifyingglass"
        }
    }
}

// MARK: - Agent glow

/// Animated gradient glow along the edges of the web content while an agent
/// operates it. Driven by a TimelineView, so it only animates while on
/// screen; static under Reduce Motion.
struct BrowserAgentGlow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let colors: [Color] = [
        Color(red: 0.55, green: 0.36, blue: 1.0),
        Color(red: 0.20, green: 0.55, blue: 1.0),
        Color(red: 0.18, green: 0.85, blue: 0.95),
        Color(red: 1.0, green: 0.45, blue: 0.70),
        Color(red: 1.0, green: 0.62, blue: 0.28),
        Color(red: 0.55, green: 0.36, blue: 1.0),
    ]

    var body: some View {
        if reduceMotion {
            glow(angle: .degrees(0), breath: 0.5)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                glow(angle: .degrees((t * 90).truncatingRemainder(dividingBy: 360)),
                     breath: 0.5 + 0.5 * sin(t * 2.2))
            }
        }
    }

    private func glow(angle: Angle, breath: Double) -> some View {
        let gradient = AngularGradient(colors: Self.colors, center: .center, angle: angle)
        return ZStack {
            Rectangle()
                .strokeBorder(gradient, lineWidth: 14)
                .blur(radius: 16)
                .opacity(0.55 + 0.35 * breath)
            Rectangle()
                .strokeBorder(gradient, lineWidth: 2.5)
                .opacity(0.9)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Agent activity card

/// The card in the middle of the page while an agent operates it: what it
/// is doing (verb, raw action name, target) and the way to take over.
struct BrowserAgentActivityCard: View {
    let activity: BrowserTabPool.AgentActivity?
    /// Takeover requested; the agent stops after the action in flight.
    let takeoverPending: Bool
    let onTakeover: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: activity?.action.activitySymbol ?? "sparkles")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 30, height: 30)
                    .modifier(PulseIfAvailable())
                VStack(alignment: .leading, spacing: 2) {
                    if let activity {
                        Text(activity.action.activityLabel)
                            .font(.system(size: 15, weight: .semibold))
                        Text(verbatim: activity.detail.map { "\(activity.action.rawValue) · \($0)" }
                             ?? activity.action.rawValue)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Minis is browsing")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
            }
            .id(activity?.id)
            .transition(.opacity)

            if takeoverPending {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Taking over after this step…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            } else if let onTakeover {
                Button(action: onTakeover) {
                    Label("Take Over", systemImage: "hand.raised.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(minWidth: 200, maxWidth: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        .animation(.easeInOut(duration: 0.2), value: activity?.id)
        .animation(.easeInOut(duration: 0.2), value: takeoverPending)
    }
}

private struct PulseIfAvailable: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.symbolEffect(.pulse, options: .repeating)
        } else {
            content
        }
    }
}

/// Shown beside the address field while the user has taken over, so the page
/// stays uncovered. "You're in control" opens for a few seconds, then the
/// control folds to its two icons: the hand opens the hint again, the arrow
/// hands back.
struct BrowserTakeoverControl: View {
    let onHandBack: () -> Void
    /// Sits on the page (fullscreen) rather than in the address row. It stays
    /// folded on arrival there, because the hint would cover the page.
    let overPage: Bool

    @State private var showsHint: Bool
    /// Bumped per hint opening, so a reopened hint gets its full time.
    @State private var hintOpenings = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let hintSeconds: UInt64 = 3

    init(onHandBack: @escaping () -> Void, overPage: Bool = false) {
        self.onHandBack = onHandBack
        self.overPage = overPage
        _showsHint = State(initialValue: !overPage)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: toggleHint) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                    if showsHint {
                        Text("You're in control")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(overPage ? Color.white : Color.primary)
                            .lineLimit(1)
                            .fixedSize()
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("You're in control"))
            .accessibilityValue(Text("Minis is paused"))

            Button(action: onHandBack) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Hand Back"))
        }
        .background(overPage ? AnyShapeStyle(Color.black.opacity(0.5))
                             : AnyShapeStyle(Color(UIColor.tertiarySystemFill)),
                    in: Capsule())
        .layoutPriority(1)
        .onAppear {
            AccessibilityAnnouncer.announce(NSLocalizedString("You're in control", comment: ""))
        }
        .task(id: hintOpenings) {
            guard showsHint else { return }
            try? await Task.sleep(nanoseconds: Self.hintSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            setHint(false)
        }
    }

    private func toggleHint() {
        setHint(!showsHint)
        hintOpenings += 1
    }

    private func setHint(_ shown: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { showsHint = shown }
    }
}

// MARK: - Site icon

/// Letter tile standing in for a favicon: first letter of the host on a
/// colour derived from it, so each site keeps the same tile.
struct BrowserSiteIcon: View {
    let urlString: String
    var size: CGFloat = 16

    var body: some View {
        let host = Self.host(urlString)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(host.isEmpty ? Color.secondary.opacity(0.25) : Self.color(for: host))
            if host.isEmpty {
                Image(systemName: "globe")
                    .font(.system(size: size * 0.6, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                Text(verbatim: String(host.prefix(1)).uppercased())
                    .font(.system(size: size * 0.6, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }

    static func host(_ urlString: String) -> String {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func color(for host: String) -> Color {
        let hue = Double(host.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % 360) / 360
        return Color(hue: hue, saturation: 0.55, brightness: 0.78)
    }
}

// MARK: - Tab strip

/// Horizontally scrolling tabs: site tile, title, close; the selected tab is
/// a raised card. New Tab sits at the end.
struct BrowserTabStrip: View {
    @ObservedObject var pool: BrowserTabPool
    let enabled: Bool
    let onNewTab: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(pool.tabs) { tab in
                        BrowserTabChip(manager: tab.manager,
                                       fallbackTitle: tabFallbackTitle(tab.id),
                                       isSelected: tab.id == pool.selectedTabId,
                                       canClose: enabled,
                                       onSelect: { pool.selectedTabId = tab.id },
                                       onClose: { _ = pool.closeTab(id: tab.id) })
                            .id(tab.id)
                    }
                    Button(action: onNewTab) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(Color(UIColor.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled || pool.tabs.count >= BrowserTabPool.maxTabs)
                    .accessibilityLabel(Text("New Tab"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .onChange(of: pool.selectedTabId) { id in
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .allowsHitTesting(enabled)
    }

    private func tabFallbackTitle(_ id: Int) -> String {
        String(format: AppLocalized("Tab %d"), id + 1)
    }
}

/// One tab. Observes its own manager so title / URL changes refresh it.
private struct BrowserTabChip: View {
    @ObservedObject var manager: BrowserUseManager
    let fallbackTitle: String
    let isSelected: Bool
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            BrowserSiteIcon(urlString: manager.currentURL, size: 16)
            Text(verbatim: title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)
            if manager.isLoading {
                ProgressView().controlSize(.mini)
            }
            if canClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close Tab"))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, canClose ? 4 : 10)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? Color(UIColor.systemBackground) : Color(UIColor.tertiarySystemFill))
                .shadow(color: .black.opacity(isSelected ? 0.10 : 0), radius: 3, y: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var title: String {
        if !manager.pageTitle.isEmpty { return manager.pageTitle }
        let host = BrowserSiteIcon.host(manager.currentURL)
        return host.isEmpty ? fallbackTitle : host
    }
}

// MARK: - Address field

/// Safari-style field: shows the lock + host while idle, the full URL while
/// editing, reload / stop inside, and a thin load-progress line underneath.
struct BrowserAddressField: View {
    @ObservedObject var manager: BrowserUseManager
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let enabled: Bool
    let onSubmit: (String) -> Void
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if !focused.wrappedValue {
                Image(systemName: isSecure ? "lock.fill" : "globe")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            ZStack(alignment: .leading) {
                TextField("Search or enter URL", text: $text)
                    .font(.system(size: 14))
                    .foregroundStyle(focused.wrappedValue ? Color.primary : Color.clear)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused(focused)
                    .onSubmit {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onSubmit(trimmed)
                    }
                if !focused.wrappedValue {
                    Text(verbatim: displayHost.isEmpty ? " " : displayHost)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .allowsHitTesting(false)
                    if displayHost.isEmpty {
                        Text("Search or enter URL")
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                            .allowsHitTesting(false)
                    }
                }
            }
            if focused.wrappedValue {
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button {
                    if manager.isLoading { manager.stopLoading() } else { onReload() }
                } label: {
                    Image(systemName: manager.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(manager.isLoading ? "Stop" : "Reload"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .bottom) {
            BrowserLoadProgressLine(webView: manager.webView, isLoading: manager.isLoading)
                .padding(.horizontal, 10)
        }
        .disabled(!enabled)
    }

    private var isSecure: Bool { manager.currentURL.lowercased().hasPrefix("https://") }

    private var displayHost: String {
        BrowserSiteIcon.host(manager.currentURL).isEmpty
            ? manager.currentURL
            : (URL(string: manager.currentURL)?.host ?? manager.currentURL)
    }
}

/// Thin progress line from WKWebView.estimatedProgress (KVO).
private struct BrowserLoadProgressLine: View {
    let webView: WKWebView
    let isLoading: Bool
    @StateObject private var model = Model()

    final class Model: ObservableObject {
        @Published var progress: Double = 0
        private var observation: NSKeyValueObservation?
        private weak var observed: WKWebView?

        func observe(_ webView: WKWebView) {
            guard observed !== webView else { return }
            observed = webView
            progress = webView.estimatedProgress
            observation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.progress = wv.estimatedProgress }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: geo.size.width * max(0.05, model.progress), height: 2)
                .opacity(isLoading ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: model.progress)
                .animation(.easeOut(duration: 0.3), value: isLoading)
        }
        .frame(height: 2)
        .onAppear { model.observe(webView) }
        .onChange(of: ObjectIdentifier(webView)) { _ in model.observe(webView) }
        .allowsHitTesting(false)
    }
}

// MARK: - Tab overview

/// Grid of open tabs (Safari's tab view): snapshot or site tile, title,
/// close; tap to switch.
struct BrowserTabOverview: View {
    @ObservedObject var pool: BrowserTabPool
    let canEdit: Bool
    let onNewTab: () -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(pool.tabs) { tab in
                        BrowserTabCard(manager: tab.manager,
                                       isSelected: tab.id == pool.selectedTabId,
                                       canClose: canEdit,
                                       onSelect: {
                                           pool.selectedTabId = tab.id
                                           dismiss()
                                       },
                                       onClose: { _ = pool.closeTab(id: tab.id) })
                    }
                }
                .padding(16)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .navigationTitle(Text("Tabs"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onNewTab()
                        dismiss()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(!canEdit || pool.tabs.count >= BrowserTabPool.maxTabs)
                    .accessibilityLabel(Text("New Tab"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct BrowserTabCard: View {
    @ObservedObject var manager: BrowserUseManager
    let isSelected: Bool
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let shot = manager.lastScreenshot {
                        Image(uiImage: shot)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            Color(UIColor.secondarySystemGroupedBackground)
                            BrowserSiteIcon(urlString: manager.currentURL, size: 44)
                        }
                    }
                }
                .frame(height: 190)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                      lineWidth: isSelected ? 3 : 0.5)
                )
                if canClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .accessibilityLabel(Text("Close Tab"))
                }
            }
            HStack(spacing: 5) {
                BrowserSiteIcon(urlString: manager.currentURL, size: 14)
                Text(verbatim: manager.pageTitle.isEmpty ? BrowserSiteIcon.host(manager.currentURL) : manager.pageTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

// MARK: - Download Progress Banner

/// Slim banner listing this session's downloads inside the browser sheet.
/// [T-browser-download-ux] Now driven by the session-scoped
/// BrowserDownloadCenter (covers all tabs) and reuses the same card rows as
/// the chat's floating overlay, so the sheet shows live percent/bytes too.
struct BrowserDownloadBanner: View {
    @ObservedObject var manager: BrowserUseManager
    @ObservedObject private var center = BrowserDownloadCenter.shared

    var body: some View {
        let items = center.downloads(for: manager.sessionIdProvider?() ?? "")
        if !items.isEmpty {
            VStack(spacing: 6) {
                ForEach(items) { entry in
                    BrowserDownloadCardRow(entry: entry,
                                           onTap: nil,
                                           onDismiss: { center.dismiss(id: entry.id) })
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(UIColor.secondarySystemBackground))
        }
    }
}

// MARK: - Floating download button (chat overlay)

/// Round 36×36 floating button shown near the scroll-jump buttons while the
/// session has active/unviewed native browser downloads. Shares the scroll
/// buttons' surface (`FloatingCircleButtonSurface`: glass on iOS 26+,
/// system-background circle + stroke + shadow below). Badge = in-flight + unviewed terminal entries;
/// hidden entirely at badge 0. Tapping opens BrowserDownloadPanelSheet.
/// [T-browser-download-ux-v2]
struct BrowserDownloadFloatingButton: View {
    @ObservedObject private var center = BrowserDownloadCenter.shared
    let sessionId: String
    let action: () -> Void

    @State private var legacyPulse = false

    var body: some View {
        let items = center.downloads(for: sessionId)
        // Visible while ANY entries exist (user hasn't cleared them yet) —
        // the button disappears the moment the last record is cleared. The
        // badge itself only renders when there is something "active" to
        // count (in-flight + unviewed terminal entries).
        if !items.isEmpty {
            let badge = center.badgeCount(for: sessionId)
            let downloading = items.contains { $0.state == .downloading }
            Button(action: action) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
                    .modifier(DownloadPulseModifier(active: downloading, legacyPulse: $legacyPulse))
                    .frame(width: 36, height: 36)
                    .modifier(FloatingCircleButtonSurface(
                        legacyLightOpacity: 0.5,
                        legacyStrokeOpacity: 0.25,
                        legacyShadowOpacity: 0.12,
                        legacyShadowRadius: 4
                    ))
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text("\(badge)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, badge > 9 ? 4 : 0)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(Color.red, in: Capsule())
                                .offset(x: 5, y: -5)
                        }
                    }
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
        }
    }
}

/// Pulse on iOS 17+ via symbolEffect; below that, a gentle repeating opacity
/// breath driven by an explicit animation.
private struct DownloadPulseModifier: ViewModifier {
    let active: Bool
    @Binding var legacyPulse: Bool

    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.symbolEffect(.pulse, options: .repeating, isActive: active)
        } else {
            content
                .opacity(active && legacyPulse ? 0.35 : 1.0)
                .animation(active
                           ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                           : .default,
                           value: legacyPulse)
                .onAppear { if active { legacyPulse = true } }
                .onChange(of: active) { nowActive in
                    legacyPulse = nowActive
                }
        }
    }
}

// MARK: - Downloads panel sheet

/// Download manager panel opened from the floating button: all of the
/// session's downloads newest-first — cancel for in-flight rows, jump to the
/// file browser (located at the file) for completed rows, reason + clear for
/// failed rows. [T-browser-download-ux-v2]
struct BrowserDownloadPanelSheet: View {
    @ObservedObject private var center = BrowserDownloadCenter.shared
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    /// Called with the workspace filename when the user opens a completed row.
    let onLocate: (String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                let items = center.downloads(for: sessionId)
                    .sorted { $0.startedAt > $1.startedAt }
                if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 42))
                            .foregroundStyle(.secondary)
                        Text("No downloads", comment: "Empty downloads panel")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(items) { entry in
                            BrowserDownloadPanelRow(
                                entry: entry,
                                onCancel: { center.cancel(id: entry.id) },
                                onLocate: { onLocate(entry.filename) },
                                onClear: { center.dismiss(id: entry.id) }
                            )
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(Text("Downloads", comment: "Downloads panel title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    // [T-browser-download-ux-v3] "Clear" wipes every finished
                    // record (completed + failed); in-flight rows stay.
                    let hasFinished = center.downloads(for: sessionId).contains {
                        $0.state != .downloading
                    }
                    if hasFinished {
                        Button {
                            center.clearFinished(for: sessionId)
                        } label: {
                            Text("Clear", comment: "Downloads panel action")
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(AppLocalized("Close")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        // Viewing the panel clears the badge; records themselves persist
        // until the user clears them (rows / Clear Completed) — the floating
        // button hides only when the list is actually empty.
        .onAppear { center.markAllSeen(for: sessionId) }
    }
}

/// One panel row: state icon + filename + progress/summary, with a
/// state-appropriate trailing action (cancel / locate chevron / clear).
private struct BrowserDownloadPanelRow: View {
    let entry: BrowserDownloadCenter.Entry
    let onCancel: () -> Void
    let onLocate: () -> Void
    let onClear: () -> Void
    @StateObject private var progress: DownloadProgressObserver

    init(entry: BrowserDownloadCenter.Entry,
         onCancel: @escaping () -> Void,
         onLocate: @escaping () -> Void,
         onClear: @escaping () -> Void) {
        self.entry = entry
        self.onCancel = onCancel
        self.onLocate = onLocate
        self.onClear = onClear
        _progress = StateObject(wrappedValue: DownloadProgressObserver(progress: entry.progress))
    }

    var body: some View {
        HStack(spacing: 12) {
            stateIcon
                .font(.system(size: 24))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.filename)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch entry.state {
                case .downloading:
                    let done = ByteCountFormatter.string(fromByteCount: progress.completed, countStyle: .file)
                    let pctText = progress.total > 0 ? "\(Int(progress.fraction * 100))% · " : ""
                    let totalText = progress.total > 0
                        ? " / \(ByteCountFormatter.string(fromByteCount: progress.total, countStyle: .file))" : ""
                    Text("\(pctText)\(done)\(totalText)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                case .completed(let sizeText):
                    Text("\(sizeText) · \(AppLocalized("Show in Files", comment: "Completed download row hint"))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                case .failed(let reason):
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            switch entry.state {
            case .downloading:
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            case .completed:
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            case .failed:
                Button(action: onClear) {
                    Image(systemName: "trash")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            if case .completed = entry.state { onLocate() }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if entry.state != .downloading {
                Button(role: .destructive, action: onClear) {
                    Label(AppLocalized("Clear"), systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder private var stateIcon: some View {
        switch entry.state {
        case .downloading:
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(Color.accentColor)
                .symbolEffectPulseIfAvailable()
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}

/// One download card: state icon + filename + live progress (percent and
/// downloaded/total bytes) or completion/failure summary. Completed cards
/// are tappable (open the file preview).
struct BrowserDownloadCardRow: View {
    let entry: BrowserDownloadCenter.Entry
    let onTap: (() -> Void)?
    let onDismiss: (() -> Void)?
    @StateObject private var progress: DownloadProgressObserver

    init(entry: BrowserDownloadCenter.Entry,
         onTap: (() -> Void)?,
         onDismiss: (() -> Void)?) {
        self.entry = entry
        self.onTap = onTap
        self.onDismiss = onDismiss
        _progress = StateObject(wrappedValue: DownloadProgressObserver(progress: entry.progress))
    }

    var body: some View {
        HStack(spacing: 10) {
            stateIcon
                .font(.system(size: 22))
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.filename)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                subtitle
                if case .downloading = entry.state {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
    }

    @ViewBuilder private var stateIcon: some View {
        switch entry.state {
        case .downloading:
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(Color.accentColor)
                .symbolEffectPulseIfAvailable()
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder private var subtitle: some View {
        switch entry.state {
        case .downloading:
            let done = ByteCountFormatter.string(fromByteCount: progress.completed, countStyle: .file)
            let pctText = progress.total > 0 ? "\(Int(progress.fraction * 100))% · " : ""
            let totalText = progress.total > 0
                ? " / \(ByteCountFormatter.string(fromByteCount: progress.total, countStyle: .file))" : ""
            Text("\(pctText)\(done)\(totalText)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .completed(let sizeText):
            Text("\(sizeText) · \(AppLocalized("Tap to view", comment: "Completed download card"))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .failed(let reason):
            Text(reason)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }
}

private extension View {
    /// Gentle pulse on the in-progress icon where the OS supports it.
    @ViewBuilder func symbolEffectPulseIfAvailable() -> some View {
        if #available(iOS 17, *) {
            self.symbolEffect(.pulse)
        } else {
            self
        }
    }
}

/// KVO bridge: republishes a WKDownload's NSProgress (fractionCompleted /
/// byte counts) on the main thread so SwiftUI text refreshes live — a bare
/// `Progress` held in a struct is not observed by SwiftUI for Text purposes.
final class DownloadProgressObserver: ObservableObject {
    @Published var fraction: Double
    @Published var completed: Int64
    @Published var total: Int64
    private var observation: NSKeyValueObservation?

    init(progress: Progress) {
        fraction = progress.fractionCompleted
        completed = progress.completedUnitCount
        total = progress.totalUnitCount
        // fractionCompleted changes whenever completed/total unit counts do,
        // so one observation covers all three published values.
        observation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                self?.fraction = p.fractionCompleted
                self?.completed = p.completedUnitCount
                self?.total = p.totalUnitCount
            }
        }
    }
}

/// [T-ios-webview-error-ui] Observes the manager's `loadError` and renders the
/// shared Safari-style overlay (with Retry) over the agent browser's blank
/// page. Split into its own `@ObservedObject` view so a `loadError` change
/// actually re-renders — the parent reads `manager` via a computed property and
/// wouldn't otherwise observe it.
private struct BrowserLoadErrorOverlay: View {
    @ObservedObject var manager: BrowserUseManager

    var body: some View {
        if let err = manager.loadError {
            WebLoadErrorOverlay(error: err) { manager.retryFailedLoad() }
        }
    }
}
