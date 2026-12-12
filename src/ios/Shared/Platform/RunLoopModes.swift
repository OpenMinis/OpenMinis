import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension RunLoop.Mode {
    /// The mode the main run loop runs in while the user drags or scrolls:
    /// UIKit's `.tracking`, AppKit's `.eventTracking`.
    static var userTracking: RunLoop.Mode {
        #if os(iOS)
        .tracking
        #else
        .eventTracking
        #endif
    }
}
