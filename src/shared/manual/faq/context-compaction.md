# 上下文窗口与压缩 / context window and compaction
keywords: 上下文, context, 上下文窗口, context window, contextWindow, contextWindowOverride, 压缩, compact, compaction, 自动压缩, auto-compact, 手动压缩, /compact, Compact Messages, Compact Above, 撤销压缩, Revert Compact, 分割线, 上下文满了, Context full, 上下文快满, 变黄, 变红, 70%, 80%, 最大输出, Max Output Tokens, 限制上下文窗口, Limit Context Window, contextLimitTokens, 中转站, 反代, 变慢, 压缩失败, 压缩用哪个模型
kind: faq
platform: ios,macos
source: src/ios/Agent/Chat/ContextPolicy.swift, src/ios/Agent/Chat/AIChatViewModel+Compaction.swift, src/ios/Agent/Chat/AIChatViewModel+Send.swift, src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift, src/ios/Agent/Chat/ChatModels.swift, src/ios/Agent/Chat/AIChatViewModel+Misc.swift, src/ios/Views/Chat/AIChatView/AIChatView.swift, src/ios/Views/Chat/AIChatView/Sheets/CompactSummarySheet.swift, src/ios/Views/Chat/AIChatView/Toolbar/ChatToolbarHost.swift, src/ios/Views/Providers/ProviderInstanceDetailView.swift, src/ios/Views/Providers/ModelGroupDetailView.swift, src/ios/Shared/Config/Collections/ModelsCollection.swift, src/ios/Shared/Config/Collections/GroupsCollection.swift, src/ios/Providers/LLMTypes.swift
see_also: errors/context-errors.md, config/providers.md, cli/minis-config.md

## Which window counts
- Window = the model's context window, unless the chat's model group has "Limit Context Window" (限制上下文窗口) on with a smaller value; then the group limit counts.
- Model window source: user override → models.dev / provider API → id heuristic → 128000 when nothing matches. Relay / custom model ids often fall to 128K, so compaction starts too early (or too late) until the user sets the real value.
- Composer colour: from the last request's reported input tokens ÷ window. Below 70% nothing; 70–80% orange numbers and amber glow; 80%+ red glow. After a turn the composer placeholder can show `Context N% used · X / Y` (上下文已用). Colour is a hint only; it does not trigger anything.

## When compaction happens (not a flat 80%)
Thresholds by window (native model window):
| window | auto-compact at | other |
|---|---|---|
| < 32K | never | "Context Full" dialog at 90% |
| 32K–64K | never | "Context Full" dialog at window − 10K; past the window → compact dialog |
| 64K–128K | window − 10K | |
| ≥ 128K | window − 20K | e.g. 1M → about 980K |
With a group "Limit Context Window" cap the line is 85% of the cap (always auto-compact capable). So the practical way to compact earlier is a lower cap or a lower model context window.
- Before send, over the line: dialog "Context Near Capacity" (上下文接近容量上限) with Compact & Send / Compact & Enable Auto-Compact / Cancel. "Compact & Enable Auto-Compact" makes later chats compact without asking (global, default off). Turn it off again in Settings → Appearance → Context → Auto-Compact (自动压缩), or `minis-config set chat.autoCompact false`; open chats follow the change on their next send.
- During a running agent turn: compacts by itself, up to 3 times per turn, then keeps going if the request still fits the window, else stops with the "Context is full…" notice.
- Before any summary, Minis first trims: old reasoning emptied, large tool results/arguments moved to disk. Many long runs never need a summary.

## Manual compaction
- Chat "…" menu → Compact Messages (压缩消息), or type `/compact`: compacts everything except the last 3 user turns.
- Long-press an assistant reply → Compact Above (压缩以上内容): compacts up to that message. Not available while a reply is running.
- Result: a divider "N messages compacted"; older messages turn grey. The summary of earlier compactions is merged into the new one.

## Undo
Tap the ⓘ on the divider → Compact Summary (压缩摘要) sheet → Revert Compact (撤销压缩) → Revert. The latest summary is dropped and its messages become active again (the previous compaction, if any, comes back). Not while a reply or a compaction is running. Reverting can put the chat over the window again. The "Compact Above" confirmation says how to undo it (the info button on the divider → Revert Compact).

## Which model compacts
The chat's current model; there is no separate compaction-model setting. If it fails with a quota / auth / capacity error, Minis tries the next members of the chat's group (a chat on a single model borrows the default group's members); a fallback that succeeds becomes the chat's model. Too-large input is retried in smaller segments.

## Set window / max output for a custom or relay model
- Settings → AI Providers (AI 服务商) → provider → tap the model → Model Details (模型详情) → Capabilities: Context Window (上下文窗口), Max Output Tokens (最大输出 Token 数). Empty = auto-detected / provider default.
- minis-config: `models.<id>.contextWindowOverride` (0 clears), `models.<id>.maxOutputTokens` (0 = default); `models.<id>.contextWindow` is read-only (effective value). Group cap: `groups.<id>.contextLimitTokens` (0 = no limit).
- Edits apply to the next request, also inside a running chat.

## When compaction fails
Status line `Compaction failed: <reason>` (or `Compaction failed after retrying in segments: …`). Timeouts: no data for 120 s, or 15 min total. What to do: retry, switch the chat to a model with a larger window, or start a new session; if it keeps failing send the user's logs (errors/context-errors.md).

## Why long chats get slow
Every request re-sends the active history, and thinking models also replay earlier reasoning, so requests grow large and slower. Compact, lower the window, or start a new session.

## 常见问法
- 上下文满了怎么办 / 已经满了,压缩不了
- 自动压缩是有阈值吗?默认多少 / 1M 上下文 80% 很难触发
- 输入框变黄是什么意思
- 怎么撤销压缩
- 压缩是默认什么模型?能不能单独选压缩模型
- 中转/反代模型被当 128K,过早压缩 / 怎么改上下文窗口和最大输出
- 开了自动压缩也没用,老报 400
- gpt 没法压缩,要么特别慢要么直接失败
- 对话越来越慢
