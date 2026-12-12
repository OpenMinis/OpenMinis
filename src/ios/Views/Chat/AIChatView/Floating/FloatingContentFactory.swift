//
//  FloatingContentFactory.swift
//  MinisApp
//
//  [FEAT-261108-03] M5: what `minis-open --float <url>` opens. A web page,
//  a local HTML page, an image, a video or an audio file get a floating
//  window; [G12] so do text, code, Markdown and PDF / Office files
//  (FloatingDocumentContent). Folders and missing files return nil and the
//  caller keeps the ordinary preview.
//

import Foundation

@MainActor
enum FloatingContentFactory {
    /// Whether `content(for:sessionId:)` would give a window, without making
    /// one (no web view, no player): for a long-press menu that is built
    /// before the user picks anything.
    static func canFloat(_ url: URL, sessionId: String?) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" { return true }
        guard scheme == "minis", !url.hasDirectoryPath else { return false }
        let ext = url.pathExtension.lowercased()
        guard minisImageExtensions.contains(ext) || minisHTMLExtensions.contains(ext)
                || minisAudioExtensions.contains(ext) || minisVideoExtensions.contains(ext)
                || FloatingDocumentContent.form(forExtension: ext) != nil else { return false }
        return resolveMinisFileURL(url: url, sessionId: sessionId) != nil
    }

    /// `sessionId`: the chat the URL belongs to (resolves `minis://` paths
    /// in that chat's attachments, and owns a video player).
    static func content(for url: URL, sessionId: String?) -> FloatingContent? {
        let scheme = url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            return FloatingWebContent(url: url, isLocalFile: false)
        }
        guard scheme == "minis", !url.hasDirectoryPath,
              let file = resolveMinisFileURL(url: url, sessionId: sessionId) else { return nil }
        let ext = url.pathExtension.lowercased()
        if minisImageExtensions.contains(ext) {
            return FloatingImageContent(fileURL: file)
        }
        if minisHTMLExtensions.contains(ext) {
            return FloatingWebContent(url: file, isLocalFile: true)
        }
        if minisAudioExtensions.contains(ext) {
            return FloatingAudioContent(fileURL: file)
        }
        if minisVideoExtensions.contains(ext) {
            let mediaId = "open-" + UUID().uuidString.prefix(8).lowercased()
            _ = FloatingMediaSessionStore.shared.makePlayer(id: mediaId, url: file, chatKey: sessionId)
            let content = FloatingVideoContent(mediaId: mediaId, title: file.lastPathComponent, aspect: nil)
            // A window registered for a chat that is not on screen stays
            // silent until the user opens that chat.
            content.startsOnFirstShow = true
            return content
        }
        return FloatingDocumentContent(fileURL: file, sessionId: sessionId)
    }
}
