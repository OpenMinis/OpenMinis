import Foundation
import CryptoKit

// MARK: - Cloud ASR wire formats (Bailian / iFlytek / Doubao)
//
// [FIX-261022-06, OpenMinis#468 / #469] The cloud ASR vendors whose protocol is
// not OpenAI's /audio/transcriptions. Foundation only, so the Standalone test
// compiles this file as is. Android (CloudAsrProtocols.kt) and Windows
// (speech/cloud_asr.rs) build the same requests; all three run
// src/shared/voice-asr/cloud_asr_vectors.json.
//
// Sources (fetched 2026-10-22):
// - Bailian qwen3-asr-flash, OpenAI-compatible mode:
//   help.aliyun.com/zh/model-studio/qwen-asr-api-reference
// - iFlytek dictation (streaming) v2: www.xfyun.cn/doc/asr/voicedictation/API.html
// - Volcengine flash recognition: www.volcengine.com/docs/6561/1631584

enum CloudASRProtocols {

    // MARK: Audio: any PCM WAV -> 16 kHz mono 16-bit PCM

    static let pcmRate = 16_000

    /// The samples of a RIFF/WAVE file (16-bit integer or 32-bit float PCM, any
    /// rate, any channel count) as 16 kHz mono 16-bit little-endian PCM, or nil
    /// when `wav` is not such a file. Channels are averaged; the rate is
    /// converted by linear interpolation, which is enough for speech. The VAD
    /// writes WAV at the microphone's own rate (often 48 kHz).
    static func pcm16kMono(_ wav: Data) -> Data? {
        let b = [UInt8](wav)
        func ascii(_ at: Int) -> String { String(bytes: b[at..<at + 4], encoding: .ascii) ?? "" }
        func u16(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        guard b.count >= 12, ascii(0) == "RIFF", ascii(8) == "WAVE" else { return nil }

        var format = 0, channels = 0, rate = 0, bits = 0
        var dataStart = -1, dataLen = 0
        var pos = 12
        while pos + 8 <= b.count {
            let id = ascii(pos)
            let len = u32(pos + 4)
            let body = pos + 8
            if id == "fmt ", body + 16 <= b.count {
                format = u16(body)
                channels = u16(body + 2)
                rate = u32(body + 4)
                bits = u16(body + 14)
                if format == 0xFFFE, len >= 26, body + 26 <= b.count {
                    // WAVE_FORMAT_EXTENSIBLE: the real format is the sub-format's first word.
                    format = u16(body + 24)
                }
            } else if id == "data" {
                dataStart = body
                // A streamed WAV may carry 0 or 0xFFFFFFFF here: take what is there.
                dataLen = len > 0 ? min(len, b.count - body) : b.count - body
                break
            }
            pos = body + len + (len & 1)
        }
        let isInt16 = format == 1 && bits == 16
        let isFloat32 = format == 3 && bits == 32
        guard dataStart >= 0, channels > 0, rate > 0, isInt16 || isFloat32 else { return nil }

        let frameBytes = channels * bits / 8
        let frames = dataLen / frameBytes
        guard frames > 0 else { return Data() }
        var mono = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels {
                let at = dataStart + f * frameBytes + c * bits / 8
                if isInt16 {
                    sum += Float(Int16(bitPattern: UInt16(u16(at)))) / 32768
                } else {
                    sum += Float(bitPattern: UInt32(u32(at)))
                }
            }
            mono[f] = sum / Float(channels)
        }
        let outFrames = rate == pcmRate ? frames : frames * pcmRate / rate
        let step = Double(rate) / Double(pcmRate)
        var out = Data(capacity: outFrames * 2)
        for i in 0..<outFrames {
            let x = Double(i) * step
            let i0 = min(Int(x), frames - 1)
            let i1 = min(i0 + 1, frames - 1)
            let v = mono[i0] + (mono[i1] - mono[i0]) * Float(x - Double(i0))
            var s = Int16(max(-1, min(1, v)) * 32767).littleEndian
            out.append(Data(bytes: &s, count: 2))
        }
        return out
    }

    /// 16 kHz mono 16-bit PCM in a 44-byte WAV header.
    static func wav16k(_ pcm: Data) -> Data {
        var wav = Data(capacity: 44 + pcm.count)
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; wav.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        wav.append(contentsOf: Array("RIFF".utf8)); le32(36 + pcm.count)
        wav.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(1)
        le32(pcmRate); le32(pcmRate * 2); le16(2); le16(16)
        wav.append(contentsOf: Array("data".utf8)); le32(pcm.count)
        wav.append(pcm)
        return wav
    }

