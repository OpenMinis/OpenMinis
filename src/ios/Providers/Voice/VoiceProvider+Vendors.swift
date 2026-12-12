import Foundation
import CryptoKit

// MARK: - Vendor subclasses
//
// Each vendor overrides only what differs from the OpenAI-compatible base:
// default model names, endpoint paths, request bodies, response envelopes, or
// auth. Vendors that cannot be exercised in this environment (HMAC signing,
// base64-wrapped audio) mirror their public API docs as closely as possible.

// MARK: - Groq (ASR only, OpenAI-compatible, only the default model differs)

final class GroqVoiceProvider: VoiceProvider {
    override var supportsVoiceOutput: Bool { false }
    override func defaultVoiceInputModel() -> String { "whisper-large-v3-turbo" }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        throw VoiceProviderError.unsupported("Groq does not support speech synthesis")
    }
}

// MARK: - Alibaba Bailian (OpenAI-compatible, only default models differ)

final class AlibabaVoiceProvider: VoiceProvider {
    override func defaultVoiceInputModel() -> String  { CloudASRProtocols.bailianASRModel }
    override func defaultVoiceOutputModel() -> String { "cosyvoice-v2" }
    override func defaultVoiceOutputVoice() -> String { "longxiaochun" }

    /// [FIX-261022-06, OpenMinis#469] The compatible mode has no
    /// /audio/transcriptions (404); its ASR is qwen3-asr-flash on
    /// /chat/completions with the clip in an `input_audio` part. The old
    /// default, paraformer-realtime-v2, is WebSocket-only.
    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        let urlStr = composedURLString(path: "/v1/chat/completions")
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        // The VAD writes WAV at the microphone's rate; 16 kHz is a third of
        // 48 kHz against the 10 MB (after base64) request limit.
        let audio = CloudASRProtocols.pcm16kMono(request.audioData)
            .map(CloudASRProtocols.wav16k) ?? request.audioData
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        let model = CloudASRProtocols.bailianModel(request.model)
        // [OpenMinis#545] A Qwen-Omni model the user picked is used, not
        // swapped for qwen3-asr-flash: its own request (data URL + format,
        // the transcription instruction, streamed), read back whole.
        if CloudASRProtocols.isBailianOmni(model) {
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CloudASRProtocols.bailianOmniBody(
                model: model, wav: audio, language: request.language))
            let data = try await executeRequest(urlRequest)
            guard let text = CloudASRProtocols.bailianStreamParse(data) ?? CloudASRProtocols.bailianParse(data)?.text else {
                throw VoiceProviderError.parseError("Unexpected Bailian Omni response format")
            }
            return VoiceInputResponse(text: text, language: request.language, duration: nil)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CloudASRProtocols.bailianBody(
            model: model, wav: audio, language: request.language))
        let data = try await executeRequest(urlRequest)
        guard let parsed = CloudASRProtocols.bailianParse(data) else {
            throw VoiceProviderError.parseError("Unexpected Bailian ASR response format")
        }
        return VoiceInputResponse(text: parsed.text, language: request.language, duration: parsed.seconds)
    }

    // -- [FEAT-261104-04] Cloned voices -------------------------------------
    //
    // The compatible mode's /audio/speech is not documented for cloned voices,
    // so a cloned voice id (`{target_model}-{prefix}-{unique}`) goes to the
    // native SpeechSynthesizer with the model it was created for. Every other
    // id keeps the compatible-mode request above, unchanged.

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let candidates = [request.voice, request.model].compactMap { $0 }
        guard let voiceId = candidates.first(where: { CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: $0) != nil }),
              let target = CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: voiceId) else {
            return try await super.synthesize(request)
        }
        return try await synthesizeClonedVoice(text: request.input, voiceId: voiceId, model: target,
                                               format: CustomVoiceProtocols.alibabaFormat(request.responseFormat.rawValue))
    }

    private func synthesizeClonedVoice(text: String, voiceId: String, model: String, format: String) async throws -> Data {
        let log = AppLogger(category: "BailianTTS")
        guard let urlStr = CustomVoiceProtocols.alibabaSynthesizerURL(base: effectiveBaseURL()),
              let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid Bailian base URL")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CustomVoiceProtocols.alibabaSynthesizerBody(
            model: model, voice: voiceId, text: text, format: format))
        log.info("cloned voice: SpeechSynthesizer model=\(model) host=\(url.host ?? "-")")

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceProviderError.parseError("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            log.error("SpeechSynthesizer failed: HTTP \(http.statusCode)")
            if let message = CustomVoiceProtocols.alibabaFailure(status: http.statusCode, body: data) {
                throw VoiceProviderError.service(message)
            }
            if isAuthFailure(status: http.statusCode, body: data) { throw VoiceProviderError.authError }
            throw VoiceProviderError.httpError(http.statusCode, data)
        }
        guard let audioURL = CustomVoiceProtocols.alibabaAudioURL(data) else {
            if let message = CustomVoiceProtocols.alibabaFailure(status: http.statusCode, body: data) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.parseError("Bailian SpeechSynthesizer: no output.audio.url")
        }
        // The audio itself is at a temporary (24 h) URL; no key is sent there.
        let (audio, audioResponse) = try await session.data(from: audioURL)
        let audioStatus = (audioResponse as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(audioStatus), !audio.isEmpty else {
            log.error("audio download failed: HTTP \(audioStatus)")
            throw VoiceProviderError.httpError(audioStatus, nil)
        }
        return audio
    }
}

// MARK: - xAI (ASR endpoint path differs: /v1/stt)

final class XAIVoiceProvider: VoiceProvider {
    override func voiceInputEndpointPath() -> String  { "/v1/stt" }
    override func defaultVoiceInputModel() -> String  { "grok-stt" }
    override func defaultVoiceOutputModel() -> String { "grok-tts-1" }
    override func defaultVoiceOutputVoice() -> String { "eve" }
}

// MARK: - MiniMax (TTS only, distinct body, base64-nested response)

final class MiniMaxVoiceProvider: VoiceProvider {
    override var supportsVoiceInput: Bool { false }

    override func buildVoiceInputRequest(_ request: VoiceInputRequest) throws -> URLRequest {
        throw VoiceProviderError.unsupported("MiniMax does not support speech recognition")
    }

    /// [T-voice-minimax-tts-404] MiniMax's NATIVE TTS endpoint (`/v1/t2a_v2`)
    /// lives at the API host ROOT — NOT under the `/anthropic` chat-proxy path.
    /// Users configure the instance's base URL for chat as
    /// `https://api.minimax.io/anthropic` (or `.../anthropic/v1`,
    /// `https://api.minimaxi.com/anthropic`), so naively appending `/v1/t2a_v2`
    /// produced `.../anthropic/v1/t2a_v2` → HTTP 404. Strip a trailing
    /// `/anthropic` (and any `/v1`) segment so TTS hits the correct
    /// `https://<host>/v1/t2a_v2`. Chat requests are unaffected — they go through
    /// the OpenAI/Anthropic provider path, not this voice provider.
    override func effectiveBaseURL() -> String {
        var base = super.effectiveBaseURL()
        while base.hasSuffix("/") { base.removeLast() }
        for suffix in ["/v1", "/anthropic"] {
            if base.hasSuffix(suffix) { base = String(base.dropLast(suffix.count)) }
        }
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    override func voiceOutputEndpointPath() -> String { "/v1/t2a_v2" }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: voiceOutputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)  // Bearer {apiKey}, from base class

        // MiniMax-specific shape: speed becomes an integer 0~200.
        let speedInt = Int((request.speed ?? 1.0) * 100)
        // [T-voice-minimax-quicktest-2054] Quick Test (and any caller whose
        // model entries double as voices) passes the MODEL id in `voice`.
        // MiniMax voice ids are a separate namespace — sending the model id
        // as voice_id fails with 2054 "voice id not exist". Treat
        // voice == model as "no voice selected" and use the default.
        // [FEAT-261104-04] A custom voice entry: its id is the voice_id and
        // read-aloud sends it as the model too. Any entry id that is not a
        // `speech-…` model is such a voice, so it goes in voice_setting and the
        // default model synthesizes it. Model ids keep the path above as is.
        let customVoice = CustomVoiceProtocols.miniMaxCustomVoiceId(model: request.model)
        let requestedVoice = customVoice ?? ((request.voice == request.model) ? nil : request.voice)
        let body: [String: Any] = [
            "model": customVoice != nil ? defaultVoiceOutputModel() : (request.model ?? defaultVoiceOutputModel()),
            "text":  request.input,                                  // input -> text
            "stream": false,
            "voice_setting": [
                "voice_id": requestedVoice ?? defaultVoiceOutputVoice(),  // voice -> voice_id
                "speed":    speedInt,
                "vol":      100,
                "pitch":    0
            ],
            "audio_setting": [
                "sample_rate": 32000,
                "bitrate":     128000,
                "format":      request.responseFormat.rawValue
            ]
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    // MiniMax response: { "audio": { "audio": "base64..." }, "base_resp": { status_code, status_msg } }
    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlRequest = try buildVoiceOutputRequest(request)
        let rawData = try await executeRequest(urlRequest)
        let json = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        // [T-voice-minimax-tts-404] Surface MiniMax's own error (base_resp) instead
        // of a generic "unexpected format" — on failure (e.g. status_code 1008
        // "insufficient balance", 1004 auth) t2a_v2 returns NO audio, only
        // base_resp. Reporting the real status_msg makes the cause obvious in the
        // Quick Test / capsule instead of looking like a parser bug.
        if let base = json?["base_resp"] as? [String: Any],
           let code = base["status_code"] as? Int, code != 0 {
            let msg = (base["status_msg"] as? String) ?? "unknown error"
            // [FEAT-261104-04] Named reasons for the codes a custom voice_id
            // meets (2054 / 2042 / 2043 / 2038, key, balance).
            throw VoiceProviderError.service(CustomVoiceProtocols.miniMaxFailure(code: code, message: msg))
        }
        // [T-voice-minimax-quicktest-2054] Current t2a_v2 (api.minimaxi.com,
        // verified 2026-07-24) nests HEX-encoded audio at `data.audio`
        // (magic ID3 after unhex). Older deployments returned base64 at
        // `audio.audio` — keep that as fallback.
        if let dataSec = json?["data"] as? [String: Any],
           let encoded = dataSec["audio"] as? String {
            if let hexData = Self.decodeHex(encoded) { return hexData }
            if let b64Data = Data(base64Encoded: encoded) { return b64Data }
            throw VoiceProviderError.parseError("MiniMax TTS: data.audio is neither hex nor base64")
        }
        guard
            let audioSec  = json?["audio"] as? [String: Any],
            let base64Str = audioSec["audio"] as? String,
            let audioData = Data(base64Encoded: base64Str)
        else {
            throw VoiceProviderError.parseError("Unexpected MiniMax TTS response format")
        }
        return audioData
    }

