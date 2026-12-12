package com.openminis.app.data

/**
 * [FEAT-261113-06] The session icons (a session's `category`), in one place:
 * the edit sheet's tiles, the title model's prompt and the CLI's `--icon`
 * list all read this. Port of iOS `SessionCategoryCatalog`
 * (ChatStoreModels.swift); SessionCategoryCatalogTest compares the keys,
 * labels, definitions and distinctions with that file word for word.
 *
 * Keys are only ever added: a key is a free string that travels in backups
 * and to other platforms, and an old build draws an unknown one as the
 * default icon.
 */
object SessionCategoryCatalog {

    data class Entry(
        val key: String,
        /** English label, shown on the tile. */
        val label: String,
        /** One sentence for the title model. */
        val definition: String,
    )

    /**
     * The icon of a sub agent's own session. Set by rule when the session is
     * created (it has a parent), never by the model for that session.
     */
    const val AGENT = "agent"

    val entries: List<Entry> = listOf(
        Entry("code", "Code", "Writing or changing code, scripts or configs; build errors; how to implement something."),
        Entry("bug", "Bug", "Diagnosing or fixing something broken: a crash, a hang, wrong behaviour, a regression, reading logs to find a cause."),
        Entry("review", "Review", "Reviewing or triaging existing work: pull requests, issues, diffs, release checks, changelogs."),
        Entry("devops", "DevOps", "Servers, networks, proxies, routers, NAS, DNS, SSH, containers, deployment."),
        Entry("device", "Device", "Hands-on work with a phone, computer or gadget: real-device testing, ADB, flashing, firmware, hardware and its specs."),
        Entry("agent", "Agent", "Dispatching or supervising AI agents, workers or sub agents; the assistant's own skills and automation."),
        Entry("writing", "Writing", "Drafting or editing prose: articles, messages, documents, summaries."),
        Entry("research", "Research", "Looking things up and comparing sources: products, news, technologies, facts."),
        Entry("analysis", "Analysis", "Working through data or numbers: statistics, measurements, reports, charts."),
        Entry("creative", "Creative", "Stories, poems, role play, brainstorming names or ideas."),
        Entry("chat", "Chat", "Casual conversation with no task."),
        Entry("math", "Math", "Mathematics and calculation problems."),
        Entry("translation", "Translation", "Translating between languages or explaining wording."),
        Entry("health", "Health", "Health, fitness, sleep, diet, medical questions."),
        Entry("finance", "Finance", "Money: budgets, bills, taxes, investments, prices of assets."),
        Entry("travel", "Travel", "Trips, routes, tickets, places to visit."),
        Entry("education", "Education", "Learning a subject, courses, exams, explanations for study."),
        Entry("design", "Design", "Visual or product design: layouts, images, logos, UI look."),
        Entry("productivity", "Productivity", "Email, calendar, reminders, to-dos, notes, account setup and connecting everyday apps and services."),
        Entry("support", "Support", "An end user asking for help with their own device or account: sign-in, recovery, subscriptions, a setting that will not work."),
        Entry("other", "Other", "Fits none of the above."),
    )

    val keys: List<String> = entries.map { it.key }

    /** Pairs the model mixes up, said once each. */
    val distinctions: List<String> = listOf(
        "Fixing a crash or a bug is bug, not code; writing new code is code.",
        "Reviewing pull requests or issues is review, not code.",
        "Setting up a server, network or proxy is devops, not code and not support.",
        "Testing on a real device or using ADB is device; a user who cannot sign in or recover an account is support.",
        "Email is productivity.",
        "Use other only when nothing fits; support is not a catch-all.",
        "A \"Group:\" line names the folder the conversation is filed in. Treat it as a hint about the topic; the conversation decides.",
    )

    /**
     * What the title model is given: one line per category, then the
     * distinctions. Fixed text, so it stays in the prompt's stable prefix.
     */
    val promptSection: String = (
        listOf("Categories (answer with the key before the colon):") +
            entries.map { "- ${it.key}: ${it.definition}" } +
            listOf("Telling them apart:") +
            distinctions.map { "- $it" }
        ).joinToString("\n")

    /**
     * The model's answer as a stored value: a known key (any letter case,
     * blanks trimmed), or null - an answer outside the list is no icon, not
     * an unknown string stored for good.
     */
    fun normalized(raw: String?): String? {
        val key = raw?.trim()?.lowercase() ?: return null
        return key.takeIf { it in keys }
    }

    /**
     * The "Group:" line added to the title model's input, or "" when the
     * session is in no group (the input is then exactly what it was). Kept
     * to one line: a group name is the user's free text.
     */
    fun groupLine(folderName: String?): String {
        val name = folderName.orEmpty().replace(Regex("\\s+"), " ").trim()
        return if (name.isEmpty()) "" else "Group: ${name.take(GROUP_NAME_MAX)}\n\n"
    }

    private const val GROUP_NAME_MAX = 60

    // ── Picker ──────────────────────────────────────────────────────────

    /** Above this many tiles the edit sheet shows "Recent" over "All Icons". */
    const val SINGLE_TIER_LIMIT = 20
    val usesRecentTier: Boolean get() = keys.size > SINGLE_TIER_LIMIT
    const val RECENT_LIMIT = 8

