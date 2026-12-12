// Tests for [FEAT-261104-04]: speech synthesis with a voice the user cloned at
// the vendor and pasted in as an Add Custom Model entry (its id is sent as both
// `model` and `voice`).
//
// Compiles the REAL VoiceInputModels / VoiceProvider / VoiceProvider+Vendors /
// CloudASRProtocols sources against small stubs, with a URLProtocol that records
// each request and answers it, so the providers run end to end without network.
//
//   [1] Regression snapshots: built-in voices send byte-for-byte what they sent
//       before this change. The expected lines were produced by running this
//       same harness on the pre-change code (HEAD 84870e8b2).
//   [2+] The custom-voice branches, with expectations taken from the vendor
//       docs fetched 2026-11-04 (voice_pack/<vendor>/NN_*.txt, cited per case).
//
// Standalone: `swift CustomVoiceIdTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func block(_ s: String, _ name: String) -> String {
    guard let a = s.range(of: "// BEGIN \(name)"), let b = s.range(of: "// END \(name)") else { return "" }
    return String(s[a.lowerBound..<b.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let sources = ["Providers/Voice/VoiceInputModels.swift", "Providers/Voice/VoiceProvider.swift",
               "Providers/Voice/VoiceProvider+Vendors.swift", "Providers/Voice/CloudASRProtocols.swift"]
let vendors = source("Providers/Voice/VoiceProvider+Vendors.swift")
let factory = source("Providers/Voice/VoiceProviderFactory.swift")
let template = source("Providers/Voice/VoiceProviderTemplate.swift")
check("sources found", sources.allSatisfy { !source($0).isEmpty })
check("the CustomVoiceProtocols block exists", !block(vendors, "CustomVoiceProtocols").isEmpty)

// MARK: - Source-level guards

print("[0] source guards")
// iFlytek /v2/tts is a WebSocket the recorder cannot see; its body is pinned
// as source text instead (unchanged from HEAD).
let xunfeiBuiltIn = #"""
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
"""#
check("iFlytek /v2/tts body is unchanged", vendors.contains(xunfeiBuiltIn))
check("iFlytek /v2/tts host and path are unchanged",
      vendors.contains("let host = \"tts-api.xfyun.cn\"\n        let path = \"/v2/tts\""))
check("the clone branch is taken before /v2/tts",
      (vendors.range(of: "CustomVoiceProtocols.xunfeiClone(request.voice)")?.lowerBound ?? vendors.endIndex)
        < (vendors.range(of: "let host = \"tts-api.xfyun.cn\"")?.lowerBound ?? vendors.startIndex))
check("the shared VoiceProvider base is not touched by the feature",
      !source("Providers/Voice/VoiceProvider.swift").contains("FEAT-261104-04"))
check("[FEAT-261105-02] the shared VoiceProvider base is not touched by Fish Audio",
      !source("Providers/Voice/VoiceProvider.swift").contains("FEAT-261105-02") && !source("Providers/Voice/VoiceProvider.swift").contains("fish"))
check("[FEAT-261105-02] factory routes Fish bases to FishAudioVoiceProvider",
      factory.contains("case .fishAudio:") && factory.contains("return FishAudioVoiceProvider(providerId: instance.id,"))
check("factory routes Zhipu bases to ZhipuVoiceProvider",
      factory.contains("case .zhipu:") && factory.contains("return ZhipuVoiceProvider(providerId: instance.id,"))
check("providers never retry on their own (no loop around a vendor call in the new code)",
      !block(vendors, "CustomVoiceProtocols").contains("retry"))

// MARK: - Harness

let stubs = #"""
import Foundation
struct AppLogger { init(category: String) {}; func info(_ s: String) {}; func error(_ s: String) {}; func debug(_ s: String) {}; func warning(_ s: String) {} }
func AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }
enum NetworkSessionFactory {
    static func session(_ n: String, tag: String, make: () -> URLSessionConfiguration) -> URLSession {
        let c = make(); c.protocolClasses = [Recorder.self]; return URLSession(configuration: c)
    }
    static func tag(forProvider: String) -> String { "" }
    static func makeSession(tag: String, config: URLSessionConfiguration) -> URLSession { URLSession(configuration: config) }
    static func plain(tag: String) -> URLSession { .shared }
}
enum VoiceRole { static let tts = "tts"; static let stt = "stt"; static let none = "none"; static let openRouterChatAudioModels: Set<String> = [] }
struct ModelModalitySet { func contains(_ x: Mod) -> Bool { false } }
enum Mod { case audioOutput }
struct Caps { var supportedModalities = ModelModalitySet() }
struct LLMModel {
    var id: String; var displayName: String; var voiceRole: String? = nil; var capabilities = Caps()
    static func inferDedicatedVoiceModality(id: String, displayName: String) -> ModelModalitySet? { nil }
}

/// Records every request; answers with the first reply whose key the URL contains.
final class Recorder: URLProtocol {
    nonisolated(unsafe) static var seen: [(URLRequest, Data)] = []
    nonisolated(unsafe) static var replies: [(String, Int, Data)] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let s = request.httpBodyStream {
            s.open(); var buf = [UInt8](repeating: 0, count: 65536)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; body.append(buf, count: n) }
            s.close()
        }
        Recorder.seen.append((request, body))
        let url = request.url!.absoluteString
        let (_, code, data) = Recorder.replies.first { url.contains($0.0) } ?? ("", 599, Data())
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Method, URL, sorted headers (X-Api-Request-Id masked: it is a fresh UUID), sorted-key JSON body.
func describe(_ r: URLRequest, _ body: Data) -> String {
    let h = (r.allHTTPHeaderFields ?? [:]).sorted { $0.key.lowercased() < $1.key.lowercased() }
        .map { $0.key == "X-Api-Request-Id" ? "X-Api-Request-Id=<uuid>" : "\($0.key)=\($0.value)" }.joined(separator: ";")
    var b = String(decoding: body, as: UTF8.self)
    if let o = try? JSONSerialization.jsonObject(with: body),
       let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) { b = String(decoding: d, as: UTF8.self) }
    return "\(r.httpMethod ?? "-") \(r.url?.absoluteString ?? "-") | \(h) | \(b)"
}
"""#

let main = #"""
import Foundation
var fails = 0
func CHECK(_ l: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print(ok ? "  ✅ \(l)" : "FAIL \(l)\n     \(detail())"); if !ok { fails += 1 }
}
func built(_ p: VoiceProvider, _ r: VoiceOutputRequest) -> String {
    do { let u = try p.buildVoiceOutputRequest(r); return describe(u, u.httpBody ?? Data()) } catch { return "THROWS \(error)" }
}
/// Runs synthesize against canned replies: (requests seen, result or error text).
func sent(_ p: VoiceProvider, _ r: VoiceOutputRequest, _ replies: [(String, Int, Data)]) async -> ([String], String) {
    Recorder.seen = []; Recorder.replies = replies
    let outcome: String
    do { let d = try await p.synthesize(r); outcome = "DATA \(d.map { String(format: "%02x", $0) }.joined())" }
    catch { outcome = "ERROR \(error.localizedDescription)" }
    return (Recorder.seen.map { describe($0.0, $0.1) }, outcome)
}
func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
func sorted(_ o: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self) }
let mp3 = Data([0x49, 0x44, 0x33])