    /// Strict hex → Data. Returns nil on odd length or any non-hex byte, so
    /// base64 payloads (which contain '+', '/', '=' etc.) fall through to the
    /// base64 branch instead of mis-decoding.
    private static func decodeHex(_ s: String) -> Data? {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var out = Data(capacity: bytes.count / 2)
        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    override func defaultVoiceOutputModel() -> String { "speech-2.8-hd" }
    override func defaultVoiceOutputVoice() -> String { "female-shaonv" }
}

// MARK: - Doubao / Volcano (TTS + ASR, two-credential auth, distinct formats)

final class DoubaoVoiceProvider: VoiceProvider {

    init(providerId: String, apiKey: String?) {
        super.init(providerId: providerId,
                   baseURL: "https://openspeech.bytedance.com",
                   apiKey: apiKey)
    }

    override func applyVoiceAuth(_ request: inout URLRequest) {
        guard let key = apiKey, !key.isEmpty else { return }
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
    }

    // -- TTS (v3 unidirectional streaming) ------------------------------------

    override func voiceOutputEndpointPath() -> String { "/api/v3/tts/unidirectional" }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: voiceOutputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        let raw = request.model ?? request.voice ?? defaultVoiceOutputVoice()
        let speaker = raw.hasPrefix("seed-tts-") ? defaultVoiceOutputVoice() : raw
        // [FEAT-261104-04] A cloned voice (S_… / icl_…) is served by the
        // voice-cloning resource; the service checks speaker against resource.
        let cloned = CustomVoiceProtocols.doubaoIsClonedSpeaker(speaker)
        let resourceId: String
        if cloned {
            resourceId = CustomVoiceProtocols.doubaoCloneResourceId
        } else if speaker.contains("_uranus_") || speaker.hasPrefix("saturn_") {
            resourceId = "seed-tts-2.0"
        } else {
            resourceId = "seed-tts-1.0"
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(resourceId, forHTTPHeaderField: "X-Api-Resource-Id")
        urlRequest.setValue("keep-alive", forHTTPHeaderField: "Connection")
        if cloned {
            // Required by the docs (voice_pack/doubao/09_…http.txt); sent only
            // on the new path so built-in voices keep their exact request.
            urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        }
        applyVoiceAuth(&urlRequest)

        let body: [String: Any] = [
            "req_params": [
                "text": request.input,
                "speaker": speaker,
                "audio_params": [
                    "format": request.responseFormat == .wav ? "wav" : "mp3",
                    "sample_rate": 24000
                ]
            ]
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    // v3 TTS returns HTTP chunked: each line is a JSON frame with base64 audio.
    // Collect all frames, concatenate the decoded audio data.
    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlRequest = try buildVoiceOutputRequest(request)
        let rawData = try await executeRequest(urlRequest)
        var audioChunks = Data()
        let lines = rawData.split(separator: UInt8(ascii: "\n"))
        for line in lines {
            // [FEAT-261104-04] Failures arrive as a frame inside an HTTP 200
            // (55000000 voice/resource mismatch, 45000000 permission or
            // concurrency): report the vendor's code and reason.
            if let frame = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
               let code = frame["code"] as? Int,
               let message = CustomVoiceProtocols.doubaoFrameFailure(code: code, message: frame["message"] as? String ?? "") {
                AppLogger(category: "DoubaoTTS").error("TTS frame error code=\(code) resource=\(urlRequest.value(forHTTPHeaderField: "X-Api-Resource-Id") ?? "-")")
                throw VoiceProviderError.service(message)
            }
            guard let frame = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let code = frame["code"] as? Int, code == 0,
                  let b64 = frame["data"] as? String, !b64.isEmpty,
                  let chunk = Data(base64Encoded: b64) else { continue }
            audioChunks.append(chunk)
        }
        guard !audioChunks.isEmpty else {
            let preview = String(data: rawData.prefix(500), encoding: .utf8) ?? "(binary \(rawData.count) bytes)"
            throw VoiceProviderError.parseError("Doubao v3 TTS: no audio frames in response. Raw: \(preview)")
        }
        return audioChunks
    }

    // -- ASR (v3 bigmodel flash recognize) ------------------------------------

    override func voiceInputEndpointPath() -> String { "/api/v3/auc/bigmodel/recognize/flash" }

    override func buildVoiceInputRequest(_ request: VoiceInputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: voiceInputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(CloudASRProtocols.doubaoResource(request.model), forHTTPHeaderField: "X-Api-Resource-Id")
        urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        urlRequest.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
        // [FIX-261104-30] A key without ";" is X-Api-Key, as applyVoiceAuth
        // sends it; "APP ID;Access Token" is the old console's header pair.
        // Recognition only: synthesis keeps applyVoiceAuth.
        for (name, value) in CloudASRProtocols.doubaoAuthHeaders(apiKey ?? "") {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CloudASRProtocols.doubaoBody(wav: request.audioData))
        return urlRequest
    }

    /// [FIX-261022-06, OpenMinis#468] The service answers in the
    /// X-Api-Status-Code / X-Api-Message headers (20000000 = OK) and may send
    /// an empty body on failure, so those are read here instead of reporting
    /// every failure as an unexpected response format.
    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        let urlRequest = try buildVoiceInputRequest(request)
        let resource = urlRequest.value(forHTTPHeaderField: "X-Api-Resource-Id") ?? ""
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceProviderError.parseError("Non-HTTP response")
        }
        let status = http.value(forHTTPHeaderField: "X-Api-Status-Code")
        let message = http.value(forHTTPHeaderField: "X-Api-Message")
        if status == "20000003" {
            // Silence: nothing to transcribe, not an error.
            return VoiceInputResponse(text: "", language: request.language, duration: nil)
        }
        if !(200..<300).contains(http.statusCode) || (status != nil && status != "20000000") {
            AppLogger(category: "DoubaoASR").error("flash failed: HTTP \(http.statusCode) status=\(status ?? "-") message=\(message ?? "-")")
            if http.statusCode == 401 || status == "45000010" { throw VoiceProviderError.authError }
            throw VoiceProviderError.service(CloudASRProtocols.doubaoFailure(
                statusCode: status, message: message, httpCode: http.statusCode, resource: resource))
        }
        return try parseVoiceInputResponse(data, request: request)
    }

    // v3 ASR response: { "result": { "text": "..." }, "audio_info": { ... } }
    override func parseVoiceInputResponse(_ data: Data,
                                          request: VoiceInputRequest) throws -> VoiceInputResponse {
        let rawPreview = String(data: data.prefix(500), encoding: .utf8) ?? "(binary)"
        AppLogger(category: "DoubaoASR").info("raw response (\(data.count) bytes): \(rawPreview)")
        guard
            let json   = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let result = json["result"] as? [String: Any],
            let text   = result["text"] as? String
        else {
            throw VoiceProviderError.parseError("Unexpected Doubao v3 ASR response format")
        }
        let duration = (json["audio_info"] as? [String: Any])?["duration"] as? Double
        return VoiceInputResponse(text: text, language: request.language,
                                  duration: duration.map { $0 / 1000 })
    }

    override func defaultVoiceInputModel() -> String  { "bigmodel" }
    override func defaultVoiceOutputModel() -> String { "zh_female_cancan_uranus_bigtts" }
    override func defaultVoiceOutputVoice() -> String { "zh_female_cancan_uranus_bigtts" }
}

// MARK: - iFlytek / Xunfei (ASR with HMAC-SHA256 signed URL)

final class XunfeiVoiceProvider: VoiceProvider {
    let appId:     String
    let apiSecret: String

    init(providerId: String, appId: String, apiKey: String, apiSecret: String) {
        self.appId     = appId
        self.apiSecret = apiSecret
        super.init(providerId: providerId,
                   baseURL: "https://iat-api.xfyun.cn",
                   apiKey: apiKey)
    }

    // Xunfei authenticates via a signed URL, not a header — no-op here.
    override func applyVoiceAuth(_ request: inout URLRequest) { }

    override var supportsVoiceOutput: Bool { true }

    /// Default Xunfei TTS voice (Chinese female). Overridable via request.voice.
    private static let defaultTTSVoice = "xiaoyan"

    /// Xunfei TTS is a WebSocket endpoint (tts-api.xfyun.cn/v2/tts) that streams
    /// base64 PCM frames, signed with the same HMAC scheme as ASR. We collect all
    /// frames and wrap the raw 16k PCM in a WAV header for AVAudioPlayer.
    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        // [FEAT-261104-04] "x5_clone:<res_id>" / "x6_clone:<res_id>" entries
        // are cloned voices, served by another WebSocket; everything else
        // stays on /v2/tts below.
        if let clone = CustomVoiceProtocols.xunfeiClone(request.voice) ?? CustomVoiceProtocols.xunfeiClone(request.model) {
            return try await synthesizeClonedVoice(text: request.input, vcn: clone.vcn, resId: clone.resId)
        }
        let host = "tts-api.xfyun.cn"
        let path = "/v2/tts"
        let signedURL = buildSignedURL(host: host, path: path, date: Date())
        guard let url = URL(string: signedURL) else {
            throw VoiceProviderError.parseError("Failed to build Xunfei TTS URL")
        }
        // [FEAT-261021-14] Routed like this instance's other requests;
        // a plain default session when the route is direct.
        let session = NetworkSessionFactory.makeSession(tag: networkTag, config: .default)
        let ws = session.webSocketTask(with: url)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        let voice = (request.voice?.isEmpty == false) ? request.voice! : Self.defaultTTSVoice
        let textB64 = Data(request.input.utf8).base64EncodedString()
        let body: [String: Any] = [
            "common": ["app_id": appId],
            "business": [
                "aue": "raw", "auf": "audio/L16;rate=16000",
                "vcn": voice, "tte": "UTF8"
            ],
            "data": ["status": 2, "text": textB64]
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        try await ws.send(.string(String(data: payload, encoding: .utf8) ?? ""))

        var pcm = Data()
        while true {
            switch try await ws.receive() {
            case .string(let s):
                guard let d = s.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                if let code = json["code"] as? Int, code != 0 {
                    throw VoiceProviderError.parseError("Xunfei TTS error code \(code): \(json["message"] as? String ?? "")")
                }
                if let data = json["data"] as? [String: Any],
                   let b64 = data["audio"] as? String,
                   let chunk = Data(base64Encoded: b64) {
                    pcm.append(chunk)
                    if (data["status"] as? Int) == 2 {   // last frame
                        guard !pcm.isEmpty else { throw VoiceProviderError.parseError("Xunfei TTS empty audio") }
                        return Self.wrapPCM16WAV(pcm, sampleRate: 16000)
                    }
                }
            case .data:
                continue
            @unknown default:
                break
            }
        }
    }