    /** How many of the latest sessions "Recent" looks at. */
    const val RECENT_WINDOW = 60

    /**
     * The icons used most among the latest sessions ([recentCategories],
     * newest first), most used first; ties keep the more recent one first.
     * Unknown and empty values are skipped.
     */
    fun recentKeys(recentCategories: List<String?>, limit: Int = RECENT_LIMIT): List<String> {
        val count = HashMap<String, Int>()
        val firstSeen = HashMap<String, Int>()
        for ((i, key) in recentCategories.withIndex()) {
            if (key == null || key !in keys) continue
            count[key] = (count[key] ?: 0) + 1
            firstSeen.putIfAbsent(key, i)
        }
        return count.keys
            .sortedWith(compareByDescending<String> { count.getValue(it) }.thenBy { firstSeen.getValue(it) })
            .take(limit)
    }
}

/**
 * [FEAT-261113-06] Who chose a session's icon: `sessions.category_source`.
 * NULL = unknown (set before the column existed, or by an older build).
 * Wire name `categorySource`, values as on iOS (`CategorySource`).
 */
object CategorySource {
    /** The user picked it (edit sheet, `--icon`). Never replaced automatically. */
    const val MANUAL = "manual"

    /** The title model picked it. */
    const val AUTO = "auto"

    /** A fixed rule did (a sub agent's session is `agent`). */
    const val RULE = "rule"

    fun normalized(raw: String?): String? = raw.takeIf { it == MANUAL || it == AUTO || it == RULE }

    /**
     * Whether an automatic pass (title generation, "Regenerate Icon", a bulk
     * re-classification) may replace the icon. Unknown counts as automatic:
     * before the column existed almost every icon was.
     */
    fun automaticMayReplace(source: String?): Boolean = source != MANUAL && source != RULE

    /**
     * The source after the user saved the edit sheet or passed `--icon`:
     * manual only when the icon actually changed (saving a new title with the
     * icon untouched is not a choice of icon); the default icon ("" / null)
     * hands the session back to automatic. [USER_SAVE_SOURCE_SQL] is the
     * same rule inside the UPDATE.
     */
    fun afterUserSave(oldCategory: String?, newCategory: String?, oldSource: String?): String? {
        val old = oldCategory.orEmpty()
        val new = newCategory.orEmpty()
        if (new == old) return normalized(oldSource)
        return if (new.isEmpty()) null else MANUAL
    }

    /**
     * The source of a restored backup record. A record from a build without
     * the field says nothing about it, so this device keeps what it recorded
     * for the same icon rather than erase it; no icon has no source.
     */
    fun afterRestore(incomingCategory: String?, incomingSource: String?, existingCategory: String?, existingSource: String?): String? {
        if (incomingCategory.isNullOrEmpty()) return null
        return normalized(incomingSource)
            ?: normalized(existingSource).takeIf { existingCategory == incomingCategory }
    }

    // SQL of the writers (Room @Query needs compile-time strings). Every SET
    // expression of one UPDATE reads the row as it was before the statement.

    private const val USER_SAVE_SOURCE_SQL =
        "category_source = CASE WHEN COALESCE(category, '') = COALESCE(:category, '') THEN category_source " +
            "WHEN COALESCE(:category, '') = '' THEN NULL ELSE 'manual' END"

    /** The user's save of title and icon; the icon as given, NULL included. */
    const val USER_SAVE_TITLE_AND_ICON_SQL =
        "UPDATE sessions SET title = :title, $USER_SAVE_SOURCE_SQL, category = :category, updated_at = :updatedAt WHERE id = :id"

    /** The user's choice of icon alone (`--icon` on an untitled session). */
    const val USER_SAVE_ICON_SQL =
        "UPDATE sessions SET $USER_SAVE_SOURCE_SQL, category = :category, updated_at = :updatedAt WHERE id = :id"

    /**
     * Title generation: the title always; icon and source only when no user
     * choice or rule stands. A NULL :category keeps the icon.
     */
    const val AUTO_TITLE_SQL =
        "UPDATE sessions SET title = :title, " +
            "category = CASE WHEN category_source IN ('manual','rule') THEN category ELSE COALESCE(:category, category) END, " +
            "category_source = CASE WHEN category_source IN ('manual','rule') THEN category_source " +
            "WHEN :category IS NOT NULL THEN 'auto' ELSE category_source END, " +
            "updated_at = :updatedAt WHERE id = :id"

    /**
     * Re-classification: the icon alone. The title is not touched and a
     * user's choice or a rule is not replaced. `updated_at` moves by one
     * millisecond: enough for the change to win a later merge, too little to
     * reorder the list.
     */
    const val AUTO_ICON_SQL =
        "UPDATE sessions SET category = :category, category_source = 'auto', updated_at = updated_at + 1 " +
            "WHERE id = :id AND (category_source IS NULL OR category_source NOT IN ('manual','rule')) " +
            "AND (category IS NULL OR category != :category)"

    /**
     * Sub agent sessions made before the rule existed. Local only and safe
     * to run again: it touches only children that have no icon.
     */
    const val BACKFILL_AGENT_SQL =
        "UPDATE sessions SET category = 'agent', category_source = 'rule' " +
            "WHERE parent_session_id IS NOT NULL AND (category IS NULL OR category = '')"
}