// MARK: [1] regression snapshots (expected = pre-change HEAD output)

print("[1] built-in voices: requests identical to before")
let mm = MiniMaxVoiceProvider(providerId: "m", baseURL: "https://api.minimax.io/anthropic", apiKey: "sk-mm")
let db = DoubaoVoiceProvider(providerId: "d", apiKey: "dk")
let al = AlibabaVoiceProvider(providerId: "a", baseURL: "https://dashscope.aliyuncs.com/compatible-mode", apiKey: "sk-al")
let alw = AlibabaVoiceProvider(providerId: "a", baseURL: "https://ws1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", apiKey: "sk-al")
let el = ElevenLabsVoiceProvider(providerId: "e", baseURL: "https://api.elevenlabs.io", apiKey: "xi-k")
let elv1 = ElevenLabsVoiceProvider(providerId: "e", baseURL: "https://api.elevenlabs.io/v1/", apiKey: "xi-k")

let snapshots: [(String, String, String)] = [
    ("snapshot.minimax.modelAsVoice",
     built(mm, VoiceOutputRequest(input: "你好", model: "speech-2.8-hd", voice: "speech-2.8-hd")),
     #"POST https://api.minimax.io/v1/t2a_v2 | Authorization=Bearer sk-mm;Content-Type=application/json | {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":100,"voice_id":"female-shaonv","vol":100}}"#),
    ("snapshot.minimax.systemVoice",
     built(mm, VoiceOutputRequest(input: "你好", model: "speech-2.8-turbo", voice: "female-shaonv", speed: 1.5)),
     #"POST https://api.minimax.io/v1/t2a_v2 | Authorization=Bearer sk-mm;Content-Type=application/json | {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-turbo","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":150,"voice_id":"female-shaonv","vol":100}}"#),
    ("snapshot.minimax.defaults",
     built(mm, VoiceOutputRequest(input: "hi")),
     #"POST https://api.minimax.io/v1/t2a_v2 | Authorization=Bearer sk-mm;Content-Type=application/json | {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"hi","voice_setting":{"pitch":0,"speed":100,"voice_id":"female-shaonv","vol":100}}"#),
    ("snapshot.doubao.uranus",
     built(db, VoiceOutputRequest(input: "你好", model: "zh_female_cancan_uranus_bigtts", voice: "zh_female_cancan_uranus_bigtts")),
     #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=dk;X-Api-Resource-Id=seed-tts-2.0 | {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_cancan_uranus_bigtts","text":"你好"}}"#),
    ("snapshot.doubao.moon",
     built(db, VoiceOutputRequest(input: "你好", model: "zh_female_shuangkuaisisi_moon_bigtts", voice: "zh_female_shuangkuaisisi_moon_bigtts")),
     #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=dk;X-Api-Resource-Id=seed-tts-1.0 | {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_shuangkuaisisi_moon_bigtts","text":"你好"}}"#),
    ("snapshot.doubao.saturn",
     built(db, VoiceOutputRequest(input: "你好", model: "saturn_zh_female_x", voice: nil, responseFormat: .wav)),
     #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=dk;X-Api-Resource-Id=seed-tts-2.0 | {"req_params":{"audio_params":{"format":"wav","sample_rate":24000},"speaker":"saturn_zh_female_x","text":"你好"}}"#),
    ("snapshot.doubao.seedttsReplaced",
     built(db, VoiceOutputRequest(input: "你好", model: "seed-tts-1.0", voice: "seed-tts-1.0")),
     #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=dk;X-Api-Resource-Id=seed-tts-2.0 | {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_cancan_uranus_bigtts","text":"你好"}}"#),
    ("snapshot.alibaba.cosyvoice",
     built(al, VoiceOutputRequest(input: "你好", model: "cosyvoice-v2", voice: "cosyvoice-v2")),
     #"POST https://dashscope.aliyuncs.com/compatible-mode/v1/audio/speech | Authorization=Bearer sk-al;Content-Type=application/json | {"input":"你好","model":"cosyvoice-v2","response_format":"mp3","voice":"cosyvoice-v2"}"#),
    ("snapshot.alibaba.system",
     built(al, VoiceOutputRequest(input: "你好", model: "cosyvoice-v2", voice: "longxiaochun")),
     #"POST https://dashscope.aliyuncs.com/compatible-mode/v1/audio/speech | Authorization=Bearer sk-al;Content-Type=application/json | {"input":"你好","model":"cosyvoice-v2","response_format":"mp3","voice":"longxiaochun"}"#),
    ("snapshot.alibaba.workspace",
     built(alw, VoiceOutputRequest(input: "你好", model: "cosyvoice-v2", voice: "cosyvoice-v2")),
     #"POST https://ws1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/audio/speech | Authorization=Bearer sk-al;Content-Type=application/json | {"input":"你好","model":"cosyvoice-v2","response_format":"mp3","voice":"cosyvoice-v2"}"#),
    ("snapshot.elevenlabs.rachel",
     await sent(el, VoiceOutputRequest(input: "Hello", model: "21m00Tcm4TlvDq8ikWAM", voice: "21m00Tcm4TlvDq8ikWAM"), [("elevenlabs", 200, mp3)]).0.first ?? "-",
     #"POST https://api.elevenlabs.io/v1/text-to-speech/21m00Tcm4TlvDq8ikWAM | Accept=audio/mpeg;Content-Length=111;Content-Type=application/json;xi-api-key=xi-k | {"model_id":"eleven_multilingual_v2","text":"Hello","voice_settings":{"similarity_boost":0.75,"stability":0.5}}"#),
    ("snapshot.elevenlabs.v1base",
     await sent(elv1, VoiceOutputRequest(input: "Hello", model: nil, voice: nil), [("elevenlabs", 200, mp3)]).0.first ?? "-",
     #"POST https://api.elevenlabs.io/v1/text-to-speech/21m00Tcm4TlvDq8ikWAM | Accept=audio/mpeg;Content-Length=111;Content-Type=application/json;xi-api-key=xi-k | {"model_id":"eleven_multilingual_v2","text":"Hello","voice_settings":{"similarity_boost":0.75,"stability":0.5}}"#),
]
for (name, got, want) in snapshots { CHECK(name, got == want, "got  \(got)\n     want \(want)") }

// [FIX-261104-30] Doubao recognition (flash): the request a stored key sends
// is unchanged (headers as before: X-Api-Key from applyVoiceAuth), and an
// "APP ID;Access Token" key sends the old console's pair instead.
func builtASR(_ p: VoiceProvider, _ r: VoiceInputRequest) -> String {
    do { let u = try p.buildVoiceInputRequest(r); return describe(u, u.httpBody ?? Data()) } catch { return "THROWS \(error)" }
}
let asrWav = Data("RIFFfakewav".utf8)
let asrBody = #"{"audio":{"data":"UklGRmZha2V3YXY="},"request":{"enable_itn":true,"enable_punc":true,"model_name":"bigmodel"},"user":{"uid":"minis_user"}}"#
let asrSnapshots: [(String, String, String)] = [
    ("snapshot.doubao.asrDefault",
     builtASR(db, VoiceInputRequest(audioData: asrWav, model: "bigmodel")),
     "POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash | Content-Type=application/json;X-Api-Key=dk;X-Api-Request-Id=<uuid>;X-Api-Resource-Id=volc.bigasr.auc_turbo;X-Api-Sequence=-1 | " + asrBody),
    ("snapshot.doubao.asrResourceAsModel",
     builtASR(db, VoiceInputRequest(audioData: asrWav, model: "volc.seedasr.sauc.duration")),
     "POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash | Content-Type=application/json;X-Api-Key=dk;X-Api-Request-Id=<uuid>;X-Api-Resource-Id=volc.seedasr.sauc.duration;X-Api-Sequence=-1 | " + asrBody),
    ("doubao.asrOldConsolePair",
     builtASR(DoubaoVoiceProvider(providerId: "d", apiKey: "app1;token1"), VoiceInputRequest(audioData: asrWav, model: "bigmodel")),
     "POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash | Content-Type=application/json;X-Api-Access-Key=token1;X-Api-App-Key=app1;X-Api-Request-Id=<uuid>;X-Api-Resource-Id=volc.bigasr.auc_turbo;X-Api-Sequence=-1 | " + asrBody),
    ("doubao.ttsOldConsoleKeyUntouched",
     built(DoubaoVoiceProvider(providerId: "d", apiKey: "app1;token1"), VoiceOutputRequest(input: "你好", model: "zh_female_cancan_uranus_bigtts", voice: "zh_female_cancan_uranus_bigtts")),
     #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=app1;token1;X-Api-Resource-Id=seed-tts-2.0 | {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_cancan_uranus_bigtts","text":"你好"}}"#),
]
for (name, got, want) in asrSnapshots { CHECK(name, got == want, "got  \(got)\n     want \(want)") }

// Built-in voices also keep their response handling.
let builtInAlibaba = await sent(al, VoiceOutputRequest(input: "你好", model: "cosyvoice-v2", voice: "longxiaochun"), [("compatible-mode", 200, mp3)])
CHECK("snapshot.alibaba: a system voice still uses compatible mode only",
      builtInAlibaba.0.count == 1 && builtInAlibaba.0[0].contains("/compatible-mode/v1/audio/speech") && builtInAlibaba.1 == "DATA 494433")
let mmOK = await sent(mm, VoiceOutputRequest(input: "hi", model: "speech-2.8-hd", voice: "speech-2.8-hd"),
                      [("t2a_v2", 200, json(["data": ["audio": "494433", "status": 2], "base_resp": ["status_code": 0, "status_msg": "success"]]))])
CHECK("snapshot.minimax: hex data.audio still decodes (01_t2a_http_en.txt)", mmOK.1 == "DATA 494433")

// MARK: [2] ElevenLabs (voice_pack/elevenlabs/01_tts_convert.txt, 08_errors.txt)

print("[2] ElevenLabs")
let elCustom = await sent(el, VoiceOutputRequest(input: "Hello", model: "JBFqnCBsd6RMkjVDRZzb", voice: "JBFqnCBsd6RMkjVDRZzb"), [("elevenlabs", 200, mp3)])
CHECK("a pasted voice_id goes in the path, xi-api-key, text + model_id",
      elCustom.0.first == #"POST https://api.elevenlabs.io/v1/text-to-speech/JBFqnCBsd6RMkjVDRZzb | Accept=audio/mpeg;Content-Length=111;Content-Type=application/json;xi-api-key=xi-k | {"model_id":"eleven_multilingual_v2","text":"Hello","voice_settings":{"similarity_boost":0.75,"stability":0.5}}"#,
      elCustom.0.first ?? "-")
CHECK("the answer is the audio itself", elCustom.1 == "DATA 494433")
func elError(_ status: Int, _ code: String) -> Data {
    json(["detail": ["type": "x", "code": code, "message": "m", "request_id": "r"]])
}
let el404 = await sent(el, VoiceOutputRequest(input: "x", model: "nope"), [("elevenlabs", 404, elError(404, "voice_not_found"))])
CHECK("404 voice_not_found names the code and the fix", el404.1.contains("ElevenLabs voice error 404 voice_not_found") && el404.1.contains("Voices on elevenlabs.io"), el404.1)
let el400 = await sent(el, VoiceOutputRequest(input: "x", model: "nope"), [("elevenlabs", 400, elError(400, "invalid_voice_id"))])
CHECK("400 invalid_voice_id is the same message", el400.1.contains("400 invalid_voice_id") && el400.1.contains("does not exist"), el400.1)
let el403 = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 403, elError(403, "subscription_required"))])
CHECK("403 subscription_required is not reported as a bad key", el403.1.contains("403 subscription_required") && el403.1.contains("paid"), el403.1)
let el403b = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 403, elError(403, "voice_access_denied"))])
CHECK("403 voice_access_denied", el403b.1.contains("voice_access_denied") && el403b.1.contains("not allowed to use this voice"), el403b.1)
let el403c = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 403, elError(403, "model_access_denied"))])
CHECK("403 model_access_denied", el403c.1.contains("model_access_denied") && el403c.1.contains("this model"), el403c.1)
let el402 = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 402, elError(402, "insufficient_credits"))])
CHECK("402 insufficient_credits", el402.1.contains("402 insufficient_credits") && el402.1.contains("credits"), el402.1)
let el429 = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 429, elError(429, "concurrent_limit_exceeded"))])
CHECK("429 concurrent_limit_exceeded", el429.1.contains("429 concurrent_limit_exceeded") && el429.1.contains("Too many requests"), el429.1)
let el401 = await sent(el, VoiceOutputRequest(input: "x", model: "v"), [("elevenlabs", 401, elError(401, "invalid_api_key"))])
CHECK("401 invalid_api_key keeps the existing 'check the API key'", el401.1.contains("check the API key"), el401.1)
CHECK("an unrelated error keeps the generic handling", CustomVoiceProtocols.elevenLabsFailure(status: 400, body: elError(400, "text_too_long")) == nil)