    /// [FEAT-261104-04] One-sentence voice cloning synthesis
    /// (wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone): one request frame,
    /// then MP3 frames until the one marked last. No retry here: a failure
    /// reports iFlytek's code.
    private func synthesizeClonedVoice(text: String, vcn: String, resId: String) async throws -> Data {
        let log = AppLogger(category: "XunfeiClone")
        let signed = CustomVoiceProtocols.xunfeiCloneURL(apiKey: apiKey ?? "", apiSecret: apiSecret, date: Date())
        guard let url = URL(string: signed) else {
            throw VoiceProviderError.parseError("Failed to build iFlytek voice clone URL")
        }
        let session = NetworkSessionFactory.makeSession(tag: networkTag, config: .default)
        let ws = session.webSocketTask(with: url)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        let frame = CustomVoiceProtocols.xunfeiCloneFrame(appId: appId, resId: resId, vcn: vcn, text: text)
        let payload = try JSONSerialization.data(withJSONObject: frame)
        do {
            try await ws.send(.string(String(decoding: payload, as: UTF8.self)))
        } catch {
            throw handshakeFailure(ws) ?? error
        }
        log.info("voice clone: sent vcn=\(vcn) textChars=\(text.count)")

        var mp3 = Data()
        while true {
            let message: URLSessionWebSocketTask.Message
            do { message = try await ws.receive() } catch {
                throw handshakeFailure(ws) ?? error
            }
            guard case .string(let s) = message else { continue }
            switch CustomVoiceProtocols.xunfeiCloneAccept(s) {
            case .failure(let reason):
                log.error("voice clone failed: \(reason)")
                throw VoiceProviderError.service(reason)
            case .audio(let chunk, let last):
                mp3.append(chunk)
                if last {
                    guard !mp3.isEmpty else { throw VoiceProviderError.parseError("iFlytek voice clone: empty audio") }
                    return mp3
                }
            case .other:
                continue
            }
        }
    }

    private func handshakeFailure(_ ws: URLSessionWebSocketTask) -> VoiceProviderError? {
        guard let status = (ws.response as? HTTPURLResponse)?.statusCode,
              let message = CustomVoiceProtocols.xunfeiHandshakeFailure(status: status) else { return nil }
        return .service(message)
    }

    /// Wrap signed 16-bit LE mono PCM in a WAV container.
    private static func wrapPCM16WAV(_ pcm: Data, sampleRate: Int) -> Data {
        let byteRate = sampleRate * 2, blockAlign = 2, dataSize = UInt32(pcm.count)
        var wav = Data()
        func le32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        wav.append("RIFF".data(using: .ascii)!); le32(36 + dataSize)
        wav.append("WAVE".data(using: .ascii)!); wav.append("fmt ".data(using: .ascii)!)
        le32(16); le16(1); le16(1); le32(UInt32(sampleRate)); le32(UInt32(byteRate))
        le16(UInt16(blockAlign)); le16(16)
        wav.append("data".data(using: .ascii)!); le32(dataSize); wav.append(pcm)
        return wav
    }

    /// [FIX-261022-06, OpenMinis#469] Dictation is the v2 WebSocket API
    /// (wss://iat-api.xfyun.cn/v2/iat): 16 kHz mono PCM in frames paced like a
    /// live microphone, then `{"data":{"status":2}}`. The clip was POSTed as one
    /// HTTP JSON in another API's shape, with the VAD's WAV (at the microphone
    /// rate) labelled raw 16 kHz PCM, which never worked. A session takes at
    /// most 60 s, so longer clips run as several sessions whose text is joined.
    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        guard let pcm = CloudASRProtocols.pcm16kMono(request.audioData) else {
            throw VoiceProviderError.parseError("iFlytek dictation needs WAV (PCM) audio")
        }
        let language = CloudASRProtocols.xunfeiLanguage(request.language)
        var text = ""
        for segment in CloudASRProtocols.xunfeiSegments(pcm) {
            text += try await dictate(CloudASRProtocols.xunfeiFrames(segment, appId: appId, language: language))
        }
        return VoiceInputResponse(text: text, language: request.language,
                                  duration: Double(pcm.count) / Double(2 * CloudASRProtocols.pcmRate))
    }

    /// One dictation session: sends `frames` at the live pace while a reader
    /// task collects the result.
    private func dictate(_ frames: [String]) async throws -> String {
        guard let url = URL(string: buildSignedURL(date: Date()).replacingOccurrences(of: "https://", with: "wss://")) else {
            throw VoiceProviderError.parseError("Failed to build Xunfei signed URL")
        }
        let session = NetworkSessionFactory.makeSession(tag: networkTag, config: .default)
        let ws = session.webSocketTask(with: url)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        let reader = Task { () throws -> String in
            let result = CloudASRProtocols.XunfeiResult()
            while true {
                let message: URLSessionWebSocketTask.Message
                do { message = try await ws.receive() } catch {
                    if let failure = error as? CloudASRProtocols.XunfeiResult.Failure { throw failure }
                    // The server closed without a last result: keep what arrived.
                    if !result.text.isEmpty { return result.text }
                    throw error
                }
                guard case .string(let s) = message else { continue }
                if try result.accept(s) { return result.text }
            }
        }
        do {
            for frame in frames {
                try await ws.send(.string(frame))
                try await Task.sleep(nanoseconds: CloudASRProtocols.xunfeiChunkIntervalNanos)
            }
        } catch {
            // A send fails once the server has answered with an error and
            // closed: the reader holds the reason.
            if let text = try? await reader.value { return text }
            reader.cancel()
            throw error
        }
        do {
            return try await reader.value
        } catch let failure as CloudASRProtocols.XunfeiResult.Failure {
            throw VoiceProviderError.service(Self.dictationFailure(failure))
        } catch {
            // [FIX-261104-30] A rejected handshake (401 / 403) is named.
            throw handshakeFailure(ws) ?? error
        }
    }

    /// [FIX-261104-30] The message for a dictation error code
    /// (asr_pack/06_xfyun_iat_v2_doc.txt, error code table). 10005 / 10313
    /// keep their credentials hint; 11200 is not only credentials.
    static func dictationFailure(_ failure: CloudASRProtocols.XunfeiResult.Failure) -> String {
        let head = failure.localizedDescription
        switch CloudASRProtocols.xunfeiFailureKind(code: failure.code) {
        case .credentials:
            return "\(head) (check the App ID, API Key and API Secret, and that dictation is enabled)"
        case .quota:
            return "\(head). " + AppLocalized("The total usage limit was reached, the feature is not enabled for this App ID, or its licence has expired. Check the package in the iFlytek console.",
                                              comment: "iFlytek dictation error 11200")
        case .dailyLimit:
            return "\(head). " + AppLocalized("The App ID has reached its daily limit.", comment: "iFlytek voice clone error 11201")
        case .qpsLimit:
            return "\(head). " + AppLocalized("Too many requests per second for this App ID. Try again in a moment.",
                                              comment: "iFlytek dictation error 11202")
        case .expired:
            return "\(head). " + AppLocalized("The licence has expired. Renew it in the iFlytek console.",
                                              comment: "iFlytek dictation error 11203")
        case .appBug:
            return "\(head). " + AppLocalized("This is a problem in Minis, not in your settings. Please report it.",
                                              comment: "iFlytek dictation error caused by the app (10114, 10165, 10200, 10160, 10161, 10163)")
        case .engineLicense:
            return "\(head). " + AppLocalized("The engine licence is insufficient. Open a ticket in the iFlytek console.",
                                              comment: "iFlytek dictation error 10010 / 10110")
        case .other:
            return head
        }
    }

    // MARK: - HMAC-SHA256 URL signature

    /// Dictation (/v2/iat) and built-in synthesis (/v2/tts) share it.
    /// [FIX-261104-30] Every query value is now percent-encoded
    /// (CloudASRProtocols.xunfeiSignedQuery); the signature is unchanged.
    private func buildSignedURL(host: String = "iat-api.xfyun.cn", path: String = "/v2/iat", date: Date) -> String {
        let query = CloudASRProtocols.xunfeiSignedQuery(apiKey: apiKey ?? "", apiSecret: apiSecret,
                                                        host: host, path: path, date: date)
        return "https://\(host)\(path)?\(query)"
    }
}

// MARK: - Google Gemini (native TTS via generateContent + AUDIO modality)

/// Gemini's TTS is NOT OpenAI-compatible: it uses
/// `POST {base}/v1beta/models/{model}:generateContent` with the API key in a
/// `?key=` query param and returns base64 raw PCM (24 kHz, 16-bit, mono) in
/// `candidates[0].content.parts[].inlineData.data`. We wrap that PCM in a WAV
/// header so AVAudioPlayer can play it.
final class GeminiVoiceProvider: VoiceProvider {

    /// Gemini prebuilt voices; default "Kore". Map an OpenAI-style voice name if
    /// the request carries one we recognize, else fall back to Kore.
    private static func geminiVoice(_ requested: String?) -> String {
        guard let v = requested, !v.isEmpty else { return "Kore" }
        // If the caller already passed a Gemini voice name, use it verbatim.
        let known: Set<String> = ["Kore", "Puck", "Charon", "Fenrir", "Aoede", "Zephyr", "Leda", "Orus"]
        if known.contains(v) { return v }
        return "Kore"
    }

