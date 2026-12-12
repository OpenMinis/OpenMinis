//
//  ContentView+Search.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  ContentView, search: debounced session search (titles, then message
//  content), dismissing it, and focusing the field (Cmd-F).
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

extension ContentView {
    // MARK: - Search Bar

    func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            // [PERF-261030-01] The search is over: the refresh it held back.
            flushRefreshDeferredForSearch()
            searchMatchedIds = nil
            searchMatchSnippets = [:]
            searchMatchedFolderIds = []
            searchFolderPages = [:]
            searchCollapsedFolderIds = []
            return
        }
        // [FEAT-261024-04] A search resets the Unread section's "Show N More".
        if UnreadSectionModel.shared.showAll { UnreadSectionModel.shared.showAll = false }
        // [INV-261022-05] The task reads and writes through projected Bindings
        // (live values, as before) instead of holding a ContentView copy for
        // the debounce and the search - see folderShowMoreRow.
        searchTask = Task { [folders = $folders, sessions = $sessions,
                             searchMatchedFolderIds = $searchMatchedFolderIds,
                             searchFolderPages = $searchFolderPages,
                             searchCollapsedFolderIds = $searchCollapsedFolderIds,
                             searchMatchedIds = $searchMatchedIds,
                             searchMatchSnippets = $searchMatchSnippets] in
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled else { return }
            let results = await ChatStore.shared.searchSessions(query: query)
            if !Task.isCancelled {
                // [T-search-folder-expand] A folder whose name matches brings
                // all its members along — the folder is the reason they match.
                // [T-search-multi-keyword] ... for any of the keywords, the
                // same OR rule the sessions are matched by.
                let terms = SearchKeywords.terms(query)
                let folderHits = Set(folders.wrappedValue.filter {
                    SearchKeywords.firstHit(in: $0.name, terms: terms) != nil
                }.map(\.id))
                var ids = Set(results.map(\.session.id))
                if !folderHits.isEmpty {
                    ids.formUnion(sessions.wrappedValue.filter { $0.folderId.map(folderHits.contains) == true }.map(\.id))
                }
                searchMatchedFolderIds.wrappedValue = folderHits
                searchFolderPages.wrappedValue = [:]
                searchCollapsedFolderIds.wrappedValue = []
                searchMatchedIds.wrappedValue = ids
                // [T-search-hit-line] sessionId → the line that holds the
                // query, for every session with a message hit — including
                // those whose title matched too, so the row shows where in the
                // conversation the keyword is. Title-only matches keep the
                // normal preview under the highlighted title.
                var snippets: [String: String] = [:]
                for r in results {
                    if let snip = r.matchSnippet, !snip.isEmpty {
                        snippets[r.session.id] = snip
                    }
                }
                searchMatchSnippets.wrappedValue = snippets
            }
        }
    }

    func dismissSearch() {
        withAnimation(.easeInOut(duration: 0.2)) { showSearchBar = false }
        searchText = ""
        searchMatchedIds = nil
        searchMatchSnippets = [:]
        searchMatchedFolderIds = []
        searchFolderPages = [:]
        searchCollapsedFolderIds = []
        searchTask?.cancel()
        searchFocused = false
        searchRefocusOnReturn = nil
        flushRefreshDeferredForSearch()
    }

    /// [PERF-261030-01] Runs the after-pop refresh skipped while searching
    /// (scheduleOutgoingPreviewRefresh), once the search ends.
    func flushRefreshDeferredForSearch() {
        guard outgoingRefreshDeferredForSearch else { return }
        outgoingRefreshDeferredForSearch = false
        refreshSessionList()
    }

    /// [PERF-261030-01] On a push from the search results: was the field first
    /// responder? Only then does it take focus again on the way back.
    func noteSearchFocusForNavigation() {
        guard !navigationPath.isEmpty, showSearchBar, searchRefocusOnReturn == nil else { return }
        searchRefocusOnReturn = searchFocused
    }

    /// [PERF-261030-01] The search bar appeared: opened (focus it, as before),
    /// or back from a chat - then focus only if it had focus when the chat was
    /// opened. Focusing unconditionally raised the keyboard a second time on
    /// the way back, during the pop, after the user had put it away.
    func searchBarAppeared() {
        if let restore = searchRefocusOnReturn {
            searchRefocusOnReturn = nil
            if restore { searchFocused = true }
        } else {
            searchFocused = true
        }
    }

    /// [T-ios-search-focus-sticky] Auto-exit the search bar when the user
    /// navigates into a session (or starts a new chat) WITHOUT having typed an
    /// actual query. Rationale: tapping the search field then tapping a chat
    /// without searching used to leave the field revealed + focused on return,
    /// forcing a manual tap on the ✕. If there IS a non-blank query, we keep the
    /// search state intact so the user returns to their results. Whitespace-only
    /// text counts as empty. No-op when the search bar isn't shown.
    func dismissSearchIfEmptyOnNavigate() {
        guard showSearchBar else { return }
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dismissSearch()
    }

    /// Reveal the search bar (if hidden) and focus its text field. Bound to the
    /// hardware ⌘F shortcut while the session list is on screen. Focusing inside
    /// the reveal animation is unreliable, so set focus on the next runloop tick
    /// once the field exists in the view tree.
    func focusSearch() {
        if !showSearchBar {
            withAnimation(.easeInOut(duration: 0.2)) { showSearchBar = true }
        }
        DispatchQueue.main.async { searchFocused = true }
    }
}
