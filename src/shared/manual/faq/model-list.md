# 模型列表：刷新、手动添加、新模型 / model list: refresh, manual add, new models
keywords: 模型列表, model list, 刷新, refresh, 拉不到模型, 拉取模型, 获取模型失败, 手动添加模型, Add Custom Model, model id, 模型 ID, 失效模型, 旧模型, 不删除, 自动删除, 7 天, 隐藏模型, Hidden, 删除模型, 新模型看不到, 新模型, 更新 App, 更新 TF, TestFlight, models.dev, 内置模型, built-in, 上下文窗口, minis-config add models
kind: faq
platform: ios,macos,android
source: src/ios/Providers/ProviderConfigStore.swift, src/ios/Views/Providers/ProviderInstanceDetailView.swift, src/ios/Shared/Config/Collections/ModelsCollection.swift, src/ios/Providers/ModelsDevAPI.swift, src/ios/Providers/ProviderTypes.swift, src/ios/Providers/OpenAI/OpenAIModelsAPI.swift, src/ios/Providers/OpenAI/OpenAIProvider.swift, src/ios/Providers/Gemini/GeminiModelsAPI.swift, src/android/app/src/main/java/com/openminis/app/data/repository/ModelListReconcile.kt
see_also: config/providers.md<!--@platform ios,macos-->, errors/provider-errors.md, faq/provider-troubleshooting.md<!--@end-->

## What Refresh does
- The list follows the provider's /models answer: new ids are added, ids it no longer lists are removed at once (with their edits and group membership). There is no waiting period.
- Nothing is removed when the answer is partial (more pages, cached), when it fails, or when it is empty: the current list is kept.
- Models the user added by hand are never removed by a refresh.
<!--@platform ios,macos-->
- A model deleted by hand comes back on the next refresh while the provider still lists it. To keep it out of the picker, hide it instead.
- Settings → providers → provider → "Models" header → "Refresh". The line under it reports the result (texts: errors/provider-errors.md).
- Automatic refresh: at launch and on return to the app, at most every 6 hours, and once after an app update changes the Codex client version. Providers with hand-added models are refreshed too (those models are kept).
- Eye button = "Hidden" (moves it to "Hidden models (N)"; edits and hidden state survive refreshes); trash = "Delete Model".
<!--@end-->

<!--@platform ios,macos-->
## Model not in the list / list cannot be fetched
- Provider page → "Add Custom Model": "Model ID" (exact id the relay expects), optional display name, "Context Window", "Max Output Tokens", "Thinking", input/output modality switches. Shown as "Custom".
- Via minis-config: `minis-config add models '{"instance_id":"<provider uuid>","model_id":"<id>","display_name":"…","context_window":200000,"max_output_tokens":32000,"supports_reasoning":true}'`.
- An empty provider whose list failed may be filled from models.dev (matched by base URL) or the app's built-in list; the result line says which.
<!--@end-->

<!--@platform ios,macos-->
## New model not showing: app update or not?
Comes from the provider at runtime (no app update needed; tap Refresh): every API-key provider's /models list, Codex / Claude / OpenRouter / xAI / Kimi / Copilot sign-in lists.
Shipped with the app (a newer build may be needed):
- Google Gemini sign-in without a custom base URL: the built-in Gemini list only.
- Codex sign-in sends a fixed client version (`OpenAIProvider.codexClientVersion`); a model the backend offers only to newer clients may need an app update (code notes this as unverified). Offline it falls back to the built-in Codex list.
- Metadata (context window, modalities, thinking): models.dev, downloaded at most every 48 h with a bundled copy as fallback, then name rules in the app; thinking-level ceilings are in the app's catalog. A brand-new model may show 128K or no thinking until then: set it in Model Details (faq/provider-troubleshooting.md).
- Vendor templates and their URLs.
If the provider lists the model and Refresh still does not show it, add it by id.
<!--@end-->

## 常见问法
- 刷新模型列表，供应商不再列出的模型不会自动删除吗
- 失效模型是不是 7 天后才删
- 手动删除的模型刷新后又出现了
- 拉不到模型 / 获取模型失败怎么手动加
- 新出的模型看不到，要不要更新 TF
- 上游隐藏的模型刷新后还在
