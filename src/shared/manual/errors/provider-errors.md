# 模型请求报错 / model request errors
keywords: 报错, error, Invalid API key, 401, 403, Provider error, 400, 404, 413, Rate limited, 429, Service temporarily unavailable, 500, 502, 503, 504, 529, Network error, Decoding error, empty response, 空响应, Retries exhausted, 重试次数耗尽, Retry in, 重试, Response truncated, max tokens, Response ended unexpectedly, connection dropped, request is too large, Image too large, malformed, Couldn't refresh, 刷新失败, 中转站, relay
kind: error
platform: ios,macos
source: src/ios/Providers/LLMError.swift, src/ios/Providers/OpenAI/OpenAIProvider.swift, src/ios/Providers/Anthropic/AnthropicProvider.swift, src/ios/Agent/Chat/AIChatViewModel+Fallback.swift, src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift, src/ios/Agent/Chat/AIChatViewModel+Send.swift, src/ios/Agent/Chat/AIChatViewModel+RequestBudget.swift, src/ios/Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantFooterV3.swift, src/ios/Providers/DsmlLeak.swift, src/ios/Views/Providers/ProviderInstanceDetailView.swift, src/ios/Providers/ProviderConfigStore.swift
see_also: faq/provider-troubleshooting.md, faq/model-list.md, errors/context-errors.md

Verbatim (`<x>` = filled in). Empty-reply and context-full texts: errors/context-errors.md. Shown on the assistant bubble. "retry" = automatic countdown on the same model; "fallback" = next model of the chat's model group.

| message | cause | fix |
|---|---|---|
| `Invalid API key` / `Invalid API key: HTTP 401: <body>` (also 403) | key wrong/expired, key for another endpoint, relay refused the client | Check key and base URL in Settings → providers; re-sign-in for OAuth. No retry; fallback. |
| `Provider error: [<status>] <message>` / `Provider error: HTTP <status>: <body>` | OpenAI-type 4xx other than 401/403/429: 400 bad parameter, 404 wrong path or model id | Read `<message>`; check the "/v1" switch, API Format, model id. No retry; fallback. |
| `Provider error: <message>` | Anthropic-type 4xx (400 included) | same |
| `Rate limited — please try again later (HTTP 429, retry after <n> s: <detail>)` | quota / concurrency limit (parts in parentheses only when sent) | Wait. Retried once after Retry-After (5 s default, only if ≤30 s) when no other group model exists. |
| `<cause>; the retry was rate limited (HTTP 429 …)` | a re-send after a timeout got 429 (e.g. a local server still busy) | Wait, then Retry; raise "Response idle timeout" for slow local models. |
| `This may be a GLM Coding Plan key, which works only on the Coding Plan endpoint: …` | appended to a Zhipu 429 code 1113 | Use base URL …/api/coding/paas/v4 or the Zhipu template's Coding Plan. |
| `Service temporarily unavailable: HTTP <500/502/503/504/529>: <body>` | upstream overloaded | Auto-retry 3, 5, 10, 15, 30 s (in a group a 5xx gets 2, 5 s), then fallback. |
| `Service temporarily unavailable: Server returned an empty response (overloaded or upstream error)` | HTTP 200 with no content | retried like a 5xx |
| `Network error: <system text>` | DNS, TLS, timeout, proxy | retried; check network / route. A timeout while writing a big file gets an extra hint about smaller chunks. |
| `Decoding error: <text>` | relay returned a non-standard body | try the other API Format / protocol |
| `Retry in <n>s (<k>/<total>)` | countdown pill under the bubble; total = the retry ladder now running (5 for a network error, 2 for a 5xx in a group, 1 for a 429 retry) | wait, or stop |
| `Provider error: ⚠️ <model> (<provider>): Retries exhausted` (one `⚠️` line per model, then the last error) | every group model failed; other trail reasons: `Rate limited`, `Invalid API key`, `Provider error: …`, `Empty response` | Fix the first real error in the trail. |
| `Response truncated (max tokens reached)` | output limit hit | Raise "Max Output Tokens" in Model Details, or ask to continue. |
| `Response ended unexpectedly (no content received)` / `The connection dropped — this reply may be incomplete. Tap Resume to continue.` | stream cut | Resume. |
| `The model's tool call came back malformed (it ended up inside its reasoning), and 2 automatic retries failed too. Tap Resume to try again.` | model wrote the tool call in its reasoning | Resume / switch model. |
| `This request is too large for the provider, even with images left out. Remove earlier images from the chat, or start a new chat.` | 413 / relay upload limit | as written |
| `Image too large for the provider. The pre-send compressor already shrank it as far as it could; …` | image rejected by size | Remove attachments. |
| `No model configured. Add a provider in Settings.` | no provider/model | Add one. |
| `Request was cancelled` | stopped | none |

Model list Refresh (provider page, under "Models"):
| message | meaning |
|---|---|
| `Found <n> models (<a> new, <r> removed)` (+ `The provider's list is incomplete, so nothing was removed.`) | refreshed (faq/model-list.md) |
| `Couldn't refresh: <reason>. The current list was kept.` + `You may need to add the model ID manually.` | /models failed; `<reason>` e.g. `no API key is set for this provider` |
| `The provider's list was unavailable (<reason>). Used the public model catalog instead: <n> models.` / `… Used the built-in model list instead: <n> models.` | empty provider filled from models.dev / the app's list |

## 常见问法
- 报错 401 / 403 是什么意思
- 老报 400 错误 / 404 not found
- 重试次数耗尽 / Retries exhausted 怎么办
- 返回空响应 / empty response
- Service temporarily unavailable 503
- 拉不到模型 / Couldn't refresh
