package com.openminis.app.ui.sessions

/**
 * [PAR-261117-01] Folders in select mode (iOS FEAT-261117-02, 8e41ffec1).
 * Pure.
 *
 * In select mode a folder has a fold of its own: every folder starts folded
 * each time select mode is entered, any number can be opened with the
 * header's arrow, and the state is dropped when select mode ends. The fold
 * the user left in the normal list is neither read nor written.
 *
 * The header's circle works on the folder's whole membership, not on the
 * rows on screen - a folded folder is selected in full - and the header
 * shows selected / total.
 *
 * Search results keep the search's own fold and select the matching rows,
 * in select mode too: this rule does not apply there.
 */
object SelectModeFolders {
    /** Whether the rule is in force. */
    fun applies(isSelecting: Boolean, searchResultsActive: Boolean): Boolean = isSelecting && !searchResultsActive

    /** The fold of [folderId] while the rule is in force. */
    fun collapsed(folderId: String, expanded: Set<String>): Boolean = folderId !in expanded

    /** The arrow's tap: only the fold changes. */
    fun afterArrowTap(expanded: Set<String>, folderId: String): Set<String> =
        if (folderId in expanded) expanded - folderId else expanded + folderId

    /** How many of the folder's [members] are selected. */
    fun selectedCount(members: Collection<String>, selected: Set<String>): Int = members.count { it in selected }

    /** The circle is ticked when the folder has members and every one is selected. */
    fun ticked(members: Collection<String>, selected: Set<String>): Boolean =
        members.isNotEmpty() && selected.containsAll(members)

    /**
     * The circle's tap: a fully selected folder is deselected, anything else
     * is selected in full. Chats outside the folder keep their state.
     */
    fun afterCircleTap(selected: Set<String>, members: Collection<String>): Set<String> =
        if (ticked(members, selected)) selected - members.toSet() else selected + members

    /** "3/12", the count the header shows. */
    fun countLabel(members: Collection<String>, selected: Set<String>): String =
        "${selectedCount(members, selected)}/${members.size}"
}
