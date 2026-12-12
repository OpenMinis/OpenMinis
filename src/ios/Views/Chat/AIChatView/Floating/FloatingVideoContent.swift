//
//  FloatingVideoContent.swift
//  MinisApp
//
//  [FEAT-261108-03] M4: a video in a floating window.
//
//  The window does not own the player: the AVPlayer lives in
//  FloatingMediaSessionStore and keeps playing (sound) while only the icon
//  is on screen. [G10] A tap on the icon opens the chat's own full-screen
//  player (MinisVideoFullscreenPlayer) driving this same player, so playback
//  goes on where it is; its Float button / pull returns to the icon.
//  Closing the window stops the video (an apple-player session also ends,
//  as `apple-player stop` would).
//

import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class FloatingVideoContent: FloatingContent {
    let mediaId: String
    let title: String
    let aspectRatio: CGFloat
    /// Called once when the window closes, instead of releasing the player
    /// here (apple-player sessions end through PlayerOffloadBridge).
    private let onClose: (() -> Void)?
    /// Start playing the first time the window is on screen (a video opened
    /// by `minis-open --float`, possibly for a chat that is not on screen).
    var startsOnFirstShow = false
    private var shownOnce = false

    var kind: FloatingContentKind { .video }

    init(mediaId: String, title: String, aspect: CGFloat?, onClose: (() -> Void)? = nil) {
        self.mediaId = mediaId
        self.title = title
        let a = aspect ?? 16.0 / 9.0
        self.aspectRatio = min(max(a, 0.4), 2.5)
        self.onClose = onClose
    }

    /// [G10] The full-screen player on this window's player.
    func makeOriginalPreview() -> FloatingOriginalPreview? {
        let media = FloatingMediaSessionStore.shared
        guard let player = media.player(mediaId), let fileURL = media.fileURL(mediaId) else { return nil }
        return FloatingOriginalPreview(view: AnyView(MinisVideoFullscreenPlayer(fileURL: fileURL, externalPlayer: player)),
                                       style: .fullScreen)
    }

    /// The same player.
    func isSameItem(as other: FloatingContent) -> Bool {
        (other as? FloatingVideoContent)?.mediaId == mediaId
    }

    /// [G7] The live picture: one more layer on the window's player (the
    /// player belongs to FloatingMediaSessionStore, not to a view).
    func makePreview(snapshot: UIImage?) -> UIViewController {
        guard let player = FloatingMediaSessionStore.shared.player(mediaId) else {
            return FloatingPreviewController.make(image: nil, aspect: aspectRatio, symbol: bubbleSymbol, title: title)
        }
        return FloatingPreviewController(content: FloatingPlayerPreviewView(player: player), aspect: aspectRatio)
    }

    func resume() {
        defer { shownOnce = true }
        guard startsOnFirstShow, !shownOnce else { return }
        FloatingMediaSessionStore.shared.player(mediaId)?.play()
    }

    func close() {
        if let onClose {
            onClose()
        } else {
            FloatingMediaSessionStore.shared.release(mediaId)
        }
    }
}