// MARK: [3] MiniMax (voice_pack/minimax/01_t2a_http_en.txt, 02_voice_clone_en.txt, 05_errorcodes_en.txt)

print("[3] MiniMax")
CHECK("a custom voice_id is not mistaken for 'no voice selected'",
      built(mm, VoiceOutputRequest(input: "你好", model: "MiniMax001", voice: "MiniMax001"))
        == #"POST https://api.minimax.io/v1/t2a_v2 | Authorization=Bearer sk-mm;Content-Type=application/json | {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":100,"voice_id":"MiniMax001","vol":100}}"#,
      built(mm, VoiceOutputRequest(input: "你好", model: "MiniMax001", voice: "MiniMax001")))
CHECK("a voice-design id (ttv-voice-…) goes in voice_id too",
      built(mm, VoiceOutputRequest(input: "x", model: "ttv-voice-2025060717322425-xxxxxxxx", voice: "ttv-voice-2025060717322425-xxxxxxxx")).contains(#""voice_id":"ttv-voice-2025060717322425-xxxxxxxx""#))
for model in ["speech-2.8-hd", "speech-2.8-turbo", "speech-2.6-hd", "speech-2.6-turbo", "speech-02-hd", "speech-02-turbo", "speech-01-hd", "speech-01-turbo"] {
    CHECK("\(model) is a model id", CustomVoiceProtocols.miniMaxIsModelId(model))
}
CHECK("voice_id rule: the doc example MiniMax001 is valid", CustomVoiceProtocols.miniMaxVoiceIdLooksValid("MiniMax001"))
CHECK("voice_id rule: too short / digit first / trailing - or _ / bad char flagged",
      !CustomVoiceProtocols.miniMaxVoiceIdLooksValid("Mini001") && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid("1MiniMax01")
      && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid("MiniMax001-") && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid("MiniMax001_")
      && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid("Mini Max001") && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid(String(repeating: "a", count: 257)))
CHECK("voice_id rule: 8 and 256 characters are the bounds",
      CustomVoiceProtocols.miniMaxVoiceIdLooksValid("Abcdef12") && CustomVoiceProtocols.miniMaxVoiceIdLooksValid("A" + String(repeating: "b", count: 255)))
func mmFail(_ code: Int, _ msg: String) async -> String {
    await sent(mm, VoiceOutputRequest(input: "x", model: "MiniMax001", voice: "MiniMax001"),
               [("t2a_v2", 200, json(["data": NSNull(), "base_resp": ["status_code": code, "status_msg": msg]]))]).1
}
let m2054 = await mmFail(2054, "voice id not exist")
CHECK("2054 voice id not exist", m2054.contains("MiniMax voice error 2054") && m2054.contains("does not exist"), m2054)
let m2042 = await mmFail(2042, "You don't have access to this voice_id")
CHECK("2042 not the creator", m2042.contains("2042") && m2042.contains("Only the account that created"), m2042)
let m2043 = await mmFail(2043, "The model does not support this voice_id")
CHECK("2043 model does not support the voice", m2043.contains("2043") && m2043.contains("does not support this voice ID"), m2043)
let m2038 = await mmFail(2038, "x")
CHECK("2038 real-name verification", m2038.contains("2038") && m2038.contains("real-name"), m2038)
for code in [1004, 2049] { let m = await mmFail(code, "x"); CHECK("\(code) bad key", m.contains("\(code)") && m.contains("API key is invalid"), m) }
for code in [1008, 2053] { let m = await mmFail(code, "x"); CHECK("\(code) balance", m.contains("\(code)") && m.contains("balance"), m) }
let m1002 = await mmFail(1002, "rate limit")
CHECK("other codes keep MiniMax's own message", m1002.contains("1002") && m1002.contains("rate limit"), m1002)

// MARK: [4] Doubao (voice_pack/doubao/09_…http.txt, 05_…v3.txt, FINDINGS_live_tests.md)

print("[4] Doubao")
for speaker in ["S_abcdefgh1", "icl_abcdefgh1"] {
    CHECK("cloned \(speaker): seed-icl-2.0 + X-Api-Request-Id, speaker in req_params, same endpoint",
          built(db, VoiceOutputRequest(input: "你好", model: speaker, voice: speaker))
            == #"POST https://openspeech.bytedance.com/api/v3/tts/unidirectional | Connection=keep-alive;Content-Type=application/json;X-Api-Key=dk;X-Api-Request-Id=<uuid>;X-Api-Resource-Id=seed-icl-2.0 | {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":""# + speaker + #"","text":"你好"}}"#,
          built(db, VoiceOutputRequest(input: "你好", model: speaker, voice: speaker)))
}
CHECK("only S_ / icl_ count (DiT_, saturn_, lowercase s_ do not)",
      !CustomVoiceProtocols.doubaoIsClonedSpeaker("DiT_x") && !CustomVoiceProtocols.doubaoIsClonedSpeaker("saturn_x")
      && !CustomVoiceProtocols.doubaoIsClonedSpeaker("s_abc") && !CustomVoiceProtocols.doubaoIsClonedSpeaker("zh_female_cancan_uranus_bigtts"))
func dbBody(_ frames: [[String: Any]]) -> Data {
    Data(frames.map { String(decoding: json($0), as: UTF8.self) }.joined(separator: "\n").utf8)
}
let dbOK = await sent(db, VoiceOutputRequest(input: "x", model: "S_abcdefgh1"),
                      [("unidirectional", 200, dbBody([["code": 0, "message": "", "data": mp3.base64EncodedString()],
                                                       ["code": 20000000, "message": "ok", "data": NSNull(), "usage": ["text_words": 1]]]))])
CHECK("audio frames are joined and the closing 20000000 frame is not an error", dbOK.1 == "DATA 494433", dbOK.1)
let db55 = await sent(db, VoiceOutputRequest(input: "x", model: "S_notexist12345"),
                      [("unidirectional", 200, dbBody([["code": 55000000, "message": "resource ID is mismatched with speaker related resource"]]))])
CHECK("HTTP 200 + 55000000 mismatch (live probe) → code and reason", db55.1.contains("Doubao voice error 55000000") && db55.1.contains("does not match its resource"), db55.1)
let db45 = await sent(db, VoiceOutputRequest(input: "x", model: "S_x1234567"),
                      [("unidirectional", 200, dbBody([["code": 45000000, "message": "speaker permission denied: get resource id: access denied"]]))])
CHECK("45000000 speaker permission denied", db45.1.contains("45000000") && db45.1.contains("not allowed to use this voice"), db45.1)
let db45q = await sent(db, VoiceOutputRequest(input: "x", model: "S_x1234567"),
                       [("unidirectional", 200, dbBody([["code": 45000000, "message": "quota exceeded for types: concurrency"]]))])
CHECK("45000000 concurrency quota", db45q.1.contains("45000000") && db45q.1.contains("Too many requests"), db45q.1)
let db40 = await sent(db, VoiceOutputRequest(input: "x", model: "zh_female_cancan_uranus_bigtts"),
                      [("unidirectional", 200, dbBody([["code": 40402003, "message": "TTSExceededTextLimit:exceed max limit"]]))])
CHECK("40402003 text too long (built-in voices get the code too)", db40.1.contains("40402003") && db40.1.contains("too long"), db40.1)
let dbMid = await sent(db, VoiceOutputRequest(input: "x", model: "S_x1234567"),
                       [("unidirectional", 200, dbBody([["code": 0, "data": mp3.base64EncodedString()], ["code": 55000000, "message": "boom"]]))])
CHECK("a failure frame after audio is still reported, not half an answer", dbMid.1.contains("55000000") && dbMid.1.contains("boom"), dbMid.1)

// MARK: [5] Alibaba Bailian (voice_pack/alibaba/02_voice-clone-design-http-api.txt, 19_cosyvoice-tts-http-api.txt)

print("[5] Alibaba Bailian")
CHECK("doc example qwen-audio-3.0-tts-flash-myvoice-xxxxxx → qwen-audio-3.0-tts-flash",
      CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: "qwen-audio-3.0-tts-flash-myvoice-xxxxxx") == "qwen-audio-3.0-tts-flash")
CHECK("cosyvoice-v3.5-plus is not read as cosyvoice-v3-…",
      CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: "cosyvoice-v3.5-plus-abc-123") == "cosyvoice-v3.5-plus"
      && CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: "cosyvoice-v3-plus-abc-123") == "cosyvoice-v3-plus")
