//
//  ContentView+FAB.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  ContentView, search and new chat: in iPhone Duo's vertical bar the two
//  bottom-bar toolbar items and the search bar search opens at the bottom of
//  the list; everywhere else (two columns, and one column on a horizontal
//  bar) the floating buttons in the list's bottom corners, the search bar
//  expanding beside new chat (Liquid Glass on iOS 26+). Drag / focus state
//  and the glass namespace are stored in ContentView.swift.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

extension ContentView {
    // MARK: - Search + New Chat (bottom bar)

    // [UI-261025-02] Trial: search and new chat are system toolbar items in
    // the bottom bar in every posture - iPhone Duo's vertical bar (where the
    // system stacks them at the bottom of the column, search above new chat,
    // as Messages does), the inner screen's and every iPhone's horizontal
    // bars - instead of the floating glass buttons of UI-261024-01, which
    // still covered list rows. A real bar item is what the system can move
    // into the vertical bar; a floating view is not. Given up with the
    // floating buttons: dragging them to the other side (`fabOnLeft`,
    // chat.fabOnLeft now has no effect), their tinted glass discs, and the
    // list's bottom inset that made room for them. Kept as one commit so it
    // can be reverted whole.

    // [UI-261025-04] In two columns (regular width: iPad, iPhone Duo's inner
    // screen) the toolbar items of the trial above sat as a pill in the list
    // column's bottom bar, over the last rows, and stayed under the keyboard.
    // There the floating buttons of UI-261024-01 are back (fabRow, below),
    // in the list's bottom safe-area inset, which follows the keyboard; the
    // bottom-bar items stay for one column only (sidebarToolbarContent).