    override var supportsVoiceInput: Bool { false }
    override var supportsVoiceOutput: Bool { true }
    override func defaultVoiceOutputModel() -> String { "gemini-2.5-flash-preview-tts" }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let model = request.model ?? defaultVoiceOutputModel()
        var base = effectiveBaseURL()
        // Normalize to a v1beta base (the configured base may be just the host).
        if !base.contains("/v1beta") {
            if base.hasSuffix("/") { base.removeLast() }
            base += "/v1beta"
        }
        let key = apiKey ?? ""
        let urlStr = "\(base)/models/\(model):generateContent?key=\(key)"
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid Gemini TTS URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "contents": [["parts": [["text": request.input]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": Self.geminiVoice(request.voice)
                        ]
                    ]
                ]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlRequest = try buildVoiceOutputRequest(request)
        let raw = try await executeRequest(urlRequest)
        guard let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw VoiceProviderError.parseError("Unexpected Gemini TTS response")
        }
        // Find the inlineData audio part.
        for part in parts {
            guard let inline = part["inlineData"] as? [String: Any],
                  let b64 = inline["data"] as? String,
                  let pcm = Data(base64Encoded: b64) else { continue }
            let mime = (inline["mimeType"] as? String) ?? "audio/L16;rate=24000"
            // If it's already a container (wav), return as-is; else wrap raw PCM.
            if mime.lowercased().contains("wav") { return pcm }
            let rate = Self.sampleRate(fromMime: mime)
            return Self.wrapPCMInWAV(pcm, sampleRate: rate)
        }
        throw VoiceProviderError.parseError("No audio in Gemini TTS response")
    }

    /// Parse the sample rate from a mime like "audio/L16;rate=24000" (default 24k).
    private static func sampleRate(fromMime mime: String) -> Int {
        if let r = mime.range(of: "rate="),
           let val = Int(mime[r.upperBound...].prefix(while: { $0.isNumber })) {
            return val
        }
        return 24000
    }

    /// Wrap signed 16-bit little-endian mono PCM in a minimal WAV container.
    private static func wrapPCMInWAV(_ pcm: Data, sampleRate: Int) -> Data {
        let channels = 1, bitsPerSample = 16
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = UInt32(pcm.count)
        var wav = Data()
        func le32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        wav.append("RIFF".data(using: .ascii)!)
        le32(36 + dataSize)
        wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!)
        le32(16)
        le16(1)                          // PCM
        le16(UInt16(channels))
        le32(UInt32(sampleRate))
        le32(UInt32(byteRate))
        le16(UInt16(blockAlign))
        le16(UInt16(bitsPerSample))
        wav.append("data".data(using: .ascii)!)
        le32(dataSize)
        wav.append(pcm)
        return wav
    }
}

// MARK: - ElevenLabs (TTS) — REST, xi-api-key header, returns MP3

/// ElevenLabs TTS. The model entry `id` carries the ElevenLabs voice_id; a fixed
/// model_id (`eleven_multilingual_v2`) drives synthesis. Endpoint:
/// POST {base}/v1/text-to-speech/{voice_id} → audio/mpeg (MP3).
final class ElevenLabsVoiceProvider: VoiceProvider {

    private static let defaultVoiceId = "21m00Tcm4TlvDq8ikWAM" // Rachel
    private static let modelId = "eleven_multilingual_v2"

    override var supportsVoiceInput: Bool { false }
    override var supportsVoiceOutput: Bool { true }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        // The selected model entry id is the ElevenLabs voice_id.
        let voiceId = (request.model?.isEmpty == false) ? request.model!
                    : ((request.voice?.isEmpty == false) ? request.voice! : Self.defaultVoiceId)
        var base = effectiveBaseURL()
        if base.hasSuffix("/") { base.removeLast() }
        if !base.contains("/v1") { base += "/v1" }
        guard let url = URL(string: "\(base)/text-to-speech/\(voiceId)") else {
            throw VoiceProviderError.parseError("ElevenLabs: bad URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(apiKey ?? "", forHTTPHeaderField: "xi-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        let body: [String: Any] = [
            "text": request.input,
            "model_id": Self.modelId,
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            return try await executeRequest(req)   // MP3 bytes
        } catch let VoiceProviderError.httpError(status, errorBody) {
            // [FEAT-261104-04] A pasted voice_id that is wrong, not in the
            // account, or needs a paid plan: say which, with ElevenLabs' code.
            if let message = CustomVoiceProtocols.elevenLabsFailure(status: status, body: errorBody) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, errorBody)
        }
    }

    /// [FEAT-261104-04] A 403 such as `voice_access_denied` or
    /// `subscription_required` is not a bad key: keep it out of "check the API
    /// key" so its own message shows.
    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        if CustomVoiceProtocols.elevenLabsFailure(status: status, body: body) != nil { return false }
        return super.isAuthFailure(status: status, body: body)
    }
}

// MARK: - Deepgram — ASR (/v1/listen) + TTS Aura (/v1/speak), Token header

/// Deepgram. ASR posts raw audio to /v1/listen?model=…; TTS (Aura) posts text to
/// /v1/speak?model=… and returns audio. Auth: `Authorization: Token <key>`.
final class DeepgramVoiceProvider: VoiceProvider {

    private static let defaultASRModel = "nova-2"
    private static let defaultTTSModel = "aura-asteria-en"

    override var supportsVoiceInput: Bool { true }
    override var supportsVoiceOutput: Bool { true }

    private func dgBase() -> String {
        var base = effectiveBaseURL()
        if base.hasSuffix("/") { base.removeLast() }
        if !base.contains("/v1") { base += "/v1" }
        return base
    }

    // -- TTS (Aura) --------------------------------------------------
    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let model = (request.model?.isEmpty == false) ? request.model! : Self.defaultTTSModel
        guard let url = URL(string: "\(dgBase())/speak?model=\(model)") else {
            throw VoiceProviderError.parseError("Deepgram: bad TTS URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Token \(apiKey ?? "")", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["text": request.input])
        return try await executeRequest(req)   // audio (mp3/wav per model)
    }

    // -- ASR ---------------------------------------------------------
    override func buildVoiceInputRequest(_ request: VoiceInputRequest) throws -> URLRequest {
        let model = (request.model?.isEmpty == false) ? request.model! : Self.defaultASRModel
        var qs = "model=\(model)&smart_format=true"
        if let lang = request.language, !lang.isEmpty { qs += "&language=\(lang)" }
        guard let url = URL(string: "\(dgBase())/listen?\(qs)") else {
            throw VoiceProviderError.parseError("Deepgram: bad ASR URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Token \(apiKey ?? "")", forHTTPHeaderField: "Authorization")
        req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        req.httpBody = request.audioData
        return req
    }

    override func parseVoiceInputResponse(_ data: Data, request: VoiceInputRequest) throws -> VoiceInputResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any],
              let channels = results["channels"] as? [[String: Any]],
              let alts = channels.first?["alternatives"] as? [[String: Any]],
              let transcript = alts.first?["transcript"] as? String else {
            throw VoiceProviderError.parseError("Unexpected Deepgram ASR response")
        }
        return VoiceInputResponse(text: transcript, language: request.language, duration: nil)
    }
}

// MARK: - Azure TTS (REST API, Ocp-Apim-Subscription-Key auth)

final class AzureTTSVoiceProvider: VoiceProvider {

    override var supportsVoiceInput: Bool { false }
    override var supportsVoiceOutput: Bool { true }
    override func defaultVoiceOutputModel() -> String { "azure-tts" }
    override func defaultVoiceOutputVoice() -> String { "zh-CN-XiaoxiaoNeural" }

    override func buildVoiceInputRequest(_ request: VoiceInputRequest) throws -> URLRequest {
        throw VoiceProviderError.unsupported("Azure TTS does not support speech recognition")
    }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: "/cognitiveservices/v1")
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        let voice = request.voice ?? defaultVoiceOutputVoice()
        let parts = voice.split(separator: "-", maxSplits: 2)
        let lang = parts.count >= 2 ? "\(parts[0])-\(parts[1])" : "en-US"
        let escaped = request.input
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let ssml = """
            <speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="\(lang)">\
            <voice name="\(voice)">\(escaped)</voice>\
            </speak>
            """

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("audio-24khz-48kbitrate-mono-mp3", forHTTPHeaderField: "X-Microsoft-OutputFormat")
        if let key = apiKey, !key.isEmpty {
            urlRequest.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        }
        urlRequest.httpBody = ssml.data(using: .utf8)
        return urlRequest
    }
}

// MARK: - Xiaomi MiMo (ASR + TTS, both ride on /v1/chat/completions,
// NOT the OpenAI /v1/audio/{transcriptions,speech} endpoints)

final class MimoVoiceProvider: VoiceProvider {

    override init(providerId: String, baseURL: String, apiKey: String?) {
        super.init(providerId: providerId, baseURL: baseURL, apiKey: apiKey)
    }

    override func defaultVoiceInputModel() -> String  { "mimo-v2.5-asr" }
    override func defaultVoiceOutputModel() -> String { "mimo-v2.5-tts" }
    override func defaultVoiceOutputVoice() -> String { "mimo_default" }

    // -- ASR -----------------------------------------------------------------

    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        let urlStr = composedURLString(path: "/v1/chat/completions")
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)

        let audioBase64 = request.audioData.base64EncodedString()
        let lang = request.language.flatMap { Self.iso639_1(from: $0) } ?? "auto"

        let body: [String: Any] = [
            "model": request.model ?? defaultVoiceInputModel(),
            "messages": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_audio",
                            "input_audio": [
                                "data": audioBase64,
                                "format": "wav"
                            ]
                        ]
                    ]
                ]
            ],
            "asr_options": ["language": lang]
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await executeRequest(urlRequest)
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = json["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let text = message["content"] as? String
        else {
            throw VoiceProviderError.parseError("Unexpected MiMo ASR response format")
        }
        let seconds = (json["usage"] as? [String: Any])?["seconds"] as? Double
        return VoiceInputResponse(text: text, language: nil, duration: seconds)
    }

    // -- TTS -----------------------------------------------------------------

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlStr = composedURLString(path: "/v1/chat/completions")
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)

        let apiModels: Set<String> = ["mimo-v2.5-tts", "mimo-v2.5-tts-voicedesign", "mimo-v2.5-tts-voiceclone"]
        let rawModel = request.model ?? defaultVoiceOutputModel()

        let apiModel: String
        let voiceId: String?
        if apiModels.contains(rawModel) {
            apiModel = rawModel
            voiceId = request.voice
        } else {
            apiModel = "mimo-v2.5-tts"
            voiceId = rawModel
        }

        let messages: [[String: Any]] = [
            ["role": "user", "content": ""],
            ["role": "assistant", "content": request.input]
        ]

        var audioParams: [String: Any] = ["format": "wav"]
        if apiModel != "mimo-v2.5-tts-voicedesign", let v = voiceId {
            audioParams["voice"] = v
        }

        let body: [String: Any] = [
            "model": apiModel,
            "messages": messages,
            "audio": audioParams
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await executeRequest(urlRequest)
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = json["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let audio = message["audio"] as? [String: Any],
            let b64 = audio["data"] as? String,
            let audioData = Data(base64Encoded: b64)
        else {
            throw VoiceProviderError.parseError("Unexpected MiMo TTS response format")
        }
        return audioData
    }
}

