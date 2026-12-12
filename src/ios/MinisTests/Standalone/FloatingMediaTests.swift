// Tests for [FEAT-261108-03] M4: video / audio in floating windows and who
// owns a video's AVPlayer. Compiles the real FloatingMediaRules block on its
// own (one video plays sound at a time, a chat's videos go with the chat),
// plus source guards: apple-player keeps its session ids and keep-alive
// pairing but stores its players in FloatingMediaSessionStore, presents
// through a PlayerPresenter, knows its chat; the full-screen player hands
// its player over without pausing; a floating layer detaches in the
// background; the audio bar and the capsule never show the same track.
// Standalone: `swift FloatingMediaTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let dir = "Views/Chat/AIChatView/Floating/"
let media = src(dir + "FloatingMediaSessionStore.swift")
let video = src(dir + "FloatingVideoContent.swift")
let audio = src(dir + "FloatingAudioContent.swift")
let store = src(dir + "FloatingWindowStore.swift")
let bridge = src("NativeOffloads/PlayerOffloadBridge.swift")
let objc = src("NativeOffloads/PlayerOffload.m")
let player = src("Views/Chat/Media/VideoPlayer.swift")
let audioPreview = src("Views/Chat/Media/AudioPreview.swift")
let capsule = src("Views/Chat/Media/AudioPlayback.swift")
let globalAudio = src("Providers/Voice/GlobalAudioPlayer.swift")
check("sources readable", [media, video, audio, store, bridge, objc, player, audioPreview, capsule, globalAudio]
      .allSatisfy { !$0.isEmpty })

print("▶️  player ownership (source guards)")
check("apple-player videos are created by the media store, not by the bridge",
      bridge.contains("FloatingMediaSessionStore.shared.makePlayer(id: session.id")
      && !bridge.contains("AVPlayer(url:"))
check("stop / chat gone release the store's player",
      bridge.contains("FloatingMediaSessionStore.shared.release(sessionId)"))
check("the UI is a presenter (modal or floating), stop dismisses whichever it is",
      bridge.contains("protocol PlayerPresenter") && bridge.contains("session.presenter?.dismissPlayerUI()")
      && !bridge.contains("presentedController"))
check("a session leaves the table before its UI closes (no double end via the window's close)",
      bridge.contains("sessions.removeValue(forKey: sessionId)\n        if session.mediaType == .audio"))
check("silent-audio keep-alive pairing unchanged (suspend on video play, resume after the last video)",
      bridge.contains("BackgroundKeepAliveManager.shared.suspendSilentAudioForMedia()")
      && bridge.contains("!sessions.values.contains(where: { $0.mediaType == .video })")
      && bridge.contains("BackgroundKeepAliveManager.shared.resumeSilentAudioForMedia()"))
check("pause / resume / seek / status / stop / list kept",
      ["pauseSession", "resumeSession", "seekSession", "statusForSession", "stopSession", "listSessions"]
        .allSatisfy { bridge.contains("@objc public static func \($0)") })
check("a session knows its chat (caller fs_context), reported as chat_session",
      bridge.contains("ISHExecutionCoordinator.callerSessionId(fsContext: fsContext)")
      && bridge.contains("chatKey: caller.sid") && bridge.contains("\"chat_session\""))
check("the ObjC handler reads fs_context on the guest thread and passes it",
      objc.contains("uint64_t fsContext = noff_current_fs_context();") && objc.contains("fsContext:fsContext"))
check("deleting / clearing a chat ends its apple-player sessions",
      bridge.contains("session.chatKey == sid") && bridge.contains("label: \"chat-gone\""))
check("the media store also drops a deleted chat's videos and follows a draft's new id",
      media.contains(".chatSessionDidDelete, .chatSessionDidClear") && media.contains("releaseChat(sid)")
      && store.contains("FloatingMediaSessionStore.shared.chatKeyChanged(from: old, to: new)"))
check("one sound at a time: a video that starts pauses the others",
      media.contains("observe(\\.timeControlStatus") && media.contains("FloatingMediaRules.othersToPause"))

print("▶️  seamless hand-over (source guards)")
check("full screen → floating keeps the same AVPlayer (adopted, not re-created)",
      player.contains("FloatingMediaSessionStore.shared.adopt(player, id: mediaId")
      && player.contains("PlayerOffloadBridge.moveToFloatingWindow(mediaId: mediaId"))
