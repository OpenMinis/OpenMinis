import Foundation
#if os(iOS)
import UIKit
import SafariServices
#else
import AppKit
#endif

/// Shows a sign-in page (OAuth authorize URL) to the user.
///
/// iOS presents an `SFSafariViewController` over the top-most view controller,
/// so the page shares nothing with the app's web views and can be closed when
/// the callback arrives. macOS opens the page in the default browser; the
/// loopback callback server works the same, and `dismiss()` does nothing
/// (the browser tab is the user's).
@MainActor
final class AuthBrowser: NSObject {
    #if os(iOS)
    private weak var safariVC: SFSafariViewController?
    #endif
    private var onUserDismiss: (() -> Void)?

    /// - Parameter onUserDismiss: runs when the user closes the page before the
    ///   flow finished (iOS Done button / swipe down). Never called on macOS.
    func present(_ url: URL, onUserDismiss: (() -> Void)? = nil) {
        self.onUserDismiss = onUserDismiss
        #if os(iOS)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        var topVC = root
        while let presented = topVC.presentedViewController { topVC = presented }
        let vc = SFSafariViewController(url: url)
        if onUserDismiss != nil { vc.delegate = self }
        topVC.present(vc, animated: true)
        safariVC = vc
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    /// Closes the page shown by `present`, if it is still up.
    func dismiss() {
        onUserDismiss = nil
        #if os(iOS)
        safariVC?.dismiss(animated: true)
        safariVC = nil
        #endif
    }
}

#if os(iOS)
extension AuthBrowser: SFSafariViewControllerDelegate {
    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        MainActor.assumeIsolated {
            let callback = onUserDismiss
            onUserDismiss = nil
            safariVC = nil
            callback?()
        }
    }
}
#endif