    /// Brand fill for the new-chat FAB. On iOS 26 this becomes the glass TINT
    /// rather than an opaque fill, so the button keeps its colour identity while
    /// the system material supplies the depth. Below 26 it stays the flat fill
    /// it has always been.
    private static let newChatBrandColor = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 80/255, green: 76/255, blue: 66/255, alpha: 1)
        : UIColor(red: 183/255, green: 175/255, blue: 150/255, alpha: 1) })

    /// Glass TINT for the new-chat FAB — deliberately NOT `newChatBrandColor`.
    ///
    /// Tinting with the raw brand colour at full strength produced an opaque
    /// disc with no refraction at all (measured on device: ring pixel std 1.1
    /// against ~20 for untinted glass), which is what read as "not glass".
    /// Simply lowering that colour's alpha fixed light mode but vanished in
    /// dark: the dark brand value (80/76/66) sits so close to the near-black
    /// page that 0.15–0.25 alpha yielded a warmth (R−B) of only 1.6–3.1,
    /// indistinguishable from the untinted button.
    ///
    /// So the dark variant is lifted and warmed rather than just faded. At
    /// alpha 0.30 the measured result is better than the old opaque version on
    /// BOTH axes in dark mode — warmth 22.6 vs 14.0 (more brand identity) with
    /// ring std 9.3 vs 1.1 (real show-through) — and light mode keeps a warm
    /// cast (warmth 9.9) while staying visibly translucent.
    /// `Glass.tint` honours the colour's alpha, so the strength is baked in here.
    private static let newChatGlassTint = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 196/255, green: 176/255, blue: 120/255, alpha: 0.30)
        : UIColor(red: 183/255, green: 175/255, blue: 150/255, alpha: 0.30) })

    /// Clear/dismiss control inside the expanded search capsule.
    ///
    /// A bare glyph with NO background of its own, which is what system search
    /// fields do. The alternatives were compared on device: `.buttonStyle(.glass)`
    /// and a small `glassEffect` circle both put a second glass surface INSIDE
    /// the already-glass capsule, and glass-on-glass read as a raised, competing
    /// control — noticeably so in dark mode — for what is only a small clear
    /// action. Letting the capsule stay the single glass surface keeps the row
    /// coherent with the FABs beside it.
    ///
    /// `xmark` rather than the old `xmark.circle.fill`: the filled circle was
    /// itself a solid background, the very thing that clashed with the glass.
    /// Sub-26 keeps the original filled-circle look, where there is no glass for
    /// it to fight with.
    @ViewBuilder
    private var searchClearButton: some View {
        if #available(iOS 26.0, *) {
            Button { dismissSearch() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    // [T-ios-search-bar-glass-hit-hole] The frame alone was not
                    // a tap target: with `.buttonStyle(.plain)` and no fill,
                    // hit-testing follows the DRAWN GLYPH, so only the ~13pt
                    // strokes of the "xmark" were live and the rest of this box
                    // was a hole. Height goes to 44 (Apple's minimum) and
                    // `contentShape` makes the whole box tappable; the glyph is
                    // unchanged, so this is hit area only, no visual change.
                    // The bar is 56pt tall, so 44 fits without growing it.
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button { dismissSearch() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// [UI-261025-02] Search: opens the search bar at the bottom of the list.
    /// Hidden while that bar is open, and while there is nothing to search.
    @ViewBuilder
    var homeSearchToolbarButton: some View {
        if !sessions.isEmpty && !showSearchBar {
            // [T-ios-crash-objectdestroy-fab-uaf] Capture the channel only.
            Button { [fabActions] in
                fabActions.send(.openSearch)
            } label: {
                Label("Search chats...", systemImage: "magnifyingglass")
            }
        }
    }

    /// [UI-261025-02] New chat: a tap opens a new chat (the primary action);
    /// a long press opens the system menu with what the floating button's
    /// long press offered - a new chat with each model group. With no model
    /// groups it is a plain button. The system builds the long press (Menu
    /// primaryAction), so the item stays a real bar item.
    @ViewBuilder
    var homeNewChatToolbarButton: some View {
        let groups = Array(ProviderConfigStore.shared.config.modelGroups.prefix(10))
        // Menu / ForEach store their closures: hand them the channel, not
        // `self` (the stale ContentView copy crash family).
        let actions = fabActions
        if groups.isEmpty {
            Button { [actions] in
                actions.send(.newChat)
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
            }
        } else {
            Menu {
                Section(AppLocalized("New Chat with Group")) {
                    ForEach(groups) { group in
                        Button { [actions] in
                            actions.send(.newChatInGroup(group.id))
                        } label: {
                            Label(group.name, systemImage: "square.stack.3d.up")
                        }
                    }
                }
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
            } primaryAction: { [actions] in
                actions.send(.newChat)
            }
        }
    }

    /// [UI-261025-02] The bottom of the list: the search bar while searching,
    /// nothing otherwise (no floating buttons to make room for).
    @ViewBuilder
    var homeSearchRow: some View {
        if showSearchBar && !sessions.isEmpty {
            searchBar
                .padding(.horizontal)
                .padding(.bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The inline search bar, at the bottom of the list while searching.
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search chats...", text: $searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($searchFocused)
                .onChange(of: searchText) { _ in scheduleSearch() }
            searchClearButton
        }
        // [T-ios-search-bar-glass-hit-hole] Trailing padding is trimmed to 8
        // so the X button's 32pt-wide target sits close to the capsule edge;
        // leading keeps 18 for the magnifier.
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .modifier(SearchBarSurface())
        // [T-ios-search-bar-glass-hit-hole] `glassEffect(in:)` renders a
        // capsule but contributes no hit region, and this row sits in a
        // `safeAreaInset` over the List, so taps on the bar's empty parts fell
        // through to the cell underneath. The shape restores the hit region
        // (the enlarged X target in `searchClearButton` is the durable part).
        .contentShape(.capsule)
        .modifier(FABGlassMorphID(namespace: fabGlassNamespace))
        .onAppear { searchBarAppeared() }
    }

    // MARK: - Floating buttons (two columns)


    /// Glyph colour for the new-chat FAB.
    ///
    /// Was hardcoded `.white`, which worked when the button was an opaque
    /// mid-tone brand disc. Once the fill became 0.30-alpha glass the light-mode
    /// surface turned pale and a white glyph nearly vanished into it.
    ///
    /// Note this can't simply be `Color(UIColor.label)` like the search FAB uses:
    /// that FAB is glass on 26+ AND `secondarySystemBackground` below it, both
    /// light-ish surfaces, so `label` is right in every case. The new-chat FAB's
    /// sub-26 fallback is still the OPAQUE brand colour (183/175/150 light,
    /// 80/76/66 dark) — mid-tone in light mode, where `label` (near-black) has
    /// less contrast than the white that shipped there for years. So the choice
    /// is made per rendering path: adaptive on glass, unchanged white on the
    /// opaque fallback.
    private static var newChatIconColor: Color {
        if #available(iOS 26.0, *) {
            // Translucent glass: follow the interface style. Not pure black in
            // light mode — the brand surface is warm, so a slightly softened
            // near-black sits better on it than #000 while still reading clearly.
            return Color(UIColor { $0.userInterfaceStyle == .dark
                ? UIColor.white
                : UIColor(white: 0.13, alpha: 1) })
        } else {
            // Opaque brand disc, as before.
            return .white
        }
    }

    /// Circular FAB surface wrapping its `icon`.
    ///
    /// The icon has to be passed IN rather than `.overlay`-ed on afterwards:
    /// `.glassEffect` draws the material over the view it modifies, so an
    /// overlay applied to the surface ends up UNDER the glass and disappears
    /// (verified on device — the tinted disc rendered with no glyph, pixel
    /// variance ~1.2 across its centre). Putting the icon inside means the glass
    /// is the background and the glyph rides on top of it.
    ///
    /// iOS 26+: `.glassEffect(.regular[.tint], in: .circle)`. The old manual
    /// `.shadow` is dropped on that path on purpose — Liquid Glass renders its
    /// own shadow/edge, and stacking the hand-rolled one on top reads as a dark
    /// halo rather than depth. Sub-26 keeps the original opaque circle AND its
    /// shadow, unchanged.
    ///
    /// Unlike `FolderSurface`, live glass is safe here: the FAB floats in a
    /// `safeAreaInset` over a stable backdrop and never scrolls past
    /// heterogeneous content, so the flicker that forced that type onto a
    /// sampled constant does not apply.
    @ViewBuilder
    /// [T-ios-crash-objectdestroy-fab-uaf] `static`, deliberately.
    ///
    /// This is a pure function of its parameters — it reads no instance state.
    /// But as an INSTANCE method, calling it from inside `DraggableFAB`'s
    /// stored `label` closure captured `self`, which drags an entire
    /// ContentView struct copy into that closure's heap context. When SwiftUI
    /// tears the graph down it releases the closure, destroying the stale copy
    /// field by field — and its `@State` boxes are already gone. That is the
    /// `objectdestroy.90Tm` crash (owner: ContentView), still arriving on
    /// 1.14(21) after `e3579b381` fixed only the `onTap` half.
    ///
    /// Making it static removes the last `self` capture from `label`: every
    /// other reference in there is `Self.`-qualified, a singleton, or the
    /// `fabActions` channel, and `Namespace.ID` is a value type that copies.
    ///
    /// Keep it static. Adding an instance reference here silently reintroduces
    /// the capture and the crash.
    private static func fabCircleSurface<Icon: View>(
        tint: Color?,
        fallbackFill: Color,
        fallbackShadowOpacity: Double,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        if #available(iOS 26.0, *) {
            icon()
                .frame(width: 56, height: 56)
                .glassEffect(
                    tint.map { Glass.regular.tint($0) } ?? Glass.regular,
                    in: .circle
                )
                // [T-fab-glass-contextmenu-regression] Without this the long-press
                // menu on the new-chat FAB stops opening.
                //
                // The pre-glass label was `Circle().fill(...)`, a filled shape,
                // so its hit-test region was the whole 56x56 disc and
                // `.contextMenu` (attached to that same view) picked up a
                // long-press anywhere on the button. The glass version's content
                // is a bare `Image` — `.frame` only reserves space, and
                // `.glassEffect` draws a material without contributing a
                // hit-testable shape — so the only interactive pixels left were
                // the glyph's own strokes. A long press on the surrounding
                // (visually filled) area hit nothing and no menu appeared.
                //
                // Tapping still worked, which is what made this look like a
                // gesture-priority fight with glassEffect rather than a hit-test
                // hole: DraggableFAB re-applies `.frame` and `.onTapGesture` at
                // ITS level, one layer out, so taps were being caught there.
                // `.contextMenu` is the only one of the three attached inside.
                //
                // Restoring an explicit circular content shape gives the glass
                // surface the same hit region the filled Circle had. Applied
                // AFTER glassEffect so it covers the rendered disc.
                .contentShape(.circle)
                // …and the same shape again for the context-menu PREVIEW.
                // `.contentShape(_:)` only sets the INTERACTION region; the
                // lifted platter resolves its shape separately and otherwise
                // falls back to the view's rectangular bounds, which is what
                // showed a grey rounded-rect slab peeking out from under the
                // circular button on long press. `ChatMessageRow` already
                // declares the two shapes separately for the same reason.
                .contentShape(.contextMenuPreview, Circle())
        } else {
            Circle()
                .fill(fallbackFill)
                .overlay { icon() }
                .shadow(color: .black.opacity(fallbackShadowOpacity), radius: 8, x: 0, y: 4)
        }
    }

    @ViewBuilder
    var fabRow: some View {
        // [T-fab-glass-contextmenu-regression] NO GlassEffectContainer here.
        //
        // The row was briefly wrapped in `GlassEffectContainer(spacing: 10)` so the
        // search FAB and the expanded search bar (which share a `glassEffectID`)
        // would morph into one another like the system Dock. That container is what
        // broke the new-chat FAB's long-press "New Chat with Group" menu.
        //
        // Verified on device by A/B-ing the view tree with the debug inspector, same
        // screen both times, looking for views owning a `UIContextMenuInteraction`:
        //   with the container:  [WKContentView, UpdateCoalescingCollectionView]
        //   without it:          [WKContentView, HostingView, UpdateCoalescingCollectionView]
        // The `HostingView` that hosts this row only gets its context-menu
        // interaction when the container is absent — inside it, SwiftUI never
        // materialises one, so no long press can ever raise the menu no matter how
        // the hit region is shaped. (That is why the earlier `.contentShape(.circle)`
        // fix did not help: it widened a hit region for an interaction that was
        // never created.)
        //
        // Dropping the container costs only the FAB→search-bar morph animation,
        // which falls back to the scale+opacity transition the row already declares.
        // The glass MATERIAL is unaffected — `.glassEffect` does not require a
        // container, and the FABs still render as glass (verified by screenshot).
        fabRowContent
    }

    /// [UI-261024-01] Space between the two buttons of the group, and
    /// between the expanded search bar and the new-chat button.
    private static let fabGroupSpacing: CGFloat = 12
    /// How far (points, including the fling) the group has to be dragged
    /// towards the other edge to move there.
    private static let fabGroupSwitchDistance: CGFloat = 140

    /// [UI-261025-09] The floating buttons along the bottom of the list
    /// column (not in iPhone Duo's vertical bar, which uses bottom-bar items -
    /// FIX-261027-01): new chat
    /// in one bottom corner - the trailing one by default, the leading one if
    /// the user dragged it there (`fabOnLeft`, "on the leading edge") - and
    /// search in the other, as the floating buttons on iPhone were before
    /// UI-261024-01 stacked them. While searching, the search bar fills the
    /// row beside new chat. Both stay inside the column: aligned to its
    /// leading / trailing edge and padded by the system margin, inside the
    /// safe area, so they mirror in right-to-left and never cross the
    /// boundary line.
    /// - Dragging new chat towards the other edge moves it there and search
    ///   to this one (`fabGroupDrag`); only new chat follows the finger.
    /// - The List's bottom inset (this row lives in its `safeAreaInset`) is
    ///   the row's height, so the last rows scroll clear of it, and the inset
    ///   follows the keyboard.
    /// - On a half-folded iPhone Duo the row moves a little off the hinge
    ///   (`avoidingFold`).
    ///
    /// Every closure captures Bindings or the `fabActions` channel only, never
    /// `self` - see `fabCircleSurface` ([T-ios-crash-objectdestroy-fab-uaf]).
    @ViewBuilder
    private var fabRowContent: some View {
        let showsSearch = !sessions.isEmpty
        let newChat = newChatFAB
            .offset(x: fabDragOffset)
            .simultaneousGesture(fabGroupDrag)
        HStack(spacing: Self.fabGroupSpacing) {
            if fabOnLeft { newChat }
            if showsSearch && showSearchBar {
                searchBar
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity),
                        removal: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity)
                    ))
            } else {
                if showsSearch && fabOnLeft { Spacer(minLength: 0) }
                if showsSearch {
                    searchFAB
                        .transition(.scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
                }
                if !(showsSearch && fabOnLeft) { Spacer(minLength: 0) }
            }
            if !fabOnLeft { newChat }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
        .avoidingFold()
        // [T-tts-capsule-home-fab] The read-aloud capsule rests in a bottom
        // corner too. Inside a chat the input bar and scroll buttons are
        // registered obstacles and lift it clear; on the home list nothing
        // was, so every return to the list dropped the capsule onto a FAB.
        // The whole row is the obstacle.
        .capsuleProtectedFrame("homeFAB")
        .padding(.bottom)
    }

    /// The new-chat button: tap opens a new chat, long press offers the
    /// model groups.
    private var newChatFAB: some View {
        Self.fabCircleSurface(
            tint: Self.newChatGlassTint,
            fallbackFill: Self.newChatBrandColor,
            fallbackShadowOpacity: 0.2
        ) {
            Image(systemName: {
                if #available(iOS 17.0, *) { return "bubble.left.and.text.bubble.right" }
                return "plus.message.fill"
            }())
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Self.newChatIconColor)
        }
        .frame(width: 56, height: 56)
        .contextMenu {
            let groups = Array(ProviderConfigStore.shared.config.modelGroups.prefix(10))
            // ForEach stores its content closure: hand it the channel, not
            // `self` (a reference to `fabActions` inside it would capture the
            // whole ContentView).
            let actions = fabActions
            if !groups.isEmpty {
                Section(AppLocalized("New Chat with Group")) {
                    ForEach(groups) { group in
                        Button { [actions] in
                            actions.send(.newChatInGroup(group.id))
                        } label: {
                            Label(group.name, systemImage: "square.stack.3d.up")
                        }
                    }
                }
            }
        }
        // [T-ios-crash-objectdestroy-fab-uaf] Capture ONLY the channel; the
        // receiver checks the live drag state.
        .onTapGesture { [fabActions] in fabActions.send(.newChat) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalized("New Chat"))
        .accessibilityAddTraits(.isButton)
    }

    /// The search button, in the corner new chat is not in.
    private var searchFAB: some View {
        Self.fabCircleSurface(
            tint: nil,
            fallbackFill: Color(UIColor.secondarySystemBackground),
            fallbackShadowOpacity: 0.15
        ) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Color(UIColor.label))
        }
        .modifier(FABGlassMorphID(namespace: fabGlassNamespace))
        .frame(width: 56, height: 56)
        .onTapGesture { [fabActions] in fabActions.send(.openSearch) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalized("Search chats..."))
        .accessibilityAddTraits(.isButton)
    }

    /// Dragging the group towards the other edge moves it there (the
    /// `fabOnLeft` preference, "leading edge"). While a drag is under way the
    /// two did-drag flags tell the action receiver to ignore the tap that ends
    /// it. Captures Bindings only.
    private var fabGroupDrag: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { [offset = $fabDragOffset, didDrag = $fabDidDrag, searchDidDrag = $searchDidDrag] value in
                didDrag.wrappedValue = true
                searchDidDrag.wrappedValue = true
                offset.wrappedValue = value.translation.width
            }
            .onEnded { [onLeading = $fabOnLeft, offset = $fabDragOffset, didDrag = $fabDidDrag,
                        searchDidDrag = $searchDidDrag, rightToLeft = layoutIsRightToLeft] value in
                // Screen x grows to the right; "towards the trailing edge" is
                // rightwards left-to-right and leftwards right-to-left.
                let towardTrailing = rightToLeft ? -value.predictedEndTranslation.width
                                                 : value.predictedEndTranslation.width
                var moveToLeading = onLeading.wrappedValue
                if onLeading.wrappedValue, towardTrailing > Self.fabGroupSwitchDistance { moveToLeading = false }
                if !onLeading.wrappedValue, -towardTrailing > Self.fabGroupSwitchDistance { moveToLeading = true }
                let changed = moveToLeading != onLeading.wrappedValue
                withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                    onLeading.wrappedValue = moveToLeading
                    offset.wrappedValue = 0
                }
                if changed { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    didDrag.wrappedValue = false
                    searchDidDrag.wrappedValue = false
                }
            }
    }
}