    // MARK: iFlytek dictation (streaming) v2: wss://iat-api.xfyun.cn/v2/iat

    /// One session takes at most 60 s of audio (error 10114): cut at 55 s.
    static let xunfeiSegmentBytes = 55 * pcmRate * 2
    /// Bytes per message: two 40 ms frames of 16 kHz PCM, sent every 40 ms.
    static let xunfeiChunkBytes = 2 * 1280
    static let xunfeiChunkIntervalNanos: UInt64 = 40_000_000

    /// "zh-CN" / "en" / nil -> the `business.language` value; Chinese unless English.
    static func xunfeiLanguage(_ tag: String?) -> String {
        primaryLanguage(tag) == "en" ? "en_us" : "zh_cn"
    }

    /// `pcm` (16 kHz mono 16-bit) in sessions of at most `xunfeiSegmentBytes`.
    static func xunfeiSegments(_ pcm: Data) -> [Data] {
        stride(from: 0, to: pcm.count, by: xunfeiSegmentBytes).map {
            pcm.subdata(in: pcm.startIndex + $0 ..< pcm.startIndex + min($0 + xunfeiSegmentBytes, pcm.count))
        }
    }

    /// The text messages of one session: the first carries `common` and
    /// `business`, every audio message carries `data` with status 0 (first)
    /// or 1, and the session ends with `{"data":{"status":2}}`, which must be sent.
    static func xunfeiFrames(_ pcm: Data, appId: String, language: String) -> [String] {
        let chunks: [Data] = pcm.isEmpty ? [Data()] : stride(from: 0, to: pcm.count, by: xunfeiChunkBytes).map {
            pcm.subdata(in: pcm.startIndex + $0 ..< pcm.startIndex + min($0 + xunfeiChunkBytes, pcm.count))
        }
        var out: [String] = []
        for (i, chunk) in chunks.enumerated() {
            var msg: [String: Any] = [
                "data": [
                    "status": i == 0 ? 0 : 1,
                    "format": "audio/L16;rate=16000",
                    "encoding": "raw",
                    "audio": chunk.base64EncodedString(),
                ] as [String: Any],
            ]
            if i == 0 {
                msg["common"] = ["app_id": appId]
                // A recorded clip may hold pauses: do not end at the default 2 s of silence.
                msg["business"] = ["language": language, "domain": "iat", "accent": "mandarin", "eos": 10_000] as [String: Any]
            }
            out.append(jsonString(msg))
        }
        out.append(jsonString(["data": ["status": 2]]))
        return out
    }

