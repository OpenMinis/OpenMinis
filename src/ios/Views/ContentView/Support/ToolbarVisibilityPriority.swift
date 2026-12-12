//
//  ToolbarVisibilityPriority.swift
//  Minis
//
//  [UI-261024-01] Toolbar item priorities, applied where the OS has them.
//

import SwiftUI

/// [UI-261024-01] Which toolbar items stay visible when the bar runs out of
/// room - iPhone Duo's narrow outer screen, where iOS moves the toolbar into a
/// vertical strip, a compact window, a long title. Items that do not fit go
/// to the system's own overflow menu (by their Label titles), lowest priority
/// first. iOS 27 and later; earlier systems keep their usual behaviour.
enum MinisToolbarPriority {
    case low, standard, high
    /// Above every other item: the last to leave the bar.
    case highest

    @available(iOS 27.0, *)
    fileprivate var system: ToolbarItemVisibilityPriority {
        switch self {
        case .low: .low
        case .standard: .automatic
        case .high: .high
        case .highest: ToolbarItemVisibilityPriority(higherThan: .high)
        }
    }
}

extension ToolbarContent {
    /// See `MinisToolbarPriority`.
    @ToolbarContentBuilder
    func minisVisibilityPriority(_ priority: MinisToolbarPriority) -> some ToolbarContent {
        if #available(iOS 27.0, *) {
            self.visibilityPriority(priority.system)
        } else {
            self
        }
    }
}
