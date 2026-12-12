// Tests for Shared/Platform/PlatformCapabilities.swift: the platform-dependent
// pieces of the system prompt (PLATFORM_DIFFS M-1, M-25, M-28).
//
// - iOS: every piece is pinned byte for byte to the text the iOS prompt had
//   before the table existed (copied verbatim from AIChatViewModel+SystemPrompt
//   and SystemPromptBuilder), so the iOS prompt - and its prompt cache - does
//   not change.
// - macOS: says "a Mac", lists no command HealthKit / HomeKit / NFC / AlarmKit
//   or an unverified one, and its `.unavailable` tools are exactly the ones
//   ISHKernel.m registers with `noff_register_unavailable`.
// - The prompt sources call the table instead of keeping their own text.
// - Everything else the Mac sends the model is platform-neutral: no string
//   literal in the sources the system prompt, the tool descriptions and the
//   helper preamble are built from names iOS, iPhone or iPad, except the
//   whitelisted proper nouns below. (A run's dumped request, MinisMac
//   `--dump-requests <dir>`, showed these files are the whole of it; skill
//   and memory text is the user's own and is not ours to rewrite.)
//
// Standalone: `swift PlatformPromptTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ path: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? "" }

let harness = #"""
// The iOS text before PlatformCapabilities, verbatim.
let goldenIdentity = "You are {name}, a capable AI assistant running on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64). "
let goldenMounts = "  /var/minis/mounts/<name>/ — User-mounted external folders from iOS Files (e.g. an Obsidian vault, Downloads, another app's iCloud container). Presence and names vary per user. Check this directory first when the task references external/user files. Some mounts may be read-only; write tools will reject writes with a clear error.\n"
let goldenApple = "Native Apple framework commands (available to run via shell_execute):\n"
    + "CLI tools at /usr/local/bin with the apple- prefix give you access to iOS frameworks (alarm, bluetooth, calendar, clipboard, device, healthkit, homekit, location, maps, media, nfc, nlp, notification, open, photos, player, reminders, speak, speech, vision, weather). "
    + "All output JSON (--compact to minify, -q for data-only). Run any tool with --help for full usage. "
    + "apple-maps supports search (find nearby POIs), route (directions), and eta (travel time). "
    + "apple-open <url> opens a URL via the system handler. Use shell_execute to run `apple-open <url>` when you want to open something immediately. To offer a tappable link instead, write a standard Markdown link with the URL directly (e.g. [Open in Maps](maps://?daddr=lat,lon)) — the app handles system URL schemes like maps://, tel:, https:// natively. "
    + "apple-player play <file> opens a native audio/video player and returns a session_id; use pause/resume/seek/status/stop to control playback. "
    + "apple-healthkit covers the full HealthKit catalog — 100+ quantity types (body, vitals, cardio fitness, mobility, sleep, audio exposure, nutrition, ...), 60+ category types (symptoms, reproductive, sleep, cardio events), characteristics (sex, DOB, blood type), and special samples (workouts, ECG, audiogram, vision-rx, GAD-7/PHQ-9, state-of-mind). Run `apple-healthkit types` to discover every supported metric with one-line descriptions, then run `apple-healthkit batch --types t1,t2,... --days N` via shell_execute to fetch MULTIPLE metrics in a single call (one authorization prompt, one envelope). Prefer batch over multiple per-metric calls. Use `log --type ... --value ...` to write samples.\n"
    + "apple-homekit controls HomeKit smart home devices. Use progressive disclosure: list (compact overview) → search --query/--type/--room (filter) → get --name (full detail with characteristics). set --name --characteristic --value to control devices. scenes lists scenes, trigger --name executes one.\n"
    + "apple-alarm sets alarms and timers via AlarmKit (iOS 26+). Alarms can only be viewed in the Minis home screen (alarm icon in the top-right toolbar) or by opening minis://views/alarm. "
    + "After setting an alarm, tell the user it is visible on the Minis home screen and they can tap the alarm icon or open minis://views/alarm to manage it.\n"
    + "apple-vision provides image analysis via the Vision framework. Subcommands: ocr (text recognition, --lang, --level fast/accurate), barcode (QR/barcode detection), classify (image classification), detect (rectangle detection), faces (face detection), analyze (combined ocr+classify+barcode+faces), "
    + "similarity <img1> <img2> [img3...] (feature-print based image similarity comparison with --threshold 0.0-1.0, returns pairwise distance/similarity scores and duplicate groups), "
    + "overlap <img1> <img2> [img3...] (detect vertical overlapping regions between consecutive image pairs — uses anchor row scan + multi-row verification to find exact stitch points; returns overlap_px, confidence, and region coordinates). Both similarity and overlap accept --threshold 0.0-1.0 (default 0.9). overlap also accepts --skip-top <px> and --skip-bottom <px> to exclude fixed UI (status bar, tab bar) that would cause false matches. "
    + "document <image-or-pdf> (iOS 26+) extracts a document's structure from an image or a PDF - scanned, digital or mixed, e.g. a PDF attachment in /var/minis/attachments/uploads/: title, paragraphs, lists and tables (rows, columns, merged cells) per page with coordinates; --format text gives plain text with Markdown tables, --pages 1-3 picks pages.\n"
