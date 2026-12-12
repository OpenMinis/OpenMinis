import Foundation

/// The single way shared code reaches a file or folder the user picked outside
/// the app's own container (a Finder folder to mount, a file to import).
///
/// It keeps a security-scoped bookmark per URL so access survives relaunch.
/// The Developer ID build is not sandboxed, but it takes the same path, so the
/// App Store (sandboxed) build needs no code change. On iOS the bookmark is a
/// plain one and `withAccess` still brackets the work with
/// `startAccessingSecurityScopedResource`, which document-picker URLs need.
enum FileAccessBroker {
    enum BrokerError: Error { case staleBookmark, accessDenied }

    /// Options for creating a bookmark (security scope on macOS).
    static var creationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }

    /// Options for resolving one. macOS also never shows UI or mounts a
    /// volume: a launch-time resolve of a bookmark on an ejected disk or an
    /// unmounted share must just fail.
    static var resolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope, .withoutUI, .withoutMounting]
        #else
        []
        #endif
    }

    /// Bookmark data for a URL the user just picked (NSOpenPanel / document
    /// picker). Store it; `resolve` turns it back into a URL later.
    static func bookmark(for url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try url.bookmarkData(options: creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// The URL a stored bookmark points at. `refreshed` is new bookmark data
    /// to store when the old one went stale (the item moved or was renamed).
    static func resolve(_ bookmark: Data) throws -> (url: URL, refreshed: Data?) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: resolutionOptions,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard stale else { return (url, nil) }
        return (url, try? self.bookmark(for: url))
    }

    /// Runs `body` while the URL's security scope is open, and closes it after.
    static func withAccess<T>(_ url: URL, _ body: (URL) throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }

    /// `withAccess` for a stored bookmark.
    static func withAccess<T>(bookmark: Data, _ body: (URL) throws -> T) throws -> T {
        let (url, _) = try resolve(bookmark)
        return try withAccess(url, body)
    }
}
