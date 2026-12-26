import AppKit

struct PinnedApp: Codable {
    let id: String
    let name: String
    let url: URL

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
