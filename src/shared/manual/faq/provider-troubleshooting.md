# 中转站与第三方服务商排错 / relay and third-party provider troubleshooting
keywords: 中转站, 中转, 反代, relay, proxy, 第三方, third-party, OpenAI 兼容, OpenAI compatible, Chat Completions, Responses API, Anthropic 兼容, Gemini, 协议, 格式, API Format, 选哪个协议, 400, 401, 403, 404, 429, 500, 502, 503, 报错, 空响应, empty response, 重试, Retries exhausted, 重试次数耗尽, Base URL, 空格, http, IP 端口, 局域网, ollama, lm studio, /v1, Auto Append, appendV1Suffix, 上下文窗口识别不到, Context Window, 思考, Force Enable, 强开, 视觉, 识图, Input Modality, 请求头, header, 自定义请求头, User-Agent, Azure, 模板, template, Get an API Key, Response idle timeout
kind: faq
platform: ios,macos
source: src/ios/Providers/ProviderTypes.swift, src/ios/Views/Providers/AddProviderView.swift, src/ios/Views/Providers/ProviderInstanceDetailView.swift, src/ios/Providers/ProviderInstance.swift, src/ios/Providers/OpenAI/OpenAIProvider.swift, src/ios/Providers/Anthropic/AnthropicProvider.swift, src/ios/Providers/LLMError.swift, src/ios/Providers/LLMProviderFactory.swift, src/ios/Providers/ModelEntry.swift, src/ios/Shared/Config/Collections/ModelsCollection.swift, src/ios/Providers/Voice/VoiceProviderTemplate.swift, src/ios/Agent/Chat/AIChatViewModel+Fallback.swift, src/ios/Info.plist, src/macos/MinisMac-Info.plist
see_also: config/providers.md, faq/model-list.md, errors/provider-errors.md, config/envvars.md

Settings → providers (`minis://settings/providers`) → Add Provider. Exact error texts: errors/provider-errors.md.

## Which protocol
- Pick the protocol the relay documents, not the vendor's brand. List rows: "OpenAI / Compatible API", "Anthropic / Compatible API", "Google Gemini", "Responses API", plus OpenRouter, xAI (Grok), Kimi Code, GitHub Copilot, Antigravity (sign-in types).
- OpenAI-compatible has an "API Format" picker: "Chat Completions" (`/v1/chat/completions`, "Compatible with most OpenAI-compatible services") or "Responses API" (`/v1/responses`, for Responses-only services). It can be switched later on the provider's page; no need to add it again.
- OpenAI vs Anthropic vs Gemini are different provider types: a relay that serves both an OpenAI and an Anthropic endpoint is added twice, once per protocol (type cannot be changed after adding).
- Vendor templates (Cloud Providers / Local Servers: DeepSeek, Moonshot, Zhipu GLM, Alibaba Bailian, MiniMax, SiliconFlow, OpenCode, ModelScope, Ollama, LM Studio, …) prefill type, base URL and the "/v1" switch; the next screen offers Region / Plan / Protocol pickers and a "Get an API Key" link.
- If one protocol misbehaves on a relay (400, odd output), try the other protocol it offers.

## Base URL
- Section "Custom API Base (Optional)". Leading/trailing spaces and newlines are trimmed when saved and again when used; spaces inside the URL are not.
- "Auto Append \"/v1\"" on (default): enter the host only; a trailing `/v1` is stripped and `/v1/<endpoint>` added. Off: the URL is used verbatim up to the endpoint (for paths like `/v4`, `/api/coding/paas/v4`). Not shown for Gemini: enter the full base incl. version path.
- Always type the scheme: `http://192.168.1.5:11434` (no scheme is added for you).
<!--@platform ios-->
- Plain `http://` (LAN IP:port, local server) is allowed: the app sets NSAllowsArbitraryLoads.
<!--@end-->
<!--@platform macos-->
- The Mac app declares no ATS exception; use `https://` for named hosts. `http://` to an IP address is normally exempt from ATS (system rule, not checked here).
<!--@end-->

## Errors at a glance
- 401/403 → "Invalid API key: HTTP 401: …": wrong/expired key, wrong base URL for that key (e.g. coding-plan key on the pay-as-you-go host), or the relay rejected the client. Not retried; a group moves to its next model.
- 400/404/other 4xx → "Provider error: [400] <relay message>" (OpenAI type) or "Provider error: <message>" (Anthropic type). 404 is usually a wrong path (/v1 switch, wrong API Format, wrong model id). A 400 whose text says the input is too long is treated as context overflow.
- 429 → "Rate limited — please try again later (HTTP 429…)": waits Retry-After (default 5 s, ≤30 s) and retries once when there is no other group member.
- 500/502/503/504/529, network errors, empty stream → auto-retry with a "Retry in Ns (k/5)" countdown (3, 5, 10, 15, 30 s = k/5; in a group a 5xx gets 2 and 5 s = k/2), then the group's next model; the trail line says "Retries exhausted".
- Empty reply → "Model returned an empty response. Please try again or switch models." (context variant: errors/context-errors.md).
- Read the relay's own message first; it usually names the cause.

## Metadata the relay does not report
Provider page → tap the model ("Model Details"):
- "Context Window" and "Max Output Tokens" (empty = auto-detected / provider default; unknown ids default to 128K). minis-config: `models.<id>.contextWindowOverride` (0 clears).
- "Thinking": Supported / Not Supported / Unknown + "Force Enable" (alert "Force Enable Thinking"). Custom models have a plain "Thinking" switch.
- "Input Modality" (Image/PDF/Audio/Video input) and "Output Modality" toggles; or `modalitiesOverride` (config/providers.md). "Reset to Default" clears all edits.

## Custom headers
- No free-form request-header field. Available: "Custom User-Agent" (only with a custom base URL, OpenAI-family/Anthropic types; "Useful for relays that only accept specific clients"), "Azure OpenAI" switch (api-key header), "Response idle timeout" (OpenAI-compatible; for slow local models).
- Per-model custom headers exist only in an imported provider file ("Or Import Provider from File", key `overrides.customHeaders`, OpenAI-family only; Authorization/api-key/x-api-key/Content-Type/Host are ignored). minis-config does not expose them because headers can hold credentials.
- Services that need special headers (e.g. OpenCode Go) are adapted in the app itself.

## 常见问法
- 中转站该选 OpenAI 还是 Anthropic 格式 / Completions 还是 Responses
- 同一个服务商要换格式是不是得再添加一次
- 更新后一直报错 401，url 跟 key 都没问题
- 老报 400 错误 / 报错是中转站拒了参数吗
- 局域网反代报 401 / IP+端口连不上
- Provider URL 里面有空格吗
- 模型上下文窗口没被识别 / 怎么强开思考、识图
- minis 能增加自定义请求头吗
- 中转站经常报错，只能手动点重试
