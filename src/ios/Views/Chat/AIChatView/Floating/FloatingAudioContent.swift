//
//  FloatingAudioContent.swift
//  MinisApp
//
//  [FEAT-261108-03] M4: an audio file as a bar-shaped mini player in a
//  floating window. Playback stays in GlobalAudioPlayer (one track at a
//  time, its own keep-alive pairing); the bar is only a remote for it.
//  While the bar is on screen the global audio capsule steps aside so the
//  same track is not shown twice. Closing the bar stops the track, like the
//  capsule's close button.
//

import SwiftUI
import UIKit

@MainActor
final class FloatingAudioContent: FloatingContent {
    let fileURL: URL
    /// Called once when the bar closes (an apple-player session ends).
    private let onClose: (() -> Void)?
    private var shownOnce = false

    var kind: FloatingContentKind { .audio }
    var title: String { fileURL.lastPathComponent }
    /// A bar's shape (the long-press preview sets its own size).
    var aspectRatio: CGFloat { 1.9 }

    init(fileURL: URL, onClose: (() -> Void)? = nil) {
        self.fileURL = fileURL
        self.onClose = onClose
    }

    /// [G10] The chat's own audio sheet (playback stays in GlobalAudioPlayer).
    func makeOriginalPreview() -> FloatingOriginalPreview? {
        FloatingOriginalPreview(view: AnyView(MinisAudioPreviewView(fileURL: fileURL)), style: .sheet)
    }

    /// The same file.
    func isSameItem(as other: FloatingContent) -> Bool {
        (other as? FloatingAudioContent)?.fileURL == fileURL
    }

    func resume() {
        let player = GlobalAudioPlayer.shared
        // Starts the track the first time the bar is on screen; later shows
        // (back from another chat) leave whatever the user did with it.
        if !shownOnce, !player.isActive(url: fileURL) { player.play(url: fileURL) }
        shownOnce = true
        player.floatingBarFileURL = fileURL
    }

    func suspend() {
        // The sound goes on (owner decision); only the capsule comes back.
        let player = GlobalAudioPlayer.shared
        if player.floatingBarFileURL == fileURL { player.floatingBarFileURL = nil }
    }

    /// [G7] The long-press preview: the bar itself (name, play / pause,
    /// progress), not a picture.
    func makePreview(snapshot: UIImage?) -> UIViewController {
        let host = UIHostingController(rootView: FloatingAudioBar(fileURL: fileURL).padding(.vertical, 8))
        host.preferredContentSize = CGSize(width: 320, height: 90)
        return host
    }

    func close() {
        let player = GlobalAudioPlayer.shared
        if player.floatingBarFileURL == fileURL { player.floatingBarFileURL = nil }
        if let onClose {
            onClose()
        } else if player.isActive(url: fileURL) {
            player.stop()
        }
    }
}

private struct FloatingAudioBar: View {
    let fileURL: URL
    @ObservedObject private var player = GlobalAudioPlayer.shared

    private var isThis: Bool { player.isActive(url: fileURL) }
    private var progress: Double {
        guard isThis, player.duration > 0 else { return 0 }
        return min(max(player.currentTime / player.duration, 0), 1)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if isThis { player.togglePlayPause() } else { player.play(url: fileURL) }
            } label: {
                // Same glass disc as the window's close button.
                Image(systemName: isThis && player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: FloatingChromeMetrics.buttonDiameter, height: FloatingChromeMetrics.buttonDiameter)
                    .floatingGlass(Circle(), interactive: true)
                    .contentShape(Circle().inset(by: -FloatingChromeMetrics.hitOutset(visual: FloatingChromeMetrics.buttonDiameter)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalized(isThis && player.isPlaying ? "Pause" : "Play"))

            VStack(alignment: .leading, spacing: 4) {
                // The file name: there is no title bar any more.
                Text(fileURL.lastPathComponent)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: progress)
                    .tint(ChatColors.primaryText)
                HStack {
                    Text(format(isThis ? player.currentTime : 0))
                    Spacer()
                    Text(format(isThis ? player.duration : 0))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, FloatingChromeMetrics.edgeInset)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func format(_ t: TimeInterval) -> String {
        guard t.isFinite, t > 0 else { return "0:00" }
        let s = Int(t.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
