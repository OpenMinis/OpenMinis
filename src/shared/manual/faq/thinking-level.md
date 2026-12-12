# 思考强度怎么决定 / how the thinking level is decided
keywords: 思考, 思考强度, 推理, 深度思考, thinking, thinking level, reasoning, reasoning_effort, effort, 推理强度, Enable Reasoning, 启用推理, Intensity, 强度, 默认思考, Low, Med, High, XHigh, Max, Ultra, 档位, 看不到思考选项, 不支持思考, Not supported by current model, 当前模型不支持, Force Enable, 强制开启, DeepSeek, 思考摘要, summary, thinkingrules, 思考规则, Thinking Rules, session.thinkingLevel, defaultThinkingLevel
kind: faq
platform: ios,macos
source: src/ios/Agent/Chat/AIChatViewModel+ThinkingLevel.swift, src/ios/Agent/Chat/AIChatViewModel+ContextUsage.swift, src/ios/Agent/Chat/AIChatViewModel+Persistence.swift, src/ios/Providers/ModelEntry.swift, src/ios/Providers/LLMTypes.swift, src/ios/Providers/ThinkingLevelCatalog.swift, src/ios/Providers/Thinking/ThinkingRuleResolver.swift, src/ios/Providers/OpenAI/OpenAIAgentProvider.swift, src/ios/Providers/Anthropic/OAuthHTTPClient.swift, src/ios/Views/Providers/ModelGroupDetailView.swift, src/ios/Views/Providers/ProviderInstanceDetailView.swift, src/ios/Views/Providers/ThinkingRulesSection.swift, src/ios/Views/Chat/AIChatView/AIChatView+InputPopups.swift, src/ios/Agent/Jobs/HelperRunner.swift, src/ios/Shared/Config/Collections/GroupsCollection.swift
see_also: config/topics/thinkingrules.md, config/topics/session.md, config/providers.md

Levels: Off, Low, Med, High, XHigh, Max, Ultra (关闭/低/中/高/极高/最大/极限). Ultra is sent as "max" on the wire.

## Where a chat's level comes from
1. A level picked in the chat (title badge or `/thinking`) — stored per session (`session.thinkingLevel`). A pick made before the first send, including Off, is kept.
2. Otherwise, when the chat is bound to a model group: the group's default. Settings → Model Groups (模型分组) → group → Session Defaults (会话默认值) → Enable Reasoning (启用推理) + Intensity (强度). Applied when a new session is bound to the group; changing it later does not change existing chats. minis-config: `groups.<id>.defaultThinkingLevel`.
3. No group default → Off.

## Capping
- The level actually used is min(chosen level, the model's ceiling). The display is clamped too, so the badge shows what is sent.
- Ceiling: the catalog's declared effort tiers (models.dev) or a built-in per-family rule, the higher of the two; with neither, XHigh. A model marked non-reasoning has ceiling Off.
- A group's Intensity picker offers the union of its members' levels; each member is clamped to its own ceiling at request time. Switching to another model or a group fallback re-clamps.

## Why some levels are missing
The picker shows one option per distinct tier the model accepts. Example: DeepSeek flash / v4 declare low, high, max → only Low, High, Max are offered (XHigh would be the same request). Models with no declaration get every level up to the ceiling.

## Why there are no thinking options at all
The title badge is hidden and `/thinking` shows "Not supported by current model" (当前模型不支持) only when the model is explicitly marked non-reasoning (and, for the group case, no member reasons):
- Unknown (no metadata, typical for relay `/v1/models` lists) counts as supported.
- Explicit "no" is overridden for OpenAI-compatible providers with a custom base URL, OpenRouter, xAI and Kimi Code; it is final for Anthropic, Gemini, Antigravity, GitHub Copilot and official OpenAI.
- So a DeepSeek model added under an Anthropic-format provider, with catalog data saying no reasoning, shows nothing; the same id under an OpenAI-compatible provider shows the options.
- Fix: Settings → AI Providers → provider → model → Model Details → Capabilities → Thinking. A custom model has a Thinking toggle; a catalog model whose support is Unknown has Force Enable (强制开启); "Not Supported" has no switch.

## Summary or raw reasoning
The thinking block shows what the provider streams. OpenAI Responses requests ask for `summary: "auto"` and Claude adaptive thinking asks for `display: "summarized"`, so those are summaries, not the full reasoning. Chat Completions providers that stream `reasoning_content` (e.g. DeepSeek) show that text as sent.

## Thinking rules (config/topics/thinkingrules.md)
Settings → AI Providers → provider → Thinking Rules (思考规则). Decides which request fields carry the level for each model id pattern, top to bottom, first match wins; your rules sit above the built-in ones. Only for OpenAI-compatible providers on Chat Completions; official protocols (Anthropic, Gemini, Antigravity, Responses, Codex OAuth) show "This provider uses an official protocol, so its thinking parameters are maintained by Minis." Use a rule when a relay ignores or rejects the thinking parameter; it does not add levels the model lacks.

## Sub agents
A sub agent uses its own Thinking setting if set; else, when pinned to a group, the group default; else the parent chat's level; capped by its model.

## 常见问法
- minis 好像不支持调 DeepSeek 的思考强度?在模型组里开了,会话里显示不支持思考强度
- 思考内容很少 / 看到的是思考摘要还是全部
- 为什么没有 XHigh / Max 档
- 分组设置了 Max,会话里选不到
- 新会话默认思考强度从哪来
- 思考开了跟没思考似的
- thinkingrules 是干什么的