// MARK: - String crypto helpers (CryptoKit)

private extension String {
    /// HMAC-SHA256 of self keyed by `key`, base64-encoded.
    func voiceHMACSHA256Base64(key: String) -> String {
        let symmetricKey = SymmetricKey(data: Data(key.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(self.utf8), using: symmetricKey)
        return Data(mac).base64EncodedString()
    }

    var voiceURLEncoded: String {
        addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self
    }
}

// MARK: - OpenRouter — dedicated voice endpoints + chat-audio

/// OpenRouter voice (OpenMinis#280 for the catalog roles; Android
/// `OpenRouterVoiceProvider` must be kept in step).
///
/// OpenRouter serves voice on three routes, each taking a DISJOINT model set:
///   • `POST /api/v1/audio/speech` — the models listed by
///     `GET /models?output_modalities=speech` (fish-audio, minimax speech,
///     kokoro, …; voiceRole "tts");
///   • `POST /api/v1/audio/transcriptions` — the models listed by
///     `?output_modalities=transcription` (whisper, gpt-4o-transcribe, nova-3,
///     qwen3-asr, voxtral, …; voiceRole "stt");
///   • `POST /api/v1/chat/completions` — chat models: audio-preview output for
///     TTS (gpt-audio family only), an `input_audio` part for ASR.
///
/// Sending a model to another set's route fails, and on OpenRouter that
/// failure can be a 401 whose body is NOT about the key — see
/// `isAuthFailure`. So routing follows the catalog tag
/// (`LLMModel.voiceRole`), and model-name guessing is only the fallback for
/// untagged models. (An earlier version of this comment claimed
/// `/audio/speech` does not exist. It does; the ids probed then — e.g.
/// `openai/tts-1` — simply were not OpenRouter speech models.)
///
/// The chat-audio route carries three hard constraints (each verified against
/// the live API with a real key):
///   • `modalities: ["text","audio"]` + `audio: {voice, format}`;
///   • `stream: true` is MANDATORY — otherwise
///     `{"error":{"message":"Audio output requires stream: true"}}`;
///   • while streaming, `audio.format` accepts ONLY `pcm16` — `wav` returns
///     "does not support 'wav' when stream=true. Supported values are:
///     'pcm16'".
///
/// Its SSE body is an ordinary chat-completions stream with two extra fields
/// per delta: `audio.data` (base64 PCM16 chunk) and `audio.transcript`. We
/// accumulate the PCM and wrap it in a WAV container, because `synthesize`
/// must return something `AVAudioPlayer(data:)` can open and headerless PCM
/// is not that.
final class OpenRouterVoiceProvider: VoiceProvider {

    private let orLogger = AppLogger(category: "VoiceProvider")

    /// OpenAI's audio-preview models emit 24 kHz mono PCM16; OpenRouter proxies
    /// that stream unchanged. There is no field in the response announcing the
    /// rate, so it is fixed here — a wrong value would play at the wrong pitch,
    /// which is immediately audible if it ever changes.
    private static let pcmSampleRate = 24000

    /// Where a TTS request goes.
    enum TTSRoute: Equatable { case speechEndpoint, chatAudio, unsupported }

    /// Pre-#280 name rule for chat-audio TTS, kept for untagged models.
    private static func looksLikeChatAudio(_ modelId: String) -> Bool {
        let id = modelId.lowercased()
        guard id.contains("audio") else { return false }
        return id.contains("gpt") || id.contains("openai")
    }

    /// [T-openrouter-voice-catalog] Pick the TTS route. Tagged models go by
    /// tag: "tts" → speech endpoint, the chat-audio allowlist → chat, any
    /// other tag (a chat model such as Lyria, an ASR model) → unsupported,
    /// raised as a clear error instead of a request that can only fail.
    /// Untagged models keep the old name rule for chat-audio. Otherwise they go
    /// to the speech endpoint when they declare audio output (they passed the
    /// picker's gate) or their name says TTS.
    static func ttsRoute(modelId: String, model: LLMModel?) -> TTSRoute {
        if VoiceRole.openRouterChatAudioModels.contains(modelId) { return .chatAudio }
        switch model?.voiceRole {
        case .some(VoiceRole.tts): return .speechEndpoint
        case nil: break
        default: return .unsupported
        }
        if looksLikeChatAudio(modelId) { return .chatAudio }
        let declaresAudioOut = model?.capabilities.supportedModalities.contains(.audioOutput) ?? false
        let nameSaysTTS = LLMModel.inferDedicatedVoiceModality(id: modelId, displayName: model?.displayName ?? modelId)
            .map { $0.contains(.audioOutput) } ?? false
        return (declaresAudioOut || nameSaysTTS) ? .speechEndpoint : .unsupported
    }

    // MARK: - ASR

    /// OpenRouter splits transcription across TWO endpoints that serve
    /// DISJOINT model sets: `/audio/transcriptions` takes only the models of
    /// the transcription catalog, and `chat/completions` with `input_audio`
    /// takes only chat models (it explicitly rejects whisper: "is a
    /// transcription model and cannot be used with the chat/completions
    /// endpoint"). So this is routed per model.
    ///
    /// [T-openrouter-voice-catalog] A tagged model goes by its tag ("stt" →
    /// transcriptions, a chat model → chat). The name rule below is only the
    /// fallback for untagged ids — 10 of the 22 live transcription models
    /// (qwen3-asr, voxtral, parakeet, chirp-3, …) match none of its words.
    override func usesChatBasedASR(model: LLMModel) -> Bool {
        Self.routesASRThroughChat(model)
    }

    static func routesASRThroughChat(_ model: LLMModel) -> Bool {
        if VoiceRole.openRouterChatAudioModels.contains(model.id) { return true }
        if let role = model.voiceRole { return role != VoiceRole.stt }
        return !isDedicatedTranscriptionModel(model.id)
    }

    /// FALLBACK ONLY, for models with no catalog tag (custom entries, models
    /// saved before OpenMinis#280): ids that look like transcription models.
    ///
    /// Deepgram is matched VENDOR-qualified, never by the bare engine name:
    /// `nova-2`/`nova-3` alone also matches `amazon/nova-2-lite-v1`, a chat
    /// model that would then be misrouted.
    static func isDedicatedTranscriptionModel(_ modelId: String) -> Bool {
        let id = modelId.lowercased()
        return id.contains("whisper")
            || id.contains("transcribe")     // gpt-4o[-mini]-transcribe
            || id.contains("deepgram/")
    }

    // MARK: - Auth + attribution

    /// Response-body phrases OpenRouter uses when the credential itself is
    /// rejected. Only these make a 401/403 an auth error.
    private static let authFailurePhrases = [
        "user not found", "no auth credentials", "invalid api key", "invalid_api_key",
    ]

    static func isAuthFailureBody(status: Int, body: Data?) -> Bool {
        guard status == 401 || status == 403,
              let body, let text = String(data: body, encoding: .utf8)?.lowercased() else { return false }
        return authFailurePhrases.contains { text.contains($0) }
    }

    /// [T-openrouter-voice-catalog] OpenMinis#280. A 401 on OpenRouter is not
    /// always about the key: sending a model to a route it is not served on
    /// also came back 401, and reporting that as "check the API key" sent users
    /// hunting for a credential problem that did not exist. Only a body that
    /// actually says so is an auth error; anything else keeps its status and
    /// OpenRouter's own message (`VoiceProviderError.httpError`).
    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        Self.isAuthFailureBody(status: status, body: body)
    }

    /// Same attribution headers the models request already sends.
    override func applyVoiceAuth(_ request: inout URLRequest) {
        super.applyVoiceAuth(&request)
        request.setValue("https://github.com/OpenMinis/OpenMinis", forHTTPHeaderField: "HTTP-Referer")
        request.setValue("Minis App", forHTTPHeaderField: "X-Title")
    }

    // MARK: - TTS

    /// The voices OpenAI's audio-preview models accept, as returned verbatim in
    /// their own 400 ("Supported values are: …"). Used only to recognise a
    /// valid name on the CHAT-AUDIO route, never to pick one — and never
    /// applied to dedicated speech models, whose voices are their own.
    private static let knownVoices: Set<String> = [
        "alloy", "echo", "fable", "onyx", "nova", "shimmer", "coral",
        "verse", "ballad", "ash", "sage", "marin", "cedar",
    ]

    /// Pick the `audio.voice` value for the CHAT-AUDIO route.
    ///
    /// Callers do not agree on what `VoiceOutputRequest.voice` means: for
    /// vendors where a catalog entry IS a voice (ElevenLabs voice_id, Doubao
    /// speaker) the entry id is passed straight through, and Quick Test follows
    /// that convention by sending `entry.model.id`. For chat-audio the model
    /// and the voice are separate axes, so that convention arrives as
    /// `voice: "openai/gpt-audio"` and the upstream answers
    /// "Invalid value: 'openai/gpt-audio'. Supported values are: 'alloy', …".
    ///
    /// So: honour a voice the vendor actually knows, and otherwise fall back to
    /// the default rather than forwarding something that is certain to fail.
    private func resolvedVoice(_ requested: String?, modelId: String) -> String {
        guard let requested, !requested.isEmpty else { return defaultVoiceOutputVoice() }
        let lowered = requested.lowercased()
        if Self.knownVoices.contains(lowered) { return lowered }
        orLogger.info("OpenRouter chat-audio: ignoring non-voice '\(requested)' for \(modelId), using \(defaultVoiceOutputVoice())")
        return defaultVoiceOutputVoice()
    }

    /// `voice` for the speech endpoint: forwarded as-is, because each vendor's
    /// voices are its own (fish-audio reference ids, minimax voice_ids, kokoro
    /// names) and OpenAI's list says nothing about them. Omitted when empty, or
    /// when it is just the model id — Quick Test and read-aloud pass the entry
    /// id as the voice, and a model id is never a voice.
    static func speechVoice(_ requested: String?, modelId: String) -> String? {
        guard let v = requested?.trimmingCharacters(in: .whitespaces), !v.isEmpty, v != modelId else { return nil }
        return v
    }

    /// `POST /v1/audio/speech` for a dedicated speech model.
    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let modelId = request.model ?? defaultVoiceOutputModel()
        let urlStr = composedURLString(path: voiceOutputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)

