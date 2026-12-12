import SwiftUI

/// System colors with different names in UIKit and AppKit, for views both
/// targets compile.
extension Color {
    /// The system hairline color: UIKit `.separator`, AppKit `.separatorColor`.
    static var platformSeparator: Color {
        #if os(iOS)
        Color(uiColor: .separator)
        #else
        Color(nsColor: .separatorColor)
        #endif
    }
}