CHECK("cosyvoice-v2 clones", CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: "cosyvoice-v2-myvoice-0f3a") == "cosyvoice-v2")
CHECK("not clones: system voices, bare model ids, an 11-char prefix, a non-alnum prefix, no unique part, realtime models",
      [ "longxiaochun", "cosyvoice-v2", "cosyvoice-v3-plus", "cosyvoice-v2-abcdefghijk-1", "cosyvoice-v2-my_voice-1",
        "cosyvoice-v2-myvoice-", "cosyvoice-v2-myvoice", "qwen-audio-3.1-realtime-plus-myvoice-1", "qwen3-tts-flash-myvoice-1" ]
        .allSatisfy { CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: $0) == nil })
let cloneId = "cosyvoice-v3-plus-myvoice-abc123"
let alClone = await sent(alw, VoiceOutputRequest(input: "我家的后面有一个很大的花园。", model: cloneId, voice: cloneId), [
    ("SpeechSynthesizer", 200, json(["request_id": "r", "output": ["finish_reason": "stop",
        "audio": ["data": "", "url": "http://dashscope-result-bj.oss-cn-beijing.aliyuncs.com/pre/x.mp3?sig", "id": "audio_r", "expires_at": 1772697707]],
        "usage": ["characters": 15]])),
    ("dashscope-result-bj", 200, mp3),
])
CHECK("a cloned voice goes to the native SpeechSynthesizer on the workspace host with its target model",
      alClone.0.first == #"POST https://ws1.cn-beijing.maas.aliyuncs.com/api/v1/services/audio/tts/SpeechSynthesizer | Authorization=Bearer sk-al;Content-Length=149;Content-Type=application/json | {"input":{"format":"mp3","text":"我家的后面有一个很大的花园。","voice":"cosyvoice-v3-plus-myvoice-abc123"},"model":"cosyvoice-v3-plus"}"#,
      alClone.0.first ?? "-")