        var body: [String: Any] = [
            "model": modelId,
            "input": request.input,
            "response_format": request.responseFormat.rawValue,
        ]
        if let voice = Self.speechVoice(request.voice, modelId: modelId) { body["voice"] = voice }
        if let speed = request.speed { body["speed"] = speed }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let modelId = request.model ?? defaultVoiceOutputModel()
        switch Self.ttsRoute(modelId: modelId, model: request.resolvedModel) {
        case .speechEndpoint:
            return try await executeRequest(buildVoiceOutputRequest(request))
        case .unsupported:
            orLogger.warning("OpenRouter TTS: \(modelId) is not a speech model (voiceRole=\(request.resolvedModel?.voiceRole ?? "nil"))")
            throw VoiceProviderError.unsupported(
                "\(modelId) does not support speech synthesis on OpenRouter. Pick a text-to-speech model.")
        case .chatAudio:
            break
        }

        let urlStr = composedURLString(path: "/v1/chat/completions")
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)

        let body: [String: Any] = [
            "model": modelId,
            "modalities": ["text", "audio"],
            "audio": [
                "voice": resolvedVoice(request.voice, modelId: modelId),
                // pcm16 is the ONLY value accepted while streaming, and
                // streaming is mandatory — so this is fixed, not a preference.
                "format": "pcm16",
            ],
            "stream": true,
            "messages": [
                ["role": "user", "content": request.input],
            ],
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await NetworkSessionFactory.plain(tag: networkTag).bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceProviderError.parseError("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            // Drain the body so the server's message survives into the error —
            // an opaque "HTTP 400" is what made this bug hard to place.
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            if isAuthFailure(status: http.statusCode, body: errData) {
                orLogger.error("OpenRouter voice auth failed: HTTP \(http.statusCode)")
                throw VoiceProviderError.authError
            }
            orLogger.error("OpenRouter chat-audio failed: HTTP \(http.statusCode) body=\(String(data: errData, encoding: .utf8) ?? "")")
            throw VoiceProviderError.httpError(http.statusCode, errData)
        }

        var pcm = Data()
        var transcript = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let chunk = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: chunk) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]] else { continue }
            for choice in choices {
                guard let delta = choice["delta"] as? [String: Any],
                      let audio = delta["audio"] as? [String: Any] else { continue }
                if let b64 = audio["data"] as? String,
                   let part = Data(base64Encoded: b64) {
                    pcm.append(part)
                }
                if let t = audio["transcript"] as? String { transcript += t }
            }
        }

        guard !pcm.isEmpty else {
            throw VoiceProviderError.parseError(
                "OpenRouter returned no audio data for \(modelId)"
                + (transcript.isEmpty ? "" : " (transcript: \(transcript.prefix(80)))"))
        }
        orLogger.info("OpenRouter chat-audio ok model=\(modelId) pcmBytes=\(pcm.count) transcriptChars=\(transcript.count)")
        return Self.wrapPCM16InWAV(pcm, sampleRate: Self.pcmSampleRate)
    }

    /// Wrap signed 16-bit little-endian mono PCM in a minimal WAV container so
    /// `AVAudioPlayer(data:)` can open it.
    static func wrapPCM16InWAV(_ pcm: Data, sampleRate: Int) -> Data {
        let channels = 1, bitsPerSample = 16
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = UInt32(pcm.count)
        var wav = Data()
        func le32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        wav.append("RIFF".data(using: .ascii)!)
        le32(36 + dataSize)
        wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!)
        le32(16)
        le16(1)                          // PCM
        le16(UInt16(channels))
        le32(UInt32(sampleRate))
        le32(UInt32(byteRate))
        le16(UInt16(blockAlign))
        le16(UInt16(bitsPerSample))
        wav.append("data".data(using: .ascii)!)
        le32(dataSize)
        wav.append(pcm)
        return wav
    }
}

// MARK: - Zhipu GLM-TTS  [FEAT-261104-04]
//
// POST https://open.bigmodel.cn/api/paas/v4/audio/speech, Bearer auth, body
// {model:"glm-tts", input, voice, response_format}; a non-streaming 200 is the
// audio itself (voice_pack/zhipu/02_文本转语音API.txt). Zhipu instances used to
// fall through to the generic provider, which composed
// `.../api/paas/v4/v1/audio/speech` (404). Only speech synthesis is Zhipu's
// own here: recognition stays exactly as the generic provider sent it.
final class ZhipuVoiceProvider: VoiceProvider {
    override func defaultVoiceOutputModel() -> String { CustomVoiceProtocols.zhipuModel }
    override func defaultVoiceOutputVoice() -> String { CustomVoiceProtocols.zhipuDefaultVoice }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = CustomVoiceProtocols.zhipuSpeechURL(base: effectiveBaseURL())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        let pick = CustomVoiceProtocols.zhipuModelAndVoice(model: request.model, voice: request.voice)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CustomVoiceProtocols.zhipuBody(
            model: pick.model, voice: pick.voice, text: request.input, speed: request.speed))
        return urlRequest
    }

    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        if CustomVoiceProtocols.zhipuFailure(body: body) != nil { return false }
        return super.isAuthFailure(status: status, body: body)
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlRequest = try buildVoiceOutputRequest(request)
        do {
            return try await executeRequest(urlRequest)   // WAV bytes
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.zhipuFailure(body: body) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }
}

// MARK: - Fish Audio (OpenAI-compatible layer)  [FEAT-261105-02]
//
// https://api.fish.audio/compat/v1 speaks the OpenAI protocol: Bearer auth,
// POST /audio/speech and /audio/transcriptions. Only the defaults, the
// model/voice pick and the error text are Fish's own; the request shapes are
// the base class's.
final class FishAudioVoiceProvider: VoiceProvider {
    override func defaultVoiceInputModel() -> String  { CustomVoiceProtocols.fishASRModel }
    override func defaultVoiceOutputModel() -> String { CustomVoiceProtocols.fishTTSModel }
    override func defaultVoiceOutputVoice() -> String { "" }

    /// Always the compat base, so the base class's `/v1/audio/...` paths join
    /// to `.../compat/v1/audio/...` (its /v1 de-duplication), never /v1/v1.
    override func effectiveBaseURL() -> String {
        CustomVoiceProtocols.fishCompatBase(super.effectiveBaseURL())
    }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: voiceOutputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        let pick = CustomVoiceProtocols.fishModelAndVoice(model: request.model, voice: request.voice)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CustomVoiceProtocols.fishBody(
            model: pick.model, voice: pick.voice, text: request.input,
            format: CustomVoiceProtocols.fishFormat(request.responseFormat.rawValue), speed: request.speed))
        return urlRequest
    }

    /// 401 gets Fish's own message below; 403 stays "check the API key".
    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        status == 401 ? false : super.isAuthFailure(status: status, body: body)
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        do {
            return try await super.synthesize(request)
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.fishFailure(status: status, body: body, synthesis: true) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }

    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        do {
            return try await super.transcribe(request)
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.fishFailure(status: status, body: body, synthesis: false) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }
}

// BEGIN CustomVoiceProtocols
// MARK: - Custom (vendor-cloned) voices: wire formats  [FEAT-261104-04]
//
// A user pastes the id of a voice already cloned at the vendor as an Add Custom
// Model entry with Audio output; read-aloud then sends that entry id as both
// `model` and `voice`. These helpers decide when an id is such a voice, ONLY by
// the id shapes the vendor documents, and build that request. Anything they do
// not recognise goes down the vendor's existing path unchanged.
//
// Sources: the vendor pages fetched 2026-11-04 (voice_pack/<vendor>/NN_*.txt,
// cited per function). `[DOC-UNSPECIFIED]` marks a point the docs leave open;
// the choice follows the official example or demo and is listed in the
// FEAT-261104-04 report for verification against a live account.
//
// Foundation + CryptoKit only: MinisTests/Standalone/CustomVoiceIdTests.swift
// compiles this block as is.
enum CustomVoiceProtocols {

    /// "<Vendor> voice error <code>: <reason>" - what the read-aloud capsule
    /// and Quick Test show.
    static func failure(_ vendor: String, _ code: String, _ reason: String) -> String {
        AppLocalized("\(vendor) voice error \(code): \(reason)",
                     comment: "Speech synthesis failed with the vendor's own error code; the last part says why")
    }

    static var reasonVoiceNotFound: String {
        AppLocalized("The voice ID does not exist in this account. Check the ID you entered.",
                     comment: "Vendor TTS error: unknown voice id")
    }
    static var reasonVoiceDenied: String {
        AppLocalized("This account is not allowed to use this voice.", comment: "Vendor TTS error: voice not authorised")
    }
    static var reasonConcurrency: String {
        AppLocalized("Too many requests at once for this plan. Try again shortly.", comment: "Vendor TTS error: concurrency limit")
    }
    static var reasonBalance: String {
        AppLocalized("Not enough balance or credits on the account.", comment: "Vendor TTS error: out of credit")
    }
    static var reasonBadKey: String {
        AppLocalized("The API key is invalid.", comment: "Vendor TTS error: key rejected")
    }

    // MARK: ElevenLabs

    /// A friendly message for the error codes a pasted voice_id runs into, or
    /// nil for any other error (which keeps its existing handling).
    /// Errors are `{"detail":{"type","code","message","request_id"}}`
    /// (voice_pack/elevenlabs/08_errors.txt).
    static func elevenLabsFailure(status: Int, body: Data?) -> String? {
        guard let body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let detail = obj["detail"] as? [String: Any],
              let code = detail["code"] as? String else { return nil }
        let reason: String
        switch code {
        case "voice_not_found", "invalid_voice_id":
            reason = AppLocalized("The voice ID does not exist in this account. Copy the voice_id again from Voices on elevenlabs.io.",
                                  comment: "ElevenLabs TTS error: unknown voice id")
        case "subscription_required":
            reason = AppLocalized("This needs a paid ElevenLabs subscription.", comment: "ElevenLabs TTS error: paid plan needed")
        case "voice_access_denied":
            reason = reasonVoiceDenied
        case "model_access_denied":
            reason = AppLocalized("This account is not allowed to use this model.", comment: "Vendor TTS error: model not authorised")
        case "insufficient_credits":
            reason = reasonBalance
        case "concurrent_limit_exceeded":
            reason = reasonConcurrency
        default:
            return nil
        }
        return failure("ElevenLabs", "\(status) \(code)", reason)
    }

    // MARK: MiniMax

    /// Whether an entry id names a MiniMax speech MODEL. Every model the
    /// endpoint takes is `speech-…` (2.8-hd/turbo, 2.6-hd/turbo, 02-hd/turbo,
    /// 01-hd/turbo; voice_pack/minimax/01_t2a_http_en.txt). Any other entry id
    /// is the voice_id itself: read-aloud sends it as the model too, which the
    /// endpoint would reject as a model.
    static func miniMaxIsModelId(_ id: String) -> Bool { id.hasPrefix("speech-") }

