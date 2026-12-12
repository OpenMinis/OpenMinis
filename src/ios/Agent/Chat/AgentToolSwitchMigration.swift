import Foundation

extension AgentToolSwitch {
    // MARK: Migration from the single master switch (cdbfd4f75)

    private static let migrationKey = "agent.tools.granular.v1.migrated"
    /// The one-round master switch that gated browser_use + delegate_task.
    static let legacyMasterKey = "agent.tools.enabled"
    /// The switch Settings › Sub Agents used to own (`HelperSettingsView.legacyEnabledKey`).
    static let legacyHelpersKey = "agent.helpers.enabled"

    /// Carry the user's earlier choice forward, once:
    /// - master switch explicitly ON  → agents ON (browser is on by default
    ///   now regardless);
    /// - master switch explicitly OFF, or the older Settings › Agents switch
    ///   explicitly OFF → agents OFF;
    /// - nothing set → nothing written; each switch takes its default.
    ///
    /// [T-sub-agents-ga] That middle case now MATTERS rather than merely
    /// pinning the default: with agents defaulting ON, writing the explicit
    /// `false` is the only thing that keeps a user who once switched
    /// delegation off from silently getting it back on upgrade. Leaving the
    /// write out — it used to be a no-op — would now reverse their decision.
    /// browser_use is a product decision (mature, default on), so a master
    /// OFF does not turn it off — that switch was about agents.
    static func migrateLegacyIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: migrationKey) else { return }
        d.set(true, forKey: migrationKey)
        guard d.object(forKey: AgentToolSwitch.agents.key) == nil else { return }
        if let master = d.object(forKey: legacyMasterKey) as? Bool {
            d.set(master, forKey: AgentToolSwitch.agents.key)
        } else if let helpers = d.object(forKey: legacyHelpersKey) as? Bool, !helpers {
            d.set(false, forKey: AgentToolSwitch.agents.key)
        }
    }
}