CHECK("then downloads output.audio.url without the key", alClone.0.count == 2
      && alClone.0[1].hasPrefix("GET http://dashscope-result-bj.oss-cn-beijing.aliyuncs.com/pre/x.mp3?sig")
      && !alClone.0[1].contains("Authorization"), alClone.0.last ?? "-")
CHECK("and returns those bytes", alClone.1 == "DATA 494433", alClone.1)
let alDash = await sent(al, VoiceOutputRequest(input: "x", model: cloneId, voice: cloneId), [("SpeechSynthesizer", 200, json(["output": ["audio": ["url": "https://o/a.mp3"]]])), ("https://o/", 200, mp3)])
CHECK("[DOC-UNSPECIFIED] a dashscope.aliyuncs.com base keeps its host", alDash.0.first?.hasPrefix("POST https://dashscope.aliyuncs.com/api/v1/services/audio/tts/SpeechSynthesizer") == true, alDash.0.first ?? "-")
CHECK("the compatible-mode endpoint is never used for a cloned voice", !alDash.0.contains { $0.contains("compatible-mode") })
let alFail = await sent(alw, VoiceOutputRequest(input: "x", model: cloneId, voice: cloneId),
                        [("SpeechSynthesizer", 400, json(["request_id": "r", "code": "InvalidParameter", "message": "voice not found"]))])
CHECK("a failure shows the HTTP status, code and message, and does not download", alFail.1.contains("Alibaba Bailian voice error 400 InvalidParameter: voice not found") && alFail.0.count == 1, alFail.1)
CHECK("format: mp3 default, wav / opus kept", CustomVoiceProtocols.alibabaFormat("mp3") == "mp3" && CustomVoiceProtocols.alibabaFormat("aac") == "mp3"
      && CustomVoiceProtocols.alibabaFormat("wav") == "wav" && CustomVoiceProtocols.alibabaFormat("opus") == "opus")

// MARK: [6] Zhipu (voice_pack/zhipu/02_文本转语音API.txt, 01_GLM-TTS指南.txt)

print("[6] Zhipu")
let zp = ZhipuVoiceProvider(providerId: "z", baseURL: "https://open.bigmodel.cn/api/paas/v4", apiKey: "zk")
CHECK("the doc example: glm-tts + tongtong + wav on /api/paas/v4/audio/speech",
      built(zp, VoiceOutputRequest(input: "你好，今天天气怎么样.", model: "glm-tts", voice: "glm-tts"))
        == #"POST https://open.bigmodel.cn/api/paas/v4/audio/speech | Authorization=Bearer zk;Content-Type=application/json | {"input":"你好，今天天气怎么样.","model":"glm-tts","response_format":"wav","voice":"tongtong"}"#,
      built(zp, VoiceOutputRequest(input: "你好，今天天气怎么样.", model: "glm-tts", voice: "glm-tts")))