check("leaving the full-screen player after a hand-over does not pause it",
      player.contains("if !handedOff { player?.pause() }") && player.contains("handedOff = true\n        dismiss()"))
// [G10] Changed: no floating picture any more; the icon opens the chat's
// full-screen player on the store's player, the preview adds a layer to it.
check("the floating video never makes its own player: the full-screen player and the preview use the store's",
      video.contains("media.player(mediaId)") && video.contains("externalPlayer: player")
      && video.contains("FloatingPlayerPreviewView(player: player)") && !video.contains("AVPlayer(url:"))
check("background: the layer is detached (sound continues) and re-attached on return",
      player.contains("UIApplication.didEnterBackgroundNotification")
      && player.contains("self?.playerLayer.player = nil")
      && player.contains("self.playerLayer.player = self.player"))
check("the chat's own full-screen player keeps today's background behaviour (opt-in only)",
      player.contains("var detachInBackground = false"))
check("hiding the window does not pause the video (no suspend override)",
      !video.contains("func suspend()"))
check("closing the window stops it (or ends the apple-player session)",
      video.contains("FloatingMediaSessionStore.shared.release(mediaId)") && video.contains("onClose()")
      && bridge.contains("onClose: { PlayerOffloadBridge.cleanupSession(id) }"))

print("▶️  audio bar (source guards)")
check("plays through GlobalAudioPlayer, never its own player",
      audio.contains("GlobalAudioPlayer.shared") && !audio.contains("AVAudioPlayer("))
check("the capsule steps aside for the track shown in the bar",
      globalAudio.contains("@Published var floatingBarFileURL: URL?")
      && capsule.contains("player.floatingBarFileURL != player.activeFileURL"))
check("hidden bar keeps the sound, only gives the capsule back",
      audio.contains("func suspend()") && !audio.contains("togglePlayPause()\n    }\n\n    func close"))
check("entry points: audio preview button; apple-player float falls back to the sheet",
      audioPreview.contains("FloatingAudioContent(fileURL: fileURL)")
      && bridge.contains("if !(float && presentFloatingAudio(for: session))"))

func block(_ s: String, _ name: String) -> String? {
    guard let b = s.range(of: "// BEGIN \(name)"), let e = s.range(of: "// END \(name)") else { return nil }
    return String(s[b.lowerBound..<e.lowerBound])
}
guard let rules = block(media, "FloatingMediaRules") else { print("❌ BEGIN/END block not found"); exit(1) }
let harness = rules + #"""
func p(_ k: String, _ v: Bool) { print("\(k)=\(v)") }
p("pausesOthers", FloatingMediaRules.othersToPause(started: "a", playing: ["a", "b", "c"]) == ["b", "c"])
p("aloneNothing", FloatingMediaRules.othersToPause(started: "a", playing: ["a"]).isEmpty)
p("startedNotListed", FloatingMediaRules.othersToPause(started: "x", playing: ["b"]) == ["b"])
let owners = ["v1": "chatA", "v2": "chatB", "v3": "chatA"]
p("chatIds", Set(FloatingMediaRules.ids(ownedBy: "chatA", owners: owners)) == ["v1", "v3"])
p("otherChatUntouched", FloatingMediaRules.ids(ownedBy: "chatC", owners: owners).isEmpty)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fm-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let pr = Process(); pr.executableURL = URL(fileURLWithPath: exe); pr.arguments = args
    let pipe = Pipe(); pr.standardOutput = pipe; pr.standardError = pipe
    try! pr.run()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    pr.waitUntilExit()
    return (pr.terminationStatus, out)
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("media rules compile on their own", cs == 0)
if cs != 0 { print(cout.split(separator: "\n").filter { $0.contains("error") }.prefix(8).joined(separator: "\n")); exit(1) }
let (_, o) = run(bin, [])
func ok(_ k: String) -> Bool { o.contains("\(k)=true") }

print("▶️  media rules")
check("a video that starts pauses every other playing one", ok("pausesOthers") && ok("startedNotListed"))
check("alone: nothing to pause", ok("aloneNothing"))
check("a chat's videos, and only its", ok("chatIds") && ok("otherChatUntouched"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n💥 \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