    /// The custom voice an entry id carries, or nil for a model id / no id.
    static func miniMaxCustomVoiceId(model: String?) -> String? {
        guard let id = model?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
              !miniMaxIsModelId(id) else { return nil }
        return id
    }

    /// Cloned voice_id rules (voice_pack/minimax/02_voice_clone_en.txt): 8-256
    /// characters, first a letter, only letters, digits, `-` and `_`, not
    /// ending in `-` or `_`. Only a hint when adding the entry - never a
    /// reason to refuse it (voice-design ids are generated by the service).
    static func miniMaxVoiceIdLooksValid(_ id: String) -> Bool {
        let chars = Array(id)
        guard (8...256).contains(chars.count), let first = chars.first, let last = chars.last,
              first.isASCII, first.isLetter, last != "-", last != "_" else { return false }
        return chars.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// base_resp.status_code (voice_pack/minimax/05_errorcodes_en.txt).
    static func miniMaxFailure(code: Int, message: String) -> String {
        let reason: String
        switch code {
        case 2054: reason = reasonVoiceNotFound
        case 2042: reason = AppLocalized("Only the account that created this voice can use it.",
                                         comment: "MiniMax TTS error 2042")
        case 2043: reason = AppLocalized("This model does not support this voice ID.",
                                         comment: "MiniMax TTS error 2043")
        case 2038: reason = AppLocalized("The account has not completed real-name verification.",
                                         comment: "MiniMax TTS error 2038")
        case 1004, 2049: reason = reasonBadKey
        case 1008, 2053: reason = reasonBalance
        default: reason = message.isEmpty ? "unknown error" : message
        }
        return failure("MiniMax", "\(code)", reason)
    }

    // MARK: Doubao / Volcano

    /// A voice cloned with the voice-cloning API: "S_..." or the "icl_..." id
    /// the query API returns (voice_pack/doubao/01_1329505.txt:1012).
    static func doubaoIsClonedSpeaker(_ speaker: String) -> Bool {
        speaker.hasPrefix("S_") || speaker.hasPrefix("icl_")
    }

    /// X-Api-Resource-Id for cloned voices, "豆包声音复刻大模型2.0"
    /// (voice_pack/doubao/09_unidirectional-streaming-text-to-speech-http.txt).
    /// The optional `req_params.model` (standard / expressive) is not sent: the
    /// documented default applies.
    static let doubaoCloneResourceId = "seed-icl-2.0"

    /// A frame of the chunked response that reports a failure, as a message;
    /// nil for audio frames (code 0) and the closing frame (20000000).
    /// The service reports these inside an HTTP 200 body, e.g. an unknown or
    /// foreign cloned voice under any resource gives `55000000 "resource ID is
    /// mismatched with speaker related resource"` (live probe 2026-11-04,
    /// voice_pack/doubao/FINDINGS_live_tests.md §7). Codes:
    /// voice_pack/doubao/05_http-chunked-sse-unidirectional-streaming-v3.txt.
    static func doubaoFrameFailure(code: Int, message: String) -> String? {
        guard code != 0, code != 20_000_000 else { return nil }
        let lower = message.lowercased()
        let reason: String
        if lower.contains("mismatched") {
            reason = AppLocalized("The voice does not match its resource. A cloned voice (S_…) must have finished training and belong to this account.",
                                  comment: "Doubao TTS error 55000000: voice and resource do not match")
        } else if lower.contains("speaker permission denied") {
            reason = reasonVoiceDenied
        } else if lower.contains("quota exceeded") {
            reason = reasonConcurrency
        } else if code == 40_402_003 {
            reason = AppLocalized("The text is too long for one request.", comment: "Vendor TTS error: text too long")
        } else {
            reason = message.isEmpty ? "unknown error" : message
        }
        return failure("Doubao", "\(code)", reason)
    }

    // MARK: Alibaba Bailian

    /// Models a voice can be cloned for AND that the HTTP SpeechSynthesizer
    /// serves: Qwen-Audio-TTS and CosyVoice (voice_pack/alibaba/01_声音复刻.txt,
    /// 18_ / 19_ *-tts-http-api.txt). The Qwen-Audio *realtime* models are
    /// WebSocket-only, so their voices are not offered here.
    static let alibabaCloneTargetModels = [
        "qwen-audio-3.1-tts-plus", "qwen-audio-3.1-tts-flash",
        "qwen-audio-3.0-tts-plus", "qwen-audio-3.0-tts-flash",
        "cosyvoice-v3.5-plus", "cosyvoice-v3.5-flash",
        "cosyvoice-v3-plus", "cosyvoice-v3-flash", "cosyvoice-v2",
    ]

    /// The target_model of a cloned voice id, or nil when `voiceId` is not one.
    /// Ids are `{target_model}-{prefix}-{unique}` with a prefix of at most 10
    /// letters and digits (voice_pack/alibaba/02_voice-clone-design-http-api.txt),
    /// e.g. "qwen-audio-3.0-tts-flash-myvoice-xxxxxx"; synthesis must use that
    /// same model, or the call fails.
    static func alibabaCloneTargetModel(voiceId: String) -> String? {
        for model in alibabaCloneTargetModels.sorted(by: { $0.count > $1.count })
        where voiceId.hasPrefix(model + "-") {
            let rest = voiceId.dropFirst(model.count + 1)
            guard let dash = rest.firstIndex(of: "-") else { continue }
            let prefix = rest[..<dash]
            let unique = rest[rest.index(after: dash)...]
            guard (1...10).contains(prefix.count),
                  prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                  !unique.isEmpty else { continue }
            return model
        }
        return nil
    }

    /// POST {origin}/api/v1/services/audio/tts/SpeechSynthesizer
    /// (voice_pack/alibaba/19_cosyvoice-tts-http-api.txt). The docs give the
    /// workspace host `{WorkspaceId}.cn-beijing.maas.aliyuncs.com`.
    /// [DOC-UNSPECIFIED] whether `dashscope.aliyuncs.com` (which the docs ask
    /// users to migrate from) serves this path too: the configured host is kept.
    static func alibabaSynthesizerURL(base: String) -> String? {
        guard let parts = URLComponents(string: base), let scheme = parts.scheme,
              let host = parts.host, !host.isEmpty else { return nil }
        let port = parts.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)/api/v1/services/audio/tts/SpeechSynthesizer"
    }

    /// The documented example's body, without its optional sample_rate.
    static func alibabaSynthesizerBody(model: String, voice: String, text: String, format: String) -> [String: Any] {
        ["model": model, "input": ["text": text, "voice": voice, "format": format]]
    }

    /// mp3 (default) | pcm | wav | opus.
    static func alibabaFormat(_ requested: String) -> String {
        ["wav", "opus"].contains(requested) ? requested : "mp3"
    }