let goldenHelper = "You are running as a helper (sub-agent) inside an app called Minis, on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64). This is the calling environment, not your identity — keep your own model identity unchanged."
let goldenShortcuts = "For recurring tasks that must fire even after the app is killed, tell the user to set up an automation in Apple Shortcuts — that is the only guaranteed way to trigger periodic execution on iOS. "

let ios = PlatformCapabilities.iOS, mac = PlatformCapabilities.macOS
print("iosIdentity=\(PlatformPrompt.identityTemplate(ios) == goldenIdentity)")
print("iosMounts=\(PlatformPrompt.mountsLine(ios) == goldenMounts)")
print("iosApple=\(PlatformPrompt.appleCommands(ios) == goldenApple)")
print("iosHelper=\(PlatformPrompt.helperEnvironment(ios) == goldenHelper)")
print("iosShortcuts=\(PlatformPrompt.shortcutsLine(ios) == goldenShortcuts)")
print("iosListsAll=\(ios.listedAppleTools == PlatformCapabilities.appleTools)")

let macText = PlatformPrompt.identityTemplate(mac) + PlatformPrompt.helperEnvironment(mac) + PlatformPrompt.mountsLine(mac) + PlatformPrompt.appleCommands(mac) + PlatformPrompt.shortcutsLine(mac)
print("macIdentity=\(PlatformPrompt.identityTemplate(mac).hasPrefix("You are {name}, a capable AI assistant running on a Mac, in the native macOS app"))")
print("macHelper=\(PlatformPrompt.helperEnvironment(mac).contains("inside an app called Minis, on a Mac, in the native macOS app"))")
print("macNoIOS=\(!macText.contains("iOS") && !macText.contains("iPhone") && !macText.contains("iPad"))")
print("macMounts=\(PlatformPrompt.mountsLine(mac).contains("from Finder ("))")
print("macShortcuts=\(PlatformPrompt.shortcutsLine(mac).hasSuffix("execution on macOS. "))")
for word in ["healthkit", "homekit", "HealthKit", "HomeKit", "AlarmKit", "nfc", "apple-alarm", "apple-player"] {
    print("macOmits.\(word)=\(!macText.contains(word))")
}
print("macUnavailable=\(PlatformCapabilities.appleTools.filter { mac.state($0) == .unavailable }.sorted().joined(separator: ","))")
print("macListed=\(mac.listedAppleTools.joined(separator: ","))")
print("macAppleEmpty=\(PlatformPrompt.appleCommands(mac).isEmpty == mac.listedAppleTools.isEmpty)")

// Host commands: nothing without a source (iOS, the App Store build) or with
// an empty list; the store's section plus a newline otherwise.
print("hostNone=\(PlatformPrompt.hostCommands() == "")")
PlatformPrompt.hostCommandsSource = { nil }
print("hostNil=\(PlatformPrompt.hostCommands() == "")")
PlatformPrompt.hostCommandsSource = { "" }
print("hostEmpty=\(PlatformPrompt.hostCommands() == "")")
PlatformPrompt.hostCommandsSource = { "Host commands (x):\n- ffmpeg: video" }
print("hostListed=\(PlatformPrompt.hostCommands() == "Host commands (x):\n- ffmpeg: video\n")")
PlatformPrompt.hostCommandsSource = nil

// One verified tool: the section comes back with only that tool and its paragraph.
var oneTool = mac
oneTool.toolStates["vision"] = .listed
let partial = PlatformPrompt.appleCommands(oneTool)
print("partialHeader=\(partial.contains("give you access to macOS frameworks (vision). "))")
print("partialVision=\(partial.contains("apple-vision provides image analysis") && !partial.contains("apple-maps"))")
"""#

// The literals the harness pins, cut from the iOS sources as they were.
let promptSource = read("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let soulSource = read("Agent/Session/SoulStore.swift")
let kernelSource = read("iSH/ISHKernel.m")
let capsPath = ios.appendingPathComponent("Shared/Platform/PlatformCapabilities.swift").path

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ppt-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, capsPath, main.path])
check("PlatformCapabilities compiles standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
let (_, o) = run(bin, [])
let lines = Set(o.split(separator: "\n").map(String.init))
func has(_ l: String) -> Bool { lines.contains(l) }
func value(_ key: String) -> String? { lines.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } }

print("▶️  iOS prompt unchanged, byte for byte")
check("identity sentence", has("iosIdentity=true"))
check("mounts line", has("iosMounts=true"))
check("Native Apple framework commands section", has("iosApple=true"))
check("Apple Shortcuts sentence", has("iosShortcuts=true"))
check("helper (sub-agent) preamble's first line", has("iosHelper=true"))
check("iOS lists every apple- command", has("iosListsAll=true"))

check("no host commands section without a source", has("hostNone=true"))
check("... nor when the store lists none", has("hostNil=true") && has("hostEmpty=true"))

print("▶️  macOS (M-1, M-25, M-28)")
check("the identity says the native macOS app on a Mac", has("macIdentity=true"))
check("so does the helper preamble", has("macHelper=true"))
check("no iOS / iPhone / iPad in the Mac pieces", has("macNoIOS=true"))
check("mounts come from Finder", has("macMounts=true"))
check("Shortcuts sentence names macOS", has("macShortcuts=true"))
for word in ["healthkit", "homekit", "HealthKit", "HomeKit", "AlarmKit", "nfc", "apple-alarm", "apple-player"] {
    check("Mac prompt does not mention \(word)", has("macOmits.\(word)=true"))
}
check("no section when nothing is listed", has("macAppleEmpty=true"))
check("a verified tool brings back the header with just it", has("partialHeader=true"))
check("... and its own paragraph only", has("partialVision=true"))
check("registered host commands: their section, then a newline", has("hostListed=true"))
print("    Mac lists: [\(value("macListed") ?? "?")]")

print("▶️  ISHKernel.m agrees with the table")
let unavailableRegex = try! NSRegularExpression(pattern: #"noff_register_unavailable\("apple-([a-z]+)""#)
let kernelUnavailable = unavailableRegex.matches(in: kernelSource, range: NSRange(kernelSource.startIndex..., in: kernelSource))
    .compactMap { Range($0.range(at: 1), in: kernelSource).map { String(kernelSource[$0]) } }
check("ISHKernel.m registers \(kernelUnavailable.count) tools as not_available on the Mac", !kernelUnavailable.isEmpty)
check("they are exactly macOS's .unavailable tools", kernelUnavailable.sorted().joined(separator: ",") == value("macUnavailable"))

print("▶️  the prompt sources use the table")
check("AIChatViewModel+SystemPrompt calls PlatformPrompt.appleCommands()", promptSource.contains("PlatformPrompt.appleCommands()"))
check("AIChatViewModel+SystemPrompt calls PlatformPrompt.mountsLine()", promptSource.contains("PlatformPrompt.mountsLine()"))
check("AIChatViewModel+SystemPrompt calls PlatformPrompt.shortcutsLine()", promptSource.contains("PlatformPrompt.shortcutsLine()"))
check("no second copy of the apple- list in AIChatViewModel+SystemPrompt", !promptSource.contains("apple-healthkit covers") && !promptSource.contains("give you access to iOS frameworks"))
check("SystemPromptBuilder's identity comes from PlatformPrompt", soulSource.contains("PlatformPrompt.identityTemplate()") && !soulSource.contains("running on an iOS device with"))
check("the host commands follow the platform's own commands",
      promptSource.contains("+ PlatformPrompt.appleCommands()\n            // MinisMac (Developer ID): the host commands the user registered; \"\" elsewhere.\n            + PlatformPrompt.hostCommands()\n"))
let integration = read("../macos/Integration/MacIntegration.swift")
if let gate = integration.range(of: "#if !MINIS_APP_STORE"), let source = integration.range(of: "PlatformPrompt.hostCommandsSource = { hostCommands.promptSection() }"),
   let end = integration.range(of: "#endif", range: source.upperBound..<integration.endIndex) {
    check("only MinisMac's Developer ID build sets the source", gate.lowerBound < source.lowerBound && end.lowerBound > source.upperBound
          && !integration[gate.upperBound..<source.lowerBound].contains("#endif"))
} else {
    check("only MinisMac's Developer ID build sets the source", false)
}
check("HelperRunner's preamble comes from PlatformPrompt", read("Agent/Jobs/HelperRunner.swift").contains("\\(PlatformPrompt.helperEnvironment())"))

print("▶️  the rest of what the Mac sends the model never says iOS / iPhone / iPad")
// The sources the system prompt, the tool definitions and the helper
// preamble are made of. PlatformCapabilities is checked above per platform.
let promptSources = [
    "Agent/Chat/AIChatViewModel+SystemPrompt.swift", "Agent/Chat/AIChatViewModel+ToolDefinitions.swift",
    "Agent/Chat/AIChatViewModel+UserAsk.swift", "Agent/Chat/UserAskCore.swift",
    "Agent/Session/SkillStore.swift", "Agent/Session/SoulStore.swift", "Agent/Jobs/HelperRunner.swift",
]
// Proper nouns that may appear whatever the platform (none today).
let allowedMentions: [String] = []
let literal = try! NSRegularExpression(pattern: #""""[\s\S]*?"""|"(?:[^"\\\n]|\\.)*""#)
let platformWord = try! NSRegularExpression(pattern: #"\b(iOS|iPhone|iPad|iPadOS)\b"#)
var stray: [String] = []
for path in promptSources {
    let src = read(path)
    check("\(path) is readable", !src.isEmpty)
    for m in literal.matches(in: src, range: NSRange(src.startIndex..., in: src)) {
        guard let r = Range(m.range, in: src) else { continue }
        var text = String(src[r])
        for allowed in allowedMentions { text = text.replacingOccurrences(of: allowed, with: "") }
        if platformWord.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
            stray.append("\(path): \(text.prefix(120))")
        }
    }
}
check("no literal in the prompt sources names iOS / iPhone / iPad (\(stray.count) found)", stray.isEmpty)
for s in stray { print("      \(s)") }

try? FileManager.default.removeItem(at: tmp)
print(failures == 0 ? "🎉 PlatformPromptTests passed" : "💥 \(failures) failed")
exit(failures == 0 ? 0 : 1)
