import AppKit

struct PinnedApp: Codable {
    static let appsLauncherBundleID = "com.apple.apps.launcher"
    static let appsBrowseURL = URL(string: "spotlight://apps")!
    private static let appsHostBundleIDs = ["com.apple.campo", "com.apple.Spotlight"]

    let id: String
    let name: String
    let url: URL

    private static func plistFlag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String {
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == "1" || normalized == "true" || normalized == "yes"
        }
        return false
    }

    // Background/UI-element system agents (such as Spotlight/Siri AI) can transiently
    // adopt regular activation policy without visible windows and must not linger in
    // the dock as windowless apps (where quitting them can disable Apps/Spotlight).
    static func isBackgroundAgent(bundleID: String, bundleURL: URL) -> Bool {
        if appsHostBundleIDs.contains(bundleID) { return true }
        guard let info = Bundle(url: bundleURL)?.infoDictionary else { return false }
        return plistFlag(info["LSUIElement"]) || plistFlag(info["LSBackgroundOnly"])
    }

    static func appsHostURL(
        running: (String) -> URL? = { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first { !$0.isTerminated }?.bundleURL
        },
        installed: (String) -> URL? = { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        }
    ) -> URL? {
        for hostID in appsHostBundleIDs {
            if let url = running(hostID) { return url }
        }
        for hostID in appsHostBundleIDs {
            if let url = installed(hostID) { return url }
        }
        return nil
    }

    private static func resolve(_ id: String, preferred: URL?) -> URL? {
        if let url = preferred, url.isFileURL, url.pathExtension.lowercased() == "app",
            Bundle(url: url)?.bundleIdentifier == id
        {
            return url
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    }

    static func from(_ app: NSRunningApplication) -> PinnedApp? {
        guard let id = app.bundleIdentifier, !id.isEmpty, id != Bundle.main.bundleIdentifier,
            let url = app.bundleURL, url.isFileURL, url.pathExtension.lowercased() == "app"
        else { return nil }
        return PinnedApp(
            id: id, name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
            url: url)
    }

    func resolved() -> PinnedApp? {
        guard let url = Self.resolve(id, preferred: url) else { return nil }
        return PinnedApp(id: id, name: name, url: url)
    }

    static func imported() -> [PinnedApp] {
        let items =
            UserDefaults.standard.persistentDomain(forName: "com.apple.dock")?["persistent-apps"]
            as? [[String: Any]] ?? []
        var seen = Set<String>()
        // Finder is a fixed Dock item, absent from the persistent-apps array.
        var pins: [PinnedApp] = []
        let finder = "com.apple.finder"
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: finder) {
            seen.insert(finder)
            pins.append(PinnedApp(id: finder, name: "Finder", url: url))
        }
        pins += items.compactMap { tile in
            guard let data = tile["tile-data"] as? [String: Any],
                let id = data["bundle-identifier"] as? String, !id.isEmpty,
                id != Bundle.main.bundleIdentifier, seen.insert(id).inserted
            else { return nil }
            let file = (data["file-data"] as? [String: Any])?["_CFURLString"] as? String
            guard let url = resolve(id, preferred: file.flatMap(URL.init(string:))) else { return nil }
            return PinnedApp(
                id: id, name: data["file-label"] as? String ?? url.deletingPathExtension().lastPathComponent,
                url: url)
        }
        return pins
    }

    func launch(completion: @escaping (NSRunningApplication?) -> Void) {
        if id == Self.appsLauncherBundleID, let hostURL = Self.appsHostURL() {
            // Apps.app forwards to Dock.app via CoreDockSendNotification, which fails
            // when Dock was recently restarted (Spotlight reconnects with exponential
            // backoff) or when the Spotlight host is not running. Open spotlight://apps
            // directly on the active Spotlight host and fall back to Apps.app on error.
            NSWorkspace.shared.open([Self.appsBrowseURL], withApplicationAt: hostURL, configuration: .init()) {
                app, error in
                if error != nil {
                    self.openBundle(completion: completion)
                    return
                }
                DispatchQueue.main.async { completion(app) }
            }
            return
        }
        openBundle(completion: completion)
    }

    private func openBundle(completion: @escaping (NSRunningApplication?) -> Void) {
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { app, error in
            DispatchQueue.main.async {
                completion(app)
                if let error { NSApp.presentError(error) }
            }
        }
    }
}

// Imported pins can be toggled back on in the menu. User-added launchers
// are stored separately so restarting never changes the macOS Dock.
final class PinStore {
    private let preferences: UserDefaults
    private let importedIDs: Set<String>
    private var added: [PinnedApp]
    private(set) var apps: [PinnedApp]
    private(set) var excluded: Set<String>
    var onChange: (() -> Void)?

    init(preferences: UserDefaults = .standard, imported: [PinnedApp] = PinnedApp.imported()) {
        self.preferences = preferences
        importedIDs = Set(imported.map(\.id))
        excluded = Set(preferences.stringArray(forKey: "excludedPins") ?? [])
        added =
            preferences.data(forKey: "addedPins").flatMap {
                try? PropertyListDecoder().decode([PinnedApp].self, from: $0)
            } ?? []
        var seen = importedIDs
        apps =
            imported
            + added.compactMap { pin in
                guard seen.insert(pin.id).inserted else { return nil }
                return pin.resolved()
            }
    }

    func isPinned(_ id: String) -> Bool {
        !excluded.contains(id) && apps.contains { $0.id == id }
    }

    func setPinned(_ enabled: Bool, app: PinnedApp) {
        guard enabled != isPinned(app.id) else { return }
        if enabled {
            excluded.remove(app.id)
            if !importedIDs.contains(app.id) {
                added.removeAll { $0.id == app.id }
                added.append(app)
                apps.append(app)
            }
        } else {
            added.removeAll { $0.id == app.id }
            if importedIDs.contains(app.id) {
                excluded.insert(app.id)
            } else {
                apps.removeAll { $0.id == app.id }
            }
        }
        preferences.set(Array(excluded), forKey: "excludedPins")
        preferences.set(try? PropertyListEncoder().encode(added), forKey: "addedPins")
        onChange?()
    }
}