    /// [FIX-261104-30] The query of a signed dictation / synthesis URL
    /// (asr_pack/06_xfyun_iat_v2_doc.txt, the authentication section and its Go assembleAuthUrl):
    /// HMAC-SHA256 over "host: ..\ndate: ..\nGET path HTTP/1.1", the
    /// authorization base64'd, then every value percent-encoded with only
    /// alphanumerics and -._~ kept - the doc's example URL (date as
    /// Wed%2C%2010%20Jul...). The authorization was sent raw: a 32-hex APIKey
    /// gives a fixed-length origin with no '=' padding and rarely '+' or '/',
    /// but the date's ',' and ':' were never encoded.
    static func xunfeiSignedQuery(apiKey: String, apiSecret: String, host: String, path: String, date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let dateStr = f.string(from: date)
        let origin = "host: \(host)\ndate: \(dateStr)\nGET \(path) HTTP/1.1"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(origin.utf8), using: SymmetricKey(data: Data(apiSecret.utf8)))
        let signature = Data(mac).base64EncodedString()
        let authOrigin = "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signature)\""
        let authorization = Data(authOrigin.utf8).base64EncodedString()
        return "authorization=\(xunfeiQueryEncoded(authorization))&date=\(xunfeiQueryEncoded(dateStr))&host=\(xunfeiQueryEncoded(host))"
    }

    static func xunfeiQueryEncoded(_ s: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// [FIX-261104-30] Dictation error codes (06, error code table): which
    /// hint the message gets. 10005 / 10313 keep the credentials hint.
    enum XunfeiFailureKind: String {
        case credentials, quota, dailyLimit = "daily_limit", qpsLimit = "qps_limit", expired
        case appBug = "app_bug", engineLicense = "engine_license", other
    }

    static func xunfeiFailureKind(code: Int) -> XunfeiFailureKind {
        switch code {
        case 10005, 10313: return .credentials
        case 11200: return .quota
        case 11201: return .dailyLimit
        case 11202: return .qpsLimit
        case 11203: return .expired
        case 10114, 10165, 10200, 10160, 10161, 10163: return .appBug
        case 10010, 10110: return .engineLicense
        default: return .other
        }
    }

    /// [FIX-261104-30] Handshake rejections (06, the authentication result table): 401 = signature;
    /// 403 = clock skew (message names date / x-date) or the IP whitelist
    /// ("Your IP address is not allowed"). URLSessionWebSocketTask exposes the
    /// status but not the body, so iOS sees a 403 as `forbidden`.
    enum XunfeiHandshakeKind: String {
        case signature, clock, ipWhitelist = "ip_whitelist", forbidden, other
    }

    static func xunfeiHandshakeKind(status: Int, message: String?) -> XunfeiHandshakeKind {
        switch status {
        case 401: return .signature
        case 403:
            let m = (message ?? "").lowercased()
            if m.contains("ip address is not allowed") { return .ipWhitelist }
            if m.contains("date") { return .clock }
            return .forbidden
        default: return .other
        }
    }

    /// Collects the result messages of one session. Without `dwa=wpgs` every
    /// piece is final and they are joined in `sn` order; a `pgs:"rpl"` piece
    /// (dynamic correction) replaces the pieces named by `rg` as well.
    final class XunfeiResult {
        struct Failure: Error, LocalizedError {
            let code: Int
            let message: String
            var errorDescription: String? { "iFlytek error \(code): \(message)" }
        }

        private var pieces: [Int: String] = [:]

        /// Feeds one server message; true once the last result (data.status 2) arrived.
        func accept(_ message: String) throws -> Bool {
            guard let d = message.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
            let code = (json["code"] as? NSNumber)?.intValue ?? 0
            if code != 0 { throw Failure(code: code, message: json["message"] as? String ?? "") }
            guard let data = json["data"] as? [String: Any] else { return false }
            if let result = data["result"] as? [String: Any] {
                let sn = (result["sn"] as? NSNumber)?.intValue ?? pieces.count + 1
                if result["pgs"] as? String == "rpl",
                   let rg = result["rg"] as? [NSNumber], rg.count == 2, rg[0].intValue <= rg[1].intValue {
                    for k in rg[0].intValue...rg[1].intValue { pieces[k] = nil }
                }
                // cw[0] is the best candidate; the others only appear with wbest.
                pieces[sn] = (result["ws"] as? [[String: Any]] ?? [])
                    .compactMap { (($0["cw"] as? [[String: Any]])?.first)?["w"] as? String }
                    .joined()
            }
            return (data["status"] as? NSNumber)?.intValue == 2
        }

        var text: String { pieces.keys.sorted().compactMap { pieces[$0] }.joined() }
    }

    // MARK: Bailian qwen3-asr-flash: {base}/compatible-mode/v1/chat/completions

    static let bailianASRModel = "qwen3-asr-flash"

    /// The model a Bailian transcription runs on. Paraformer / SenseVoice /
    /// Fun-ASR ids (the old template default was paraformer-realtime-v2) are
    /// WebSocket or file-URL only and have no route in the compatible mode, so
    /// they go to qwen3-asr-flash, the one ASR family that mode serves.
    ///
    /// [OpenMinis#545] A Qwen-Omni id (qwen3.8-omni-flash, ...) is kept: the
    /// user picked it, and it transcribes on the same endpoint through
    /// `bailianOmniBody`. A realtime id (`-realtime`, asr or omni) is
    /// WebSocket-only, so it falls back like any other id.
    static func bailianModel(_ requested: String?) -> String {
        let id = (requested ?? "").trimmingCharacters(in: .whitespaces)
        let lower = id.lowercased()
        guard lower.hasPrefix("qwen"), !isRealtimeModel(lower) else { return bailianASRModel }
        return lower.contains("asr") || isBailianOmni(lower) ? id : bailianASRModel
    }

    /// [OpenMinis#545] A Qwen-Omni model (multimodal chat that hears audio).
    static func isBailianOmni(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.hasPrefix("qwen") && lower.contains("omni") && !isRealtimeModel(lower)
    }

    /// [OpenMinis#545] A realtime model (WebSocket / Realtime API only), never
    /// a one-shot transcription model: `-realtime` and its dated / suffixed
    /// forms (`...-realtime-2025-09-15`, `...-realtime-latest`).
    static func isRealtimeModel(_ model: String) -> Bool {
        model.lowercased().contains("realtime")
    }

    /// [OpenMinis#545] What a Qwen-Omni model is told: transcribe, nothing else
    /// (an omni model handed only audio would answer it, not write it down).
    static func bailianOmniInstruction(language: String?) -> String {
        "You are a speech-to-text transcription engine. Output ONLY the exact verbatim transcription of the audio. "
            + "No commentary, no translation, no markdown, no extra text. If the audio is empty or unintelligible, "
            + "output an empty string. Language hint: \(primaryLanguage(language) ?? "auto")."
    }

    /// [OpenMinis#545] The request for a Qwen-Omni model, as Bailian's Qwen-Omni
    /// docs write it: the clip as a data URL with its `format`, the
    /// instruction as text, text-only output, and streamed - Qwen3-Omni-Flash
    /// and Qwen3.5-Omni answer only a streamed request (an error otherwise),
    /// Qwen3.8-Omni-Flash takes both. No `asr_options` (an ASR-model option).
    static func bailianOmniBody(model: String, wav: Data, language: String?) -> [String: Any] {
        [
            "model": model,
            "messages": [[
                "role": "user",
                "content": [
                    [
                        "type": "input_audio",
                        "input_audio": ["data": "data:audio/wav;base64," + wav.base64EncodedString(), "format": "wav"],
                    ] as [String: Any],
                    ["type": "text", "text": bailianOmniInstruction(language: language)],
                ],
            ] as [String: Any]],
            "modalities": ["text"],
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
    }

    /// [OpenMinis#545] The text of a streamed (SSE) chat completion read whole:
    /// every `data:` line's `choices[0].delta.content`, joined. Nil when no
    /// line was a chat chunk (an error body, another shape).
    static func bailianStreamParse(_ body: Data) -> String? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        var out = "", chunks = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]",
                  let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]] else { continue }
            chunks += 1
            if let content = (choices.first?["delta"] as? [String: Any])?["content"] as? String { out += content }
        }
        return chunks > 0 ? out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// The request body: the clip as a data URL in an `input_audio` part, and
    /// `asr_options.language` only when the language is known (the docs: leave
    /// it out for uncertain or mixed speech).
    static func bailianBody(model: String, wav: Data, language: String?) -> [String: Any] {
        var options: [String: Any] = ["enable_itn": false]
        if let lang = primaryLanguage(language) { options["language"] = lang }
        return [
            "model": model,
            "messages": [[
                "role": "user",
                "content": [[
                    "type": "input_audio",
                    "input_audio": ["data": "data:audio/wav;base64," + wav.base64EncodedString()],
                ] as [String: Any]],
            ] as [String: Any]],
            "stream": false,
            "asr_options": options,
        ]
    }

    /// `choices[0].message.content` and `usage.seconds`, or nil for another shape.
    static func bailianParse(_ body: Data) -> (text: String, seconds: Double?)? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any],
              let text = message["content"] as? String else { return nil }
        let seconds = ((json["usage"] as? [String: Any])?["seconds"] as? NSNumber)?.doubleValue
        return (text, seconds)
    }

    // MARK: Volcengine flash recognition

    /// The flash API's resource; the docs' model list (2026-09-29) files it under model 2.0.
    static let doubaoFlashResource = "volc.bigasr.auc_turbo"

    /// The `X-Api-Resource-Id` to send: a model id that is itself a resource id
    /// ("volc.…") is used as is, so a resource Volcengine grants an account can
    /// be entered as the model without an app update; anything else is the
    /// flash resource.
    static func doubaoResource(_ model: String?) -> String {
        let id = (model ?? "").trimmingCharacters(in: .whitespaces)
        return id.hasPrefix("volc.") ? id : doubaoFlashResource
    }

    static func doubaoBody(wav: Data) -> [String: Any] {
        [
            "user": ["uid": "minis_user"],
            "audio": ["data": wav.base64EncodedString()],
            // enable_punc defaults to false in the API, which left dictation unpunctuated.
            "request": ["model_name": "bigmodel", "enable_itn": true, "enable_punc": true] as [String: Any],
        ]
    }

    /// [FIX-261104-30] The request headers for an API Key field. The new
    /// console's key goes in X-Api-Key, as always. The old console's
    /// credentials, entered as "APP ID;Access Token", become X-Api-App-Key +
    /// X-Api-Access-Key (asr_pack/02_flash_doc.txt, old-console header table:
    /// App-Key, Access-Key, Resource-Id, Request-Id, Sequence - no Connect-Id).
    /// Split at the first ";", both halves trimmed; an empty half keeps the
    /// whole field as X-Api-Key. Stored keys hold no ";", so nothing changes
    /// for them. [DOC-UNSPECIFIED] not tried with real old-console credentials.
    static func doubaoAuthHeaders(_ apiKey: String) -> [(String, String)] {
        guard !apiKey.isEmpty else { return [] }
        if let semi = apiKey.firstIndex(of: ";") {
            let app = apiKey[..<semi].trimmingCharacters(in: .whitespaces)
            let access = apiKey[apiKey.index(after: semi)...].trimmingCharacters(in: .whitespaces)
            if !app.isEmpty && !access.isEmpty {
                return [("X-Api-App-Key", app), ("X-Api-Access-Key", access)]
            }
        }
        return [("X-Api-Key", apiKey)]
    }

    /// [FIX-261104-30] What a failed flash call means, from the live responses
    /// in voice_pack/doubao/FINDINGS_live_tests.md: 45000010 / 401 = the key,
    /// 45000292 / 429 = concurrency quota (the concurrent edition not bought),
    /// 45000030 / 403 = the resource is not granted, 20000003 = silence.
    enum DoubaoFailureKind: String {
        case auth, concurrency, notGranted = "not_granted", silence, other
    }

    static func doubaoFailureKind(statusCode: String?, message: String?, httpCode: Int) -> DoubaoFailureKind {
        let code = statusCode.flatMap { $0.isEmpty ? nil : $0 }
        let detail = message.flatMap { $0.isEmpty ? nil : $0 }
        if code == "45000010" || httpCode == 401 { return .auth }
        if code == "45000292" || httpCode == 429 { return .concurrency }
        if code == "45000030" || httpCode == 403 || detail?.range(of: "resource", options: .caseInsensitive) != nil
            || detail?.range(of: "grant", options: .caseInsensitive) != nil {
            return .notGranted
        }
        if code == "20000003" { return .silence }
        return .other
    }

    /// A readable message for a failed flash call. The service reports in the
    /// X-Api-Status-Code / X-Api-Message headers and the body may be empty.
    static func doubaoFailure(statusCode: String?, message: String?, httpCode: Int, resource: String) -> String {
        let code = statusCode.flatMap { $0.isEmpty ? nil : $0 }
        let detail = message.flatMap { $0.isEmpty ? nil : $0 }
        let head = "Doubao ASR failed" + (code.map { " (\($0))" } ?? " (HTTP \(httpCode))") + (detail.map { ": \($0)" } ?? "")
        switch doubaoFailureKind(statusCode: statusCode, message: message, httpCode: httpCode) {
        case .auth:
            return "\(head). Check the API Key (Volcengine new console)."
        case .concurrency:
            return "\(head). " + AppLocalized(
                "Concurrency quota exceeded: the concurrent edition has to be bought in the Volcengine console. For personal use, set the model to the hourly edition, volc.seedasr.sauc.duration.",
                comment: "Doubao ASR error 45000292 / HTTP 429")
        case .notGranted:
            return "\(head). " + AppLocalized(
                "The resource \"\(resource)\" is not enabled for this account: enable the matching service in the Volcengine console, or set the model to a resource id you have enabled, such as volc.seedasr.sauc.duration.",
                comment: "Doubao ASR error 45000030 / HTTP 403; the argument is the resource id")
        case .silence:
            return "\(head). No speech was detected."
        case .other:
            return head
        }
    }

    // MARK: Helpers

    /// "zh-CN" / "zh_Hans" / "en" -> "zh" / "en" (ISO 639-1), nil for empty.
    static func primaryLanguage(_ tag: String?) -> String? {
        guard let t = tag?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        return t.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() }
    }

    static func jsonString(_ object: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
        return String(data: d, encoding: .utf8) ?? "{}"
    }
}
