import Foundation

enum ThinkingLevelCatalog {
    private static let rules: [(match: (String) -> Bool, max: ThinkingLevel)] = [
        // GPT-5.6 sol/terra/luna all reach .max. (.ultra is a client-side
        // "Max + orchestration" concept — the wire effort tops out at "max",
        // reasoningEffort(for:level:) maps both .max and .ultra to "max".)
        // gpt-6-astra advertises an "ultra" wire level too; deliberately NOT
        // special-cased — same .max ceiling as gpt-5.6-sol/terra, the wire
        // mapping (.max/.ultra → "max") is shared and unchanged.
        ({ $0.hasPrefix("gpt-6-astra") }, .max),
        // [T-gpt6-sol-luna] gpt-6-sol / gpt-6-luna: same .max ceiling, same
        // reasoning as astra above. Sol's registry entry drops "ultra" from its
        // declared levels (the backend rejects that tier, exactly as for
        // gpt-5.6-sol) — and a `.max` ceiling is precisely how that is
        // expressed here: `selectableThinkingLevels` stops at .max, so .ultra is
        // never offered, and the wire mapping folds .max/.ultra to "max" anyway.
        // No separate ultra-exclusion is needed or wanted.
        ({ $0.hasPrefix("gpt-6-sol") || $0.hasPrefix("gpt-6-luna") }, .max),
        // [T-gpt61-sol] gpt-6.1-sol: its own rule because "gpt-6-sol" is not a
        // prefix of "gpt-6.1-sol" (the rule above never matched it, leaving the
        // model with no declared ceiling). Registry levels are low…max, so the
        // same .max ceiling; the dash spelling covers relays that normalise
        // dots to dashes.
        ({ $0.hasPrefix("gpt-6.1-sol") || $0.hasPrefix("gpt-6-1-sol") }, .max),
        // [FIX-261030-06] gpt-6.1-terra: models.dev (openai provider) declares
        // effort none/low/medium/high/xhigh/max, so .max like 6.1-sol. Without
        // the rule the id matched nothing ("gpt-5.6-terra" is not its prefix)
        // and the ceiling fell to `ruleTop ?? .xhigh`, hiding Max.
        ({ $0.hasPrefix("gpt-6.1-terra") || $0.hasPrefix("gpt-6-1-terra") }, .max),
        ({ $0.hasPrefix("gpt-5.6-sol") || $0.hasPrefix("gpt-5.6-terra") }, .max),
        ({ $0.hasPrefix("gpt-5.6-luna") }, .max),
        ({ $0.hasPrefix("gpt-5.5") }, .xhigh),
        // MiMo ships BOTH id spellings in the wild: catalog docs say
        // "MiMo-2.5" but the live API (api.xiaomimimo.com /v1/models) returns
        // "mimo-v2.5" / "mimo-v2.5-pro" — the old "mimo-2.5" substring missed
        // those, so the wrapper clamp passed xhigh straight through to a
        // backend that 400s on it (verified on-device 2026-07-21). Match the
        // family, not one spelling.
        ({ $0.contains("mimo") || $0.contains("agnes") }, .high),
        // ByteDance seed (Volcano Ark "seed-1.6…"/"seed-2.0…", OpenRouter
        // "bytedance-seed/…"): rejects xhigh with "Invalid reasoning_effort:
        // xhigh" — the field report behind T-fallback-thinking-preclamp. Ark's
        // ladder tops out at high.
        ({ $0.contains("seed-") || $0.contains("bytedance-seed") }, .high),
        // Claude Opus 4.x — model IDs use hyphens (claude-opus-4-8) in the
        // built-in catalog but third-party proxies may return dots
        // (claude-opus-4.8). Normalize to match both.
        ({ Self.normalizedHasPrefix($0, "claude-opus-4") }, .max),
        // [T-anthropic-opus55-ceiling] Claude Opus 5.x — same ceiling, and the
        // rule is load-bearing for `claude-opus-5-5` specifically.
        //
        // `claude-opus-5` IS in models-dev-api.json, so its ceiling already
        // comes from the declared effort tiers and this rule never fires for it.
        // `claude-opus-5-5` is NOT (verified: the catalog carries
        // claude-opus-5, -5-fast and -5-thinking, no -5-5), so
        // `selectableThinkingLevels` is empty for it and
        // `LLMModel.catalogMaxThinkingLevel` falls through to
        // `ruleTop ?? .xhigh`. Without a rule here `ruleTop` was nil and the
        // ceiling silently became .xhigh — Max simply never appeared in the
        // picker, with no error anywhere. Same class as the gpt-5.6-sol case the
        // comment above describes, reached by the other branch.
        ({ Self.normalizedHasPrefix($0, "claude-opus-5") }, .max),
        // [T-anthropic-sonnet55] Claude Sonnet 5.5 declares low…max upstream.
        // It is not in models-dev-api.json; today the stage-3 prefix fallback
        // borrows claude-sonnet-5's tiers (which include max), but if that
        // lookup misses, `catalogMaxThinkingLevel` falls to `ruleTop ?? .xhigh`
        // and Max silently vanishes from the picker — the Opus 5.5 trap above.
        // Scoped to 5-5 on purpose: claude-sonnet-5 itself is in the catalog.
        // Like the claude-opus rules it matches direct ids only (incl. the
        // dotted `claude-sonnet-5.5`), not vendor-prefixed relay ids such as
        // `anthropic/claude-sonnet-5.5`: a rule can RAISE a ceiling above a
        // model's declared tiers, and such relays speak their own ladder.
        ({ Self.normalizedHasPrefix($0, "claude-sonnet-5-5") }, .max),
        // [FIX-261110-02] Claude Fable 5.2 declares low…max upstream and is not
        // in models-dev-api.json either: the same trap as Sonnet 5.5 above.
        ({ Self.normalizedHasPrefix($0, "claude-fable-5-2") }, .max),
        // [T-deepseek-flash-scope] GH#356. DeepSeek's ladder is
        // ["low","high","max"] — no xhigh, which it rejects the same way Ark's
        // seed models do.
        //
        // This is a FALLBACK, and deliberately so: when models.dev resolves
        // (it does today for both ids — `deepseek-v4-flash` under the official
        // `deepseek` provider, `deepseek-flash` via the cross-provider index),
        // `selectableThinkingLevels` already derives the ceiling from the
        // declared tiers and this rule is never consulted. It earns its keep
        // only when that lookup misses — a custom relay publishing the id under
        // its own name, a snapshot that has drifted, or a future
        // `deepseek-flash-lite` the catalog has not seen yet — where without it
        // the ceiling defaults to `.xhigh` and the UI offers a tier the backend
        // refuses.
        //
        // `.max` is the ceiling because DeepSeek does accept "max"; the wire
        // path separately snaps an xhigh REQUEST down to "high" via
        // clampEffort, which is the nearest declared tier at or below it.
        ({ $0.contains("deepseek-flash") || $0.contains("deepseek-v4") }, .max),
    ]

    static func declaredMaxLevel(for modelId: String) -> ThinkingLevel? {
        let lid = modelId.lowercased()
        return rules.first { $0.match(lid) }?.max
    }

    private static func normalizedHasPrefix(_ id: String, _ prefix: String) -> Bool {
        let normalized = id.replacingOccurrences(of: ".", with: "-")
        return normalized.hasPrefix(prefix)
    }
}
