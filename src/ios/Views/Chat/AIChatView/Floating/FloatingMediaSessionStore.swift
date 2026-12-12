//
//  FloatingMediaSessionStore.swift
//  MinisApp
//
//  [FEAT-261108-03] M4: who owns a video's AVPlayer.
//
//  A video keeps playing while it moves between the full-screen player, a
//  floating window and "no picture at all" (its chat is not on screen, the
//  app is in the background). That only works if the AVPlayer belongs to
//  none of those views: this store owns it, keyed by a media id, and the
//  views merely attach an AVPlayerLayer to it. Detaching the layer (the
//  window hides, the app goes to the background) leaves the sound running;
//  attaching it again shows the current frame at once - no reload, no seek.
//
//  Rules kept here:
//  - One video plays sound at a time: when one starts, the others pause.
//    (Audio files use GlobalAudioPlayer, which is single-track already.)
//  - Deleting or clearing a chat stops and releases its videos.
//  - apple-player (PlayerOffloadBridge) keeps its session ids, CLI and the
//    silent-audio keep-alive pairing; it only stores its players here.
//

import AVFoundation
import Foundation
import UIKit

private let logger = AppLogger(category: "FloatingMedia")

// BEGIN FloatingMediaRules
/// Pure decisions of the media store, generic over the media id so the
/// standalone test can drive them without AVFoundation.
enum FloatingMediaRules {
    /// The videos to pause when `started` begins playing: every other one
    /// that is playing now.
    static func othersToPause<ID: Hashable>(started: ID, playing: Set<ID>) -> Set<ID> {
        playing.subtracting([started])
    }

    /// The media ids owned by `chatKey`.
    static func ids<ID: Hashable>(ownedBy chatKey: String, owners: [ID: String]) -> [ID] {
        owners.compactMap { $0.value == chatKey ? $0.key : nil }
    }
}
// END FloatingMediaRules

@MainActor
final class FloatingMediaSessionStore {
    static let shared = FloatingMediaSessionStore()

    final class Entry {
        let id: String
        let player: AVPlayer
        let fileURL: URL
        /// The chat the video belongs to; nil when no chat could be named.
        var chatKey: String?
        fileprivate var statusObservation: NSKeyValueObservation?

        init(id: String, player: AVPlayer, fileURL: URL, chatKey: String?) {
            self.id = id
            self.player = player
            self.fileURL = fileURL
            self.chatKey = chatKey
        }
    }

    private var entries: [String: Entry] = [:]
    private var observers: [NSObjectProtocol] = []

    private init() {
        for name in [Notification.Name.chatSessionDidDelete, .chatSessionDidClear] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { note in
                guard let sid = note.object as? String else { return }
                MainActor.assumeIsolated { FloatingMediaSessionStore.shared.releaseChat(sid) }
            })
        }
    }

    // MARK: Queries

    func entry(_ id: String) -> Entry? { entries[id] }

    func player(_ id: String) -> AVPlayer? { entries[id]?.player }

    /// [FEAT-261108-03 G10] The file `id` plays (to open its full-screen player).
    func fileURL(_ id: String) -> URL? { entries[id]?.fileURL }

    /// The media id that owns `player`, if this store holds it.
    func id(of player: AVPlayer) -> String? {
        entries.values.first(where: { $0.player === player })?.id
    }

    // MARK: Ownership

    /// Creates and keeps a player for `url`. Does not start it.
    func makePlayer(id: String, url: URL, chatKey: String?) -> AVPlayer {
        if let existing = entries[id] { return existing.player }
        let player = AVPlayer(url: url)
        adopt(player, id: id, url: url, chatKey: chatKey)
        return player
    }

    /// Takes over a player a view created (the chat's full-screen player
    /// handing its video to a floating window). Idempotent.
    func adopt(_ player: AVPlayer, id: String, url: URL, chatKey: String?) {
        if let existing = entries[id] {
            if existing.chatKey == nil { existing.chatKey = chatKey }
            return
        }
        let entry = Entry(id: id, player: player, fileURL: url, chatKey: chatKey)
        entry.statusObservation = player.observe(\.timeControlStatus, options: [.new]) { p, _ in
            guard p.timeControlStatus == .playing else { return }
            Task { @MainActor in FloatingMediaSessionStore.shared.didStartPlaying(id) }
        }
        entries[id] = entry
        logger.info("[FloatingMedia] own id=\(id) chat=\(chatKey?.prefix(8) ?? "nil") count=\(entries.count)")
    }

    /// Stops and forgets one video.
    func release(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.statusObservation?.invalidate()
        entry.player.pause()
        logger.info("[FloatingMedia] release id=\(id) count=\(entries.count)")
    }

    /// The chat was deleted or cleared: its videos stop.
    func releaseChat(_ chatKey: String) {
        let owners = entries.compactMapValues { $0.chatKey }
        let ids = FloatingMediaRules.ids(ownedBy: chatKey, owners: owners)
        guard !ids.isEmpty else { return }
        logger.info("[FloatingMedia] chat \(chatKey.prefix(8)) gone, releasing \(ids.count) video(s)")
        ids.forEach(release)
    }

    /// A draft chat got its real id on the first send.
    func chatKeyChanged(from old: String, to new: String) {
        for entry in entries.values where entry.chatKey == old { entry.chatKey = new }
    }

    // MARK: One sound at a time

    private func didStartPlaying(_ id: String) {
        let playing = Set(entries.values.filter { $0.player.timeControlStatus == .playing }.map(\.id))
        for other in FloatingMediaRules.othersToPause(started: id, playing: playing) {
            logger.info("[FloatingMedia] \(id) started, pausing \(other)")
            entries[other]?.player.pause()
        }
    }
}