CHECK("a cloned voice entry is sent verbatim as voice, model stays glm-tts",
      built(zp, VoiceOutputRequest(input: "x", model: "voice_clone_20240315_143052_001", voice: "voice_clone_20240315_143052_001"))
        .hasSuffix(#"{"input":"x","model":"glm-tts","response_format":"wav","voice":"voice_clone_20240315_143052_001"}"#))
CHECK("a system voice entry (chuichui) too", built(zp, VoiceOutputRequest(input: "x", model: "chuichui", voice: "chuichui")).contains(#""voice":"chuichui""#))
for base in ["https://open.bigmodel.cn", "https://open.bigmodel.cn/", "https://open.bigmodel.cn/api/paas/v4/", "https://open.bigmodel.cn/api/coding/paas/v4"] {
    CHECK("base \(base) → the speech endpoint", CustomVoiceProtocols.zhipuSpeechURL(base: base) == "https://open.bigmodel.cn/api/paas/v4/audio/speech")
}
CHECK("speed is passed only when set", built(zp, VoiceOutputRequest(input: "x", model: "glm-tts", speed: 1.5)).contains(#""speed":1.5"#)
      && !built(zp, VoiceOutputRequest(input: "x", model: "glm-tts")).contains("speed"))
let zpOK = await sent(zp, VoiceOutputRequest(input: "x", model: "tongtong"), [("audio/speech", 200, mp3)])
CHECK("a 200 answer is the audio itself", zpOK.1 == "DATA 494433")
let zp1214 = await sent(zp, VoiceOutputRequest(input: "x", model: "voice_clone_x"), [("audio/speech", 400, json(["error": ["code": "1214", "message": "音色id不存在"]]))])
CHECK("1214 音色id不存在 → code and reason", zp1214.1.contains("Zhipu voice error 1214") && zp1214.1.contains("does not exist"), zp1214.1)
let zp401 = await sent(zp, VoiceOutputRequest(input: "x", model: "tongtong"), [("audio/speech", 401, json(["error": ["code": "1000", "message": "身份验证失败"]]))])
CHECK("other codes keep Zhipu's message", zp401.1.contains("1000") && zp401.1.contains("身份验证失败"), zp401.1)

// MARK: [7] iFlytek voice cloning (voice_pack/xunfei/01_, 05_, demo_*/tts.py)

print("[7] iFlytek")
CHECK("x5_clone:<res_id> = standard edition", CustomVoiceProtocols.xunfeiClone("x5_clone:abc123")?.vcn == "x5_clone"
      && CustomVoiceProtocols.xunfeiClone("x5_clone:abc123")?.resId == "abc123")
CHECK("x6_clone:<res_id> = multi-style edition", CustomVoiceProtocols.xunfeiClone("x6_clone: res-9 ")?.vcn == "x6_clone"
      && CustomVoiceProtocols.xunfeiClone("x6_clone: res-9 ")?.resId == "res-9")
CHECK("ids without the prefix stay on /v2/tts", [nil, "xiaoyan", "x5_clone", "x5_clone:", "X5_CLONE:abc", "x7_clone:abc", "abc:x5_clone"]
      .allSatisfy { CustomVoiceProtocols.xunfeiClone($0) == nil })
CHECK("res_id longer than the documented 1024 is refused", CustomVoiceProtocols.xunfeiClone("x5_clone:" + String(repeating: "a", count: 1025)) == nil)

// 05_general_url_authentication.txt 1.2.2: the documented intermediate values.
CHECK("signature origin, as the doc's example",
      CustomVoiceProtocols.xunfeiSignatureOrigin(host: "spark-api.xf-yun.com", date: "Fri, 05 May 2023 10:43:39 GMT", path: "/v1.1/chat")
        == "host: spark-api.xf-yun.com\ndate: Fri, 05 May 2023 10:43:39 GMT\nGET /v1.1/chat HTTP/1.1")
CHECK("authorization, as the doc's example",
      CustomVoiceProtocols.xunfeiAuthorization(apiKey: "addd2272b6d8b7c8abdd79531420ca3b", signature: "z5gHdu3pxVV4ADMyk467wOWDQ9q6BQzR3nfMTjc/DaQ=")
        == "YXBpX2tleT0iYWRkZDIyNzJiNmQ4YjdjOGFiZGQ3OTUzMTQyMGNhM2IiLCBhbGdvcml0aG09ImhtYWMtc2hhMjU2IiwgaGVhZGVycz0iaG9zdCBkYXRlIHJlcXVlc3QtbGluZSIsIHNpZ25hdHVyZT0iejVnSGR1M3B4VlY0QURNeWs0Njd3T1dEUTlxNkJRelIzbmZNVGpjL0RhUT0i")
// HMAC-SHA256 reference value computed with Python's hmac (key "secret").
CHECK("signature = base64(HMAC-SHA256(secret, origin))",
      CustomVoiceProtocols.xunfeiSignature(origin: "host: a\ndate: b\nGET /c HTTP/1.1", apiSecret: "secret") == "HMACREF")
let fixed = Date(timeIntervalSince1970: 1683283419)   // Fri, 05 May 2023 10:43:39 GMT
CHECK("RFC1123 GMT date", CustomVoiceProtocols.xunfeiDate(fixed) == "Fri, 05 May 2023 10:43:39 GMT")
let cloneURL = CustomVoiceProtocols.xunfeiCloneURL(apiKey: "k", apiSecret: "s", date: fixed)
CHECK("wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone, request-line on that path, values form-encoded",
      cloneURL.hasPrefix("wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone?authorization=")
      && cloneURL.contains("&date=Fri%2C%2005%20May%202023%2010%3A43%3A39%20GMT&host=cn-huabei-1.xf-yun.com")
      && !cloneURL.contains("+") && !cloneURL.contains("/v2/tts"), cloneURL)
let expectedAuth = CustomVoiceProtocols.xunfeiAuthorization(apiKey: "k", signature: CustomVoiceProtocols.xunfeiSignature(
    origin: "host: cn-huabei-1.xf-yun.com\ndate: Fri, 05 May 2023 10:43:39 GMT\nGET /v1/private/voice_clone HTTP/1.1", apiSecret: "s"))
CHECK("the URL carries that authorization",
      cloneURL.contains("authorization=" + (expectedAuth.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? "")))

// The frame the standard demo (tts.py) sends, for text "你好".
let demoFrame = #"{"header":{"app_id":"APPID","res_id":"RES","status":2},"parameter":{"tts":{"audio":{"bit_depth":16,"channels":1,"encoding":"lame","frame_size":0,"sample_rate":16000},"bgs":0,"pitch":50,"pybuf":{"compress":"raw","encoding":"utf8","format":"plain"},"pybuffer":1,"rdn":0,"reg":0,"rhy":0,"speed":50,"vcn":"x5_clone","volume":50}},"payload":{"text":{"compress":"raw","encoding":"utf8","format":"plain","seq":0,"status":2,"text":"5L2g5aW9"}}}"#
CHECK("request frame = the demo's header / parameter.tts / payload.text",
      sorted(CustomVoiceProtocols.xunfeiCloneFrame(appId: "APPID", resId: "RES", vcn: "x5_clone", text: "你好")) == demoFrame,
      sorted(CustomVoiceProtocols.xunfeiCloneFrame(appId: "APPID", resId: "RES", vcn: "x5_clone", text: "你好")))
CHECK("the multi-style edition differs only in vcn",
      sorted(CustomVoiceProtocols.xunfeiCloneFrame(appId: "APPID", resId: "RES", vcn: "x6_clone", text: "你好")) == demoFrame.replacingOccurrences(of: "x5_clone", with: "x6_clone"))
func frame(_ code: Int, _ status: Int, _ audio: String, message: String = "success") -> String {
    String(decoding: json(["header": ["code": code, "message": message, "sid": "ase0", "status": status],
                           "payload": ["audio": ["encoding": "lame", "sample_rate": 24000, "status": status, "seq": 0, "audio": audio]]]), as: UTF8.self)
}
CHECK("a middle frame is audio, not last", CustomVoiceProtocols.xunfeiCloneAccept(frame(0, 1, mp3.base64EncodedString())) == .audio(mp3, last: false))
CHECK("payload.audio.status 2 ends it", CustomVoiceProtocols.xunfeiCloneAccept(frame(0, 2, "")) == .audio(Data(), last: true))
let e26004 = CustomVoiceProtocols.xunfeiCloneAccept(frame(26004, 2, "", message: "invalid res_id, query res_id error, No data found in response"))
if case .failure(let m) = e26004 { CHECK("26004 res_id invalid → code and reason", m.contains("iFlytek voice error 26004") && m.contains("res_id is invalid"), m) }
else { CHECK("26004 is a failure", false) }
for (code, needle) in [(10010, "licence"), (11200, "not enabled"), (11201, "daily limit"), (10313, "do not match"), (10114, "timed out"), (26005, "timed out"), (26006, "timed out")] {
    CHECK("\(code) → \(needle)", CustomVoiceProtocols.xunfeiFailure(code: code, message: "x").contains("\(code)")
          && CustomVoiceProtocols.xunfeiFailure(code: code, message: "x").contains(needle))
}
CHECK("other codes keep iFlytek's message", CustomVoiceProtocols.xunfeiFailure(code: 10163, message: "param validate error").contains("param validate error"))
CHECK("handshake 401 / 403", CustomVoiceProtocols.xunfeiHandshakeFailure(status: 401)?.contains("API Secret") == true
      && CustomVoiceProtocols.xunfeiHandshakeFailure(status: 403)?.contains("clock") == true
      && CustomVoiceProtocols.xunfeiHandshakeFailure(status: 101) == nil)

// MARK: [8] Fish Audio (voice_pack/fishaudio/25_compat_openai.txt, compat_capabilities.txt, 29_errors.txt)  [FEAT-261105-02]

print("[8] Fish Audio")
let fa = FishAudioVoiceProvider(providerId: "f", baseURL: "https://api.fish.audio/compat/v1", apiKey: "fk")
let fishSpeech = "POST https://api.fish.audio/compat/v1/audio/speech | Authorization=Bearer fk;Content-Type=application/json | "
let fishVoiceId = "9a9cf47702da476aa4629e2506d4a857"   // the docs' example voice id
CHECK("snapshot.fish.freeModel: the doc's curl body; a model entry sends voice \"\" (model default), not the model name",
      built(fa, VoiceOutputRequest(input: "Hello from Fish Audio!", model: "fish-audio/s2.1-pro-free", voice: "fish-audio/s2.1-pro-free"))
        == fishSpeech + #"{"input":"Hello from Fish Audio!","model":"fish-audio\/s2.1-pro-free","response_format":"mp3","voice":""}"#,
      built(fa, VoiceOutputRequest(input: "Hello from Fish Audio!", model: "fish-audio/s2.1-pro-free", voice: "fish-audio/s2.1-pro-free")))
CHECK("snapshot.fish.proModel: the paid model is kept, speed passed",
      built(fa, VoiceOutputRequest(input: "x", model: "fish-audio/s2.1-pro", voice: "fish-audio/s2.1-pro", speed: 1.5))
        == fishSpeech + #"{"input":"x","model":"fish-audio\/s2.1-pro","response_format":"mp3","speed":1.5,"voice":""}"#)
CHECK("snapshot.fish.customVoice: a pasted voice id → default free model, voice verbatim",
      built(fa, VoiceOutputRequest(input: "x", model: fishVoiceId, voice: fishVoiceId))
        == fishSpeech + #"{"input":"x","model":"fish-audio\/s2.1-pro-free","response_format":"mp3","voice":"9a9cf47702da476aa4629e2506d4a857"}"#)
for alias in ["tts-1", "tts-1-hd", "gpt-4o-mini-tts", "TTS-1"] {
    CHECK("snapshot.fish.alias.\(alias): an OpenAI alias is a model name, never a voice",
          built(fa, VoiceOutputRequest(input: "x", model: alias, voice: alias))
            == fishSpeech + #"{"input":"x","model":""# + alias + #"","response_format":"mp3","voice":""}"#)
}
CHECK("snapshot.fish.defaults: no model / voice → free model, voice \"\"",
      built(fa, VoiceOutputRequest(input: "x")) == fishSpeech + #"{"input":"x","model":"fish-audio\/s2.1-pro-free","response_format":"mp3","voice":""}"#)
CHECK("a model entry with a separately picked voice id keeps that voice",
      built(fa, VoiceOutputRequest(input: "x", model: "fish-audio/s2.1-pro", voice: fishVoiceId)).contains(#""model":"fish-audio\/s2.1-pro","response_format":"mp3","voice":"9a9cf47702da476aa4629e2506d4a857""#))
CHECK("voice \"\" is in the body, not dropped as an absent field",
      built(fa, VoiceOutputRequest(input: "x", model: "fish-audio/s2.1-pro-free")).contains("\"voice\":\"\""))
CHECK("aac (refused by Fish) becomes mp3; wav / opus kept",
      built(fa, VoiceOutputRequest(input: "x", responseFormat: .aac)).contains(#""response_format":"mp3""#)
      && built(fa, VoiceOutputRequest(input: "x", responseFormat: .wav)).contains(#""response_format":"wav""#)
      && built(fa, VoiceOutputRequest(input: "x", responseFormat: .opus)).contains(#""response_format":"opus""#))
CHECK("no instructions / stream_format is sent",
      !built(fa, VoiceOutputRequest(input: "x")).contains("instructions") && !built(fa, VoiceOutputRequest(input: "x")).contains("stream_format"))
for (base, url) in [("https://api.fish.audio/compat/v1", "https://api.fish.audio/compat/v1/audio/speech"),
                    ("https://api.fish.audio/compat/v1/", "https://api.fish.audio/compat/v1/audio/speech"),
                    ("https://api.fish.audio/compat/api/v1", "https://api.fish.audio/compat/api/v1/audio/speech"),
                    ("https://api.fish.audio/compat/openai/v1", "https://api.fish.audio/compat/openai/v1/audio/speech"),
                    ("https://api.fish.audio/compat", "https://api.fish.audio/compat/v1/audio/speech"),
                    ("https://api.fish.audio", "https://api.fish.audio/compat/v1/audio/speech"),
                    ("https://api.fish.audio/v1", "https://api.fish.audio/compat/v1/audio/speech")] {
    let p = FishAudioVoiceProvider(providerId: "f", baseURL: base, apiKey: "fk")
    let got = (try? p.buildVoiceOutputRequest(VoiceOutputRequest(input: "x")))?.url?.absoluteString ?? "-"
    CHECK("base \(base) → \(url) (no /v1/v1)", got == url, got)
}

// ASR: multipart model / file / response_format on /audio/transcriptions.
let wav = Data([0x52, 0x49, 0x46, 0x46])
func asrBody(_ r: VoiceInputRequest) -> (String, String) {
    guard let u = try? fa.buildVoiceInputRequest(r) else { return ("THROWS", "") }
    return (u.url?.absoluteString ?? "-", String(decoding: u.httpBody ?? Data(), as: UTF8.self))
}
let asrDefault = asrBody(VoiceInputRequest(audioData: wav))
CHECK("snapshot.fish.asr: POST /compat/v1/audio/transcriptions", asrDefault.0 == "https://api.fish.audio/compat/v1/audio/transcriptions", asrDefault.0)
CHECK("snapshot.fish.asr: model defaults to fish-audio/transcribe-1",
      asrDefault.1.contains("name=\"model\"\r\n\r\nfish-audio/transcribe-1\r\n"))
CHECK("snapshot.fish.asr: file part and response_format=json",
      asrDefault.1.contains("name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFF")
      && asrDefault.1.contains("name=\"response_format\"\r\n\r\njson\r\n"))
CHECK("snapshot.fish.asr: the selected entry is the model; never transcribe-1-pro by default",
      asrBody(VoiceInputRequest(audioData: wav, model: "fish-audio/transcribe-1")).1.contains("fish-audio/transcribe-1\r\n")
      && !asrDefault.1.contains("transcribe-1-pro"))
let asrAuth = (try? fa.buildVoiceInputRequest(VoiceInputRequest(audioData: wav)))?.value(forHTTPHeaderField: "Authorization")
CHECK("ASR uses Bearer auth", asrAuth == "Bearer fk")
func heard(_ replies: [(String, Int, Data)]) async -> String {
    Recorder.seen = []; Recorder.replies = replies
    do { return "TEXT " + (try await fa.transcribe(VoiceInputRequest(audioData: wav))).text }
    catch { return "ERROR \(error.localizedDescription)" }
}
let heardOK = await heard([("audio/transcriptions", 200, json(["text": "hello", "language": ""]))])
CHECK("a json answer is read as text", heardOK == "TEXT hello", heardOK)

// Errors: OpenAI envelope {"error":{"code","message","type"}}.
func fishErr(_ status: Int) -> Data {
    json(["error": ["code": status, "message": "upstream says \(status)", "type": "provider_error", "metadata": ["provider_name": "fish-audio"]]])
}
let fa402 = await sent(fa, VoiceOutputRequest(input: "x", model: "fish-audio/s2.1-pro"), [("audio/speech", 402, fishErr(402))])
CHECK("402 → no credit, use s2.1-pro-free", fa402.1.contains("Fish Audio voice error 402") && fa402.1.contains("fish-audio/s2.1-pro-free"), fa402.1)
let fa400 = await sent(fa, VoiceOutputRequest(input: "x", model: "nova"), [("audio/speech", 400, fishErr(400))])
CHECK("400 on speech → the voice id is invalid, presets cannot be used", fa400.1.contains("Fish Audio voice error 400") && fa400.1.contains("nova"), fa400.1)
let fa401 = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 401, fishErr(401))])
CHECK("401 → the API key is invalid", fa401.1.contains("Fish Audio voice error 401") && fa401.1.contains("API key is invalid"), fa401.1)
let fa429 = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 429, fishErr(429))])
CHECK("429 → concurrency limit (Starter 5)", fa429.1.contains("Fish Audio voice error 429") && fa429.1.contains("5"), fa429.1)
let fa404 = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 404, fishErr(404))])
CHECK("404 keeps the existing handling (server message)", fa404.1.contains("HTTP 404") && fa404.1.contains("upstream says 404"), fa404.1)
let fa403 = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 403, fishErr(403))])
CHECK("403 keeps the existing auth message", fa403.1.contains("Authentication failed"), fa403.1)
let fa503 = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 503, Data("Service Unavailable".utf8))])
CHECK("5xx keeps the existing handling", fa503.1.contains("503") && !fa503.1.contains("Fish Audio voice error"), fa503.1)
let faOK = await sent(fa, VoiceOutputRequest(input: "x"), [("audio/speech", 200, mp3)])
CHECK("a 200 answer is the audio itself, one request", faOK.1 == "DATA 494433" && faOK.0.count == 1)
let asr400 = await heard([("audio/transcriptions", 400, fishErr(400))])
CHECK("a 400 on recognition is not called a voice id problem", asr400.contains("HTTP 400") && !asr400.contains("voice ID"), asr400)
let asr402 = await heard([("audio/transcriptions", 402, fishErr(402))])
CHECK("a 402 on recognition → no credit", asr402.contains("Fish Audio voice error 402"), asr402)
CHECK("model-id rule", CustomVoiceProtocols.fishIsModelId("fish-audio/s2.1-pro-free") && CustomVoiceProtocols.fishIsModelId("whisper-1")
      && !CustomVoiceProtocols.fishIsModelId(fishVoiceId) && !CustomVoiceProtocols.fishIsModelId("default"))