    /// `output.audio.url` of a non-streaming answer - valid for 24 hours, the
    /// audio itself is fetched from it.
    static func alibabaAudioURL(_ data: Data) -> URL? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = obj["output"] as? [String: Any],
              let audio = output["audio"] as? [String: Any],
              let url = audio["url"] as? String, !url.isEmpty else { return nil }
        return URL(string: url)
    }

    /// [DOC-UNSPECIFIED] The failure body is not on the fetched pages; the
    /// DashScope `{"code","message"}` shape is read when present.
    static func alibabaFailure(status: Int, body: Data?) -> String? {
        guard let body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = obj["code"] as? String else { return nil }
        let message = (obj["message"] as? String) ?? ""
        return failure("Alibaba Bailian", "\(status) \(code)", message.isEmpty ? code : message)
    }

    // MARK: Zhipu

    static let zhipuModel = "glm-tts"
    static let zhipuDefaultVoice = "tongtong"

    /// Origin of the configured chat base (`/api/paas/v4`, `/api/coding/paas/v4`
    /// ...) plus the documented path.
    static func zhipuSpeechURL(base: String) -> String {
        let origin: String
        if let parts = URLComponents(string: base), let scheme = parts.scheme, let host = parts.host, !host.isEmpty {
            origin = "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
        } else {
            origin = "https://open.bigmodel.cn"
        }
        return origin + "/api/paas/v4/audio/speech"
    }

    /// `model` is always "glm-tts" (the only documented value). The voice
    /// field takes system and cloned voices alike, and cloned ids have no
    /// documented shape (only the example "voice_clone_20240315_143052_001"),
    /// so an entry id that is not the model is sent as the voice verbatim.
    static func zhipuModelAndVoice(model: String?, voice: String?) -> (model: String, voice: String) {
        let entry = model?.trimmingCharacters(in: .whitespaces) ?? ""
        if entry.isEmpty || entry.lowercased().hasPrefix(zhipuModel) {
            let v = voice?.trimmingCharacters(in: .whitespaces) ?? ""
            return (zhipuModel, (v.isEmpty || v == entry) ? zhipuDefaultVoice : v)
        }
        return (zhipuModel, entry)
    }

    /// The documented example body (voice_pack/zhipu/02_文本转语音API.txt):
    /// wav, since a bare pcm answer carries no sample rate for the player.
    static func zhipuBody(model: String, voice: String, text: String, speed: Float?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "wav"]
        if let speed { body["speed"] = speed }
        return body
    }

    /// `{"error":{"code","message"}}`, e.g. 1214 "音色id不存在"
    /// (voice_pack/zhipu/01_GLM-TTS指南.txt).
    static func zhipuFailure(body: Data?) -> String? {
        guard let body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = obj["error"] as? [String: Any] else { return nil }
        let code = (error["code"] as? String) ?? (error["code"] as? Int).map(String.init) ?? ""
        guard !code.isEmpty else { return nil }
        let message = (error["message"] as? String) ?? ""
        return failure("Zhipu", code, code == "1214" ? reasonVoiceNotFound : (message.isEmpty ? code : message))
    }

    // MARK: Fish Audio  [FEAT-261105-02]
    //
    // The OpenAI-protocol compatibility layer (voice_pack/fishaudio/
    // 25_compat_openai.txt, compat_capabilities.txt). Every Fish voice - library,
    // cloned or designed - is one opaque id that goes in `voice`, so there is no
    // id shape to recognise: an entry id is either a model name or a voice id.

    static let fishTTSModel = "fish-audio/s2.1-pro-free"
    static let fishASRModel = "fish-audio/transcribe-1"
    /// The OpenAI names the layer accepts as aliases for fish-audio/s2.1-pro
    /// (and, for ASR, fish-audio/transcribe-1). Any other non-Fish name is a 400.
    static let fishModelAliases: Set<String> = [
        "tts-1", "tts-1-hd", "gpt-4o-mini-tts",
        "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe",
    ]

    /// Whether an entry id names a model rather than a voice.
    static func fishIsModelId(_ id: String) -> Bool {
        let lower = id.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("fish-audio/") || fishModelAliases.contains(lower)
    }

    /// `model` and `voice` for a speech request. Read-aloud sends the entry id
    /// as both: a model entry speaks the model's default voice (`""`, as in
    /// the docs - never the model name, which is a 400); any other entry id is
    /// a pasted voice id, read by the free default model.
    static func fishModelAndVoice(model: String?, voice: String?) -> (model: String, voice: String) {
        let entry = model?.trimmingCharacters(in: .whitespaces) ?? ""
        if !entry.isEmpty, !fishIsModelId(entry) { return (fishTTSModel, entry) }
        let v = voice?.trimmingCharacters(in: .whitespaces) ?? ""
        let pickedVoice = (v.isEmpty || fishIsModelId(v)) ? "" : v
        return (entry.isEmpty ? fishTTSModel : entry, pickedVoice)
    }

    /// The compatibility base (`…/compat/v1`, `…/compat/api/v1`,
    /// `…/compat/openai/v1`) as configured. A base without `/compat` (the user
    /// typed just `https://api.fish.audio`, the native API host) is pointed at
    /// `/compat/v1` on the same host, since the native API has no
    /// /audio/speech; a bare `/compat` gets its `/v1`.
    static func fishCompatBase(_ base: String) -> String {
        var b = base.trimmingCharacters(in: .whitespaces)
        while b.hasSuffix("/") { b.removeLast() }
        if b.lowercased().contains("/compat") {
            return b.lowercased().hasSuffix("/compat") ? b + "/v1" : b
        }
        guard let parts = URLComponents(string: b), let scheme = parts.scheme,
              let host = parts.host, !host.isEmpty else { return "https://api.fish.audio/compat/v1" }
        return "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "") + "/compat/v1"
    }

    /// mp3 | wav | opus | pcm | pcm16 are served; aac is refused with a 400, so
    /// it becomes mp3. mp3 is what every cloud caller asks for: a WAV answer
    /// carries a placeholder header (sizes 4294967076 / 4294967040).
    static func fishFormat(_ requested: String) -> String {
        ["mp3", "wav", "opus"].contains(requested) ? requested : "mp3"
    }

    static func fishBody(model: String, voice: String, text: String, format: String, speed: Float?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": format]
        if let speed { body["speed"] = speed }
        return body
    }

    /// Errors are the OpenAI envelope `{"error":{"code":<int>,"message","type"}}`
    /// (25_compat_openai.txt "Error handling"); the status codes mean what
    /// 29_errors.txt says. Named reasons for the codes a user can act on;
    /// nil keeps the existing handling (403, 404, 5xx, ...).
    /// `synthesis` = a speech request: its 400 is almost always the voice id.
    static func fishFailure(status: Int, body: Data?, synthesis: Bool) -> String? {
        let reason: String
        switch status {
        case 400 where synthesis:
            reason = AppLocalized("The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used.",
                                  comment: "Fish Audio TTS error 400: unknown voice id")
        case 401:
            reason = reasonBadKey
        case 402:
            reason = AppLocalized("This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio.",
                                  comment: "Fish Audio error 402; keep fish-audio/s2.1-pro-free as is")
        case 429:
            reason = AppLocalized("Too many requests at once (the Starter tier allows 5). Try again shortly.",
                                  comment: "Fish Audio error 429: concurrency limit")
        default:
            return nil
        }
        return failure("Fish Audio", "\(status)", reason)
    }

    // MARK: iFlytek voice cloning

    /// "x5_clone" = standard edition, "x6_clone" = multi-style edition
    /// (voice_pack/xunfei/01_reproduction_standard.txt:55-58).
    static let xunfeiCloneVoices = ["x5_clone", "x6_clone"]

    /// A cloning entry: "x5_clone:<res_id>" / "x6_clone:<res_id>". res_id has no
    /// documented shape, so the edition prefix is how the user marks one; ids
    /// without it stay on /v2/tts.
    static func xunfeiClone(_ entryId: String?) -> (vcn: String, resId: String)? {
        guard let entryId else { return nil }
        for vcn in xunfeiCloneVoices where entryId.hasPrefix(vcn + ":") {
            let resId = entryId.dropFirst(vcn.count + 1).trimmingCharacters(in: .whitespaces)
            guard !resId.isEmpty, resId.count <= 1024 else { return nil }
            return (vcn, resId)
        }
        return nil
    }

    static let xunfeiCloneHost = "cn-huabei-1.xf-yun.com"
    static let xunfeiClonePath = "/v1/private/voice_clone"

    /// RFC1123 in GMT, as the demo's `format_date_time`.
    static func xunfeiDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }

    /// voice_pack/xunfei/05_general_url_authentication.txt, 1.2.2.
    static func xunfeiSignatureOrigin(host: String, date: String, path: String) -> String {
        "host: \(host)\ndate: \(date)\nGET \(path) HTTP/1.1"
    }

    static func xunfeiSignature(origin: String, apiSecret: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(origin.utf8), using: SymmetricKey(data: Data(apiSecret.utf8)))
        return Data(mac).base64EncodedString()
    }

    static func xunfeiAuthorization(apiKey: String, signature: String) -> String {
        let origin = "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signature)\""
        return Data(origin.utf8).base64EncodedString()
    }

    /// wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone?authorization=..&date=..&host=..
    /// with every value form-encoded, like the demo's `urlencode`.
    static func xunfeiCloneURL(apiKey: String, apiSecret: String, date: Date) -> String {
        let dateStr = xunfeiDate(date)
        let signature = xunfeiSignature(
            origin: xunfeiSignatureOrigin(host: xunfeiCloneHost, date: dateStr, path: xunfeiClonePath),
            apiSecret: apiSecret)
        let authorization = xunfeiAuthorization(apiKey: apiKey, signature: signature)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return "wss://\(xunfeiCloneHost)\(xunfeiClonePath)?authorization=\(enc(authorization))&date=\(enc(dateStr))&host=\(enc(xunfeiCloneHost))"
    }

    /// The one frame the demo sends (demo_standard_python/.../tts.py; the
    /// multi-style demo differs only in vcn). mp3 ("lame").
    /// [DOC-UNSPECIFIED] sample_rate: the docs list only 24000, the demo sends
    /// 16000 - the demo's value is used.
    /// [DOC-UNSPECIFIED] LanguageID / languageID: required in the parameter
    /// table, absent from both the docs' example and the demo; documented
    /// default 0 = Chinese. Not sent, so voices trained in Chinese are assumed.
    static func xunfeiCloneFrame(appId: String, resId: String, vcn: String, text: String) -> [String: Any] {
        [
            "header": ["app_id": appId, "res_id": resId, "status": 2],
            "parameter": [
                "tts": [
                    "vcn": vcn,
                    "volume": 50, "rhy": 0, "pybuffer": 1, "speed": 50, "pitch": 50,
                    "bgs": 0, "reg": 0, "rdn": 0,
                    "audio": ["encoding": "lame", "sample_rate": 16000, "channels": 1, "bit_depth": 16, "frame_size": 0],
                    "pybuf": ["encoding": "utf8", "compress": "raw", "format": "plain"],
                ] as [String: Any],
            ],
            "payload": [
                "text": [
                    "encoding": "utf8", "compress": "raw", "format": "plain",
                    "status": 2, "seq": 0,
                    "text": Data(text.utf8).base64EncodedString(),
                ] as [String: Any],
            ],
        ]
    }

    enum XunfeiCloneFrame: Equatable {
        case audio(Data, last: Bool)
        case failure(String)
        case other
    }

    /// One answer frame: `header.code` 0 = fine, audio base64 at
    /// `payload.audio.audio`, the last frame has `payload.audio.status` 2 (the
    /// demo) or `header.status` 2.
    static func xunfeiCloneAccept(_ text: String) -> XunfeiCloneFrame {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let header = obj["header"] as? [String: Any] else { return .other }
        let code = (header["code"] as? Int) ?? 0
        if code != 0 {
            let message = (header["message"] as? String) ?? (obj["message"] as? String) ?? ""
            return .failure(xunfeiFailure(code: code, message: message))
        }
        let audio = (obj["payload"] as? [String: Any])?["audio"] as? [String: Any]
        let last = (audio?["status"] as? Int) == 2 || (header["status"] as? Int) == 2
        let bytes = (audio?["audio"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        if bytes.isEmpty && !last { return .other }
        return .audio(bytes, last: last)
    }

    /// Synthesis error codes (voice_pack/xunfei/01_reproduction_standard.txt).
    static func xunfeiFailure(code: Int, message: String) -> String {
        let reason: String
        switch code {
        case 26004: reason = AppLocalized("The res_id is invalid. It only works with the App ID it was trained under.",
                                          comment: "iFlytek voice clone error 26004")
        case 10010: reason = AppLocalized("No licence for this service, or the licence is used up.",
                                          comment: "iFlytek voice clone error 10010")
        case 11200: reason = AppLocalized("This feature is not enabled for the App ID.",
                                          comment: "iFlytek voice clone error 11200")
        case 11201: reason = AppLocalized("The App ID has reached its daily limit.",
                                          comment: "iFlytek voice clone error 11201")
        case 10313: reason = AppLocalized("The App ID and API key do not match.",
                                          comment: "iFlytek voice clone error 10313")
        case 10114, 26005, 26006: reason = AppLocalized("The session timed out. Try again.",
                                                        comment: "iFlytek voice clone session timeout")
        default: reason = message.isEmpty ? "unknown error" : message
        }
        return failure("iFlytek", "\(code)", reason)
    }

    /// Handshake rejections (voice_pack/xunfei/04_online_tts_v2.txt, the
    /// shared gateway): 401 = signature, 403 = clock skew or IP whitelist.
    /// [DOC-UNSPECIFIED] the cloning page itself lists no handshake codes.
    static func xunfeiHandshakeFailure(status: Int) -> String? {
        switch status {
        case 401: return failure("iFlytek", "HTTP 401", AppLocalized("The signature was rejected. Check the API Key and API Secret.",
                                                                    comment: "iFlytek handshake 401"))
        case 403: return failure("iFlytek", "HTTP 403", AppLocalized("Rejected. Check the device clock and the IP whitelist.",
                                                                    comment: "iFlytek handshake 403"))
        default: return nil
        }
    }
}
// END CustomVoiceProtocols
