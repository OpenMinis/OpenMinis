# 生图、语音、视频模型 / image, voice and video models
keywords: 生图, 图片生成, image generation, 画图, 生图模型, imageEndpointMode, Image Endpoint, 图像端点, images/generations, chat/completions, image_output, 图片输出, generation_config, minis-model-use, 智能体循环, Agent Loop, Models Minis Can Call at Runtime, 运行时可调用的模型, 当前可用 0, 0 model(s) available, TTS, 语音合成, ASR, 语音识别, 语音输入, 语音输出, Voice Input, Voice Output, 视频生成, video_output, passthrough, gpt-image, dall-e, seedream, flux
kind: recipe
platform: android
source: src/android/app/src/main/java/com/openminis/app/sandbox/offload/ModelUseOffloadHandler.kt, src/android/app/src/main/res/values/strings.xml
see_also: config/providers.md, cli/minis-model-use.md

An image/voice/video model does not drive the chat. The chat model calls it through `minis-model-use`, and it can only call models listed in Settings → Model Groups → "Models Minis Can Call at Runtime" (中文界面: 「Minis 运行时可调用的模型」; older text: "Agent Loop Models").

## Set up image generation
1. Provider: add or pick one (config/providers.md).
2. Model: it must have the `image_output` modality. Catalog or name usually sets it; else Settings → provider → model → Output Modality → "Image Output" (图片输出), or `minis-config set models.<id>.modalitiesOverride '["text_input","image_output"]'`.
3. Endpoint (OpenAI-style providers only: openAI, openRouter, xAI): Settings → provider → "Image Generation", or `minis-config set providers.<id>.imageEndpointMode '"images_generations"'`.
   - `auto` (default): try /v1/images/generations, on an "endpoint missing" error fall back to /v1/chat/completions; the working one is cached.
   - `images_generations`: always /v1/images/generations (with input images: /v1/images/edits).
   - `chat_completions`: always /v1/chat/completions (multimodal output).
   - The cache resets when the base URL / v1 suffix / this mode changes. A pure image model (image_output, no text_output) on an API-key provider always uses the images endpoint.
4. Expose it: add the model (or a group with it) to "Models Minis Can Call at Runtime" (`minis://settings/model-groups`; minis-config `defaults.agentLoopEntries` / `defaults.agentLoopGroups`).
5. Check: `minis-model-use list` — the model must appear with image_output.

## Call it
Write the request with file_write, then run (input is always OpenAI Chat Completions JSON):
```
/var/minis/workspace/req.json:
{"messages":[{"role":"user","content":"a red panda astronaut"}],"generation_config":{"size":"1024x1024","n":1}}

minis-model-use run --model <id or label/model_id> --input /var/minis/workspace/req.json --output /var/minis/attachments/panda.png
```
Then show it: `![panda](minis://attachments/panda.png)`.
- OpenAI-style generation_config: `n`, `size` ("1024x1024" | "1792x1024" | "1024x1792" ...), `quality` ("standard" | "hd"). Gemini-style: `aspect_ratio` ("1:1" "16:9" "9:16" "4:3" "3:4"), `image_size` ("512px" "1K" "2K" "4K"), `number_of_images` (1-4), `person_generation`. Unknown fields are ignored. Exact flags: cli/minis-model-use.md.
- Generation takes 1-5 minutes: set the shell_execute timeout to ~600.
- `--output` must be an absolute path; an image extension needs an image_output model.
- Per call endpoint override: `--endpoint auto | images-gen | chat` or a path starting with `/`.

## Voice (TTS / ASR)
- The app's own voice input/output: Settings → Model Groups → Defaults → "Voice Input" (语音输入) / "Voice Output" (语音输出): pick a group of audio-capable models; none set = the offline system voice. No minis-config path for these slots was found.
- Through minis-model-use: audio input as an `input_audio` block (OpenAI-compatible providers only); TTS endpoints such as /v1/audio/speech via `passthrough`. A speech recognition model (audio is its only modality: DeepSeek ASR, Doubao ASR, Fish Transcribe ...) takes the same `input_audio` block but is not a chat model: its audio goes to the vendor's own recognition endpoint, the text prompt is not sent, and `text` in the result is the transcript. `android-speech transcribe --engine provider --source <file>` uses the Voice Input group's model instead, not a model you name.

## Video
`video_output` exists as a modality, but there is no built-in video request: call the provider's API through `passthrough` (OpenAI-compatible providers only; the raw response is returned, polling an async job is up to you). No "Video output" switch in Settings — use modalitiesOverride. Note `--modality video` filters video INPUT.

## Errors
- `No models available. Go to Settings > Model Groups to add models that the agent can use.` → that list is empty .
- `Model '<name>' does not support image_output. Supported modalities: ... Use 'minis-model-use list' to find a model with the required capability.` → wrong model or missing modality (step 2).
- `image channel does not support chat completions (only images/generations and images/edits)` (relay's text, not Minis') → set the image endpoint to "Images Generations" (`providers.<id>.imageEndpointMode`), or call with `--endpoint images-gen`.

## 常见问法
- 怎么让 Minis 生图 / how do I make Minis generate images
- 加了生图模型为什么不调用 / I added an image model but it is never used
- 当前可用 0 / 0 model(s) available
- 生图报 image channel does not support chat completions
- minis 支持做视频吗 / can Minis generate video
- 选了文本模型后怎么选语音模型 / where do I pick the voice model