exit(fails == 0 ? 0 : 1)
"""#

// HMAC reference for the "signature" case, computed independently.
let (pyStatus, pyOut) = run("/usr/bin/python3", ["-c",
    "import hmac,hashlib,base64;print(base64.b64encode(hmac.new(b'secret',b'host: a\\ndate: b\\nGET /c HTTP/1.1',hashlib.sha256).digest()).decode())"])
let hmacRef = pyOut.trimmingCharacters(in: .whitespacesAndNewlines)
check("python3 HMAC reference available", pyStatus == 0 && hmacRef.count == 44)

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("customvoice-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
var files: [String] = []
for (name, text) in [("main.swift", main.replacingOccurrences(of: "\"HMACREF\"", with: "\"\(hmacRef)\"")), ("stubs.swift", stubs)] {
    let url = tmp.appendingPathComponent(name)
    try? text.write(to: url, atomically: true, encoding: .utf8)
    files.append(url.path)
}
files += sources.map { root.appendingPathComponent($0).path }
let bin = tmp.appendingPathComponent("h").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc"] + files + ["-o", bin])
check("the real voice sources compile standalone", cc == 0)
if cc != 0 { print(ccOut.prefix(3000)) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("custom voice harness passes", status == 0)
}

print(failures == 0 ? "🎉 all checks passed" : "💥 \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
