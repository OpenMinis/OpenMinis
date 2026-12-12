# 上下文与压缩报错 / context and compaction errors
keywords: Context full, 上下文已满, Context Full, Context Near Capacity, 上下文接近容量上限, Start a new session, 开始新会话, could not be compacted further, 无法进一步压缩, Compaction failed, 压缩失败, retrying in segments, empty response, 空响应, Revert failed, Cannot compact while processing, Not enough messages to compact, 上下文满了, 压缩不了
kind: error
platform: ios,macos
source: src/ios/Agent/Chat/AIChatViewModel+Send.swift, src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift, src/ios/Agent/Chat/AIChatViewModel+Compaction.swift, src/ios/Views/Chat/AIChatView/AIChatView.swift, src/ios/Views/Chat/AIChatView/Sheets/CompactSummarySheet.swift
see_also: faq/context-compaction.md

Verbatim (`<x>` = filled in). Chinese = the zh-Hans UI text.

| message | where | meaning / fix |
|---|---|---|
| `Context Near Capacity` / `Conversation context is nearly full. Compact the history to free up space before sending. Enabling auto-compact will do this automatically from now on.` (上下文接近容量上限) | dialog before send | Over the compaction line. Compact & Send, or Compact & Enable Auto-Compact (stops asking in future). |
| `Context Full` / `The conversation context has reached its limit. Start a new session or clear the chat to continue.` (上下文已满 / 对话上下文已达上限。请开始新会话或清空聊天以继续。) | dialog before send | Small-window model (under 64K) full; no auto-compact on that tier. New Session or Clear Chat, or switch to a larger-window model and compact. |
| `Context full. Start a new session to continue.` (上下文已满。请开始新会话以继续。) | reply error, Shortcuts / Send Prompt chats | Same as above where no dialog can be shown. |
| `Context is full and could not be compacted further. Start a new session or clear the chat to continue.` (上下文已满且无法进一步压缩。请开始新会话或清空对话以继续。) | notice during a running turn | 3 compactions in the turn did not bring the request under the window, or a compaction freed nothing. The turn can be resumed; usually a new session or a larger-window model is needed. A wrong (too small) model context window also causes this: set it (faq/context-compaction.md). |
| `The model returned an empty response. The conversation context may be too large — try compacting or starting a new session.` | reply error | Empty answer with context above 70% of the window. Compact, or new session. |
| `Model returned an empty response. Please try again or switch models.` | reply error | Empty answer with a small context: provider / model issue. |
| `Compaction failed: <reason>` | status row | The summary request failed (network, error from the model, timeout). `<reason>` is the provider error; timeouts read `the model stopped responding for 120s` or `it did not finish within 900s`. Retry, switch model, or new session. |
| `Compaction failed after retrying in segments: <reason>` | status row | Input was split into smaller parts and still failed. Often a model refusing the content or a relay limit; try another model. |
| `Compaction failed: could not anchor marker to a persisted message.` | status row | Internal; retry after the reply finishes saving. If it repeats, send the user's logs. |
| `Compaction cancelled.` | status row | User stopped it. |
| `Cannot compact while processing.` / `Not enough messages to compact.` | /compact, Compact Messages | Wait for the reply / nothing to compact. |
| `Cannot revert compact while a response is in progress.` / `Cannot revert compact while compaction is in progress.` / `Nothing to revert — no compact marker on this session.` / `Revert failed: marker not found in DB.` | Revert Compact | As written. |

Status texts while it runs: `Compacting conversation...`, `Compacting with <model>...` (a fallback model is doing it). Divider after success: `<N> messages compacted`.

## 常见问法
- 提示 Context full. Start a new session 怎么办
- 已经满了,我再选择模型里面的设置上下文,还是报满
- 压缩失败 / 压缩被拒绝 / 压缩超时
- 模型返回空响应
