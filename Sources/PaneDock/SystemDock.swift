import AppKit

// Limit the change to two user preferences. Missing keys are meaningful and
// must be removed again on restore, rather than replaced with guessed defaults.
final class SystemDock {
    private static let overrides: [String: NSNumber] = ["autohide": true, "autohide-delay": 86_400.0]
    private let backupKey = "originalDockSettings"
    private let storage: UserDefaults
    private let domain: CFString
    private let reload: () -> Void
    private var applied = false

    init(
        storage: UserDefaults = .standard, domain: String = "com.apple.dock",
        reload: @escaping () -> Void = SystemDock.reloadDock
    ) {
        self.storage = storage
        self.domain = domain as CFString
        self.reload = reload
    }

    private static func reloadDock() {
        // The Dock caches its reveal delay. Only restart this login session's Dock.
        for dock in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
        where dock.executableURL?.lastPathComponent == "Dock" && dock.processIdentifier > 1 {
            kill(dock.processIdentifier, SIGTERM)
        }
    }

    private func current() -> [String: NSNumber] {
        CFPreferencesCopyMultiple(
            Array(Self.overrides.keys) as CFArray, domain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: NSNumber] ?? [:]
    }

    private func write(_ values: [String: NSNumber], removing: [String]) -> Bool {
        guard !values.isEmpty || !removing.isEmpty else { return true }
        CFPreferencesSetMultiple(
            values as CFDictionary, removing as CFArray, domain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            return false
        }
        reload()
        return true
    }

    func setHidden(_ hidden: Bool) {
        guard hidden != applied || (!hidden && storage.object(forKey: backupKey) != nil) else { return }
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let now = current()
        let saved = storage.dictionary(forKey: backupKey) as? [String: NSNumber]
        if hidden {
            if saved == nil {
                storage.set(now, forKey: backupKey)
                guard storage.synchronize() else { return }
            }
            applied = write(Self.overrides.filter { now[$0.key] != $0.value }, removing: [])
        } else if let saved {
            // Preserve any manual changes made while PaneDock was running.
            let owned = Self.overrides.keys.filter { now[$0] == Self.overrides[$0] && now[$0] != saved[$0] }
            if write(saved.filter { owned.contains($0.key) }, removing: owned.filter { saved[$0] == nil }) {
                storage.removeObject(forKey: backupKey)
                storage.synchronize()
                applied = false
            }
        }
    }
}
