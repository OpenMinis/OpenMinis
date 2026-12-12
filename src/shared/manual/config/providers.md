# 服务商与模型配置 / providers and models
keywords: 服务商, provider, 添加服务商, add provider, API key, apiKey, $$ENV, 密钥, 中转站, relay, customBaseURL, appendV1Suffix, 模型能力, modalities, modalitiesOverride, 图片输入, vision, 模型分组, groups, 删除服务商, OAuth, minis-config providers
kind: recipe
platform: ios,macos,android,windows
source: src/ios/Shared/Config/Collections/ProvidersCollection.swift, src/ios/Shared/Config/Collections/ModelsCollection.swift, src/ios/Providers/ProviderInstance.swift, src/ios/Providers/LLMTypes.swift, src/android/app/src/main/java/com/openminis/app/config/collections/ProvidersCollection.kt, src/windows/crates/minis-agent/src/offload/config_host/collections.rs
see_also: <!--@platform ios,macos-->faq/provider-troubleshooting.md, faq/model-list.md, <!--@end-->config/image-voice-video.md, config/envvars.md, cli/minis-config.md, config/topics/_collections.md

## Add a provider (minis-config)
`minis-config add providers '<json>'` (every write is confirmed by the user). The payload accepts the provider type, a label, `apiKey`, `customBaseURL`, `appendV1Suffix`, and for image-capable OpenAI-style types `imageEndpointMode`. Run `minis-config topic-help providers` for the exact field list on this device.
- Secrets: pass `"apiKey":"$$MY_KEY"` — the app reads env var MY_KEY at write time. The whole value must start with `$$`; it is not substituted inside a longer string. Missing variable → the write fails (text: config/envvars.md). Disabled variable → resolves to "" with a warning.
- Keys are write-only: never readable through minis-config; OAuth tokens are hidden.
- Providers cannot be removed through minis-config (removal would break models, groups and chats bound to them). The user removes one in Settings → providers (`minis://settings/providers/<instanceId>`).
- Changing customBaseURL or appendV1Suffix clears the cached image endpoint (config/image-voice-video.md).

## Model capabilities (modalities)
- Bits: text_input, image_input, pdf_input, audio_input, video_input, text_output, image_output, audio_output, video_output.
<!--@platform ios,macos-->
- Source order: models.dev catalog → name patterns (e.g. tts/whisper, dall-e/imagen/flash-image, veo/sora) → provider default → user override (wins).
<!--@end-->
- Read: `minis-config get models.<id>.modalities`. Override: `minis-config set models.<id>.modalitiesOverride '["text_input","image_output"]'` (`[]` clears). Unknown name → `Unknown modality '<n>'. Allowed: ...`.
- Settings → provider → model: "Input Modality" (图片/PDF/音频/视频输入) and "Output Modality" (<!--@platform ios,macos,windows-->Image output<!--@end--><!--@platform android-->Image Output<!--@end--> 图片输出, Audio output 音频输出). There is no Video output switch; use modalitiesOverride.
- Model ids containing `.` or `/` need no escaping in paths: `models.<uuid>/glm-5.1.contextWindowOverride` (writable; `contextWindow` is the read-only detected value).

## Groups
Settings → Model Groups (`minis://settings/model-groups`): chat model groups, "Models Minis Can Call at Runtime" (what minis-model-use can use), and Defaults slots (Vision Input, Voice Input, Voice Output). minis-config: `groups`, `defaults.agentLoopEntries`, `defaults.agentLoopGroups`.

## 常见问法
- 怎么添加中转站 / how to add an OpenAI-compatible relay
- API key 怎么填才安全 / how to pass an API key without pasting it
- 模型不显示识图能力 / model shows no vision capability
- 怎么删除服务商 / delete a provider
