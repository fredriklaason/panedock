import AppKit

// Reads application notification badges (AXStatusLabel) from the running macOS
// Dock process on a low-priority background queue. Never polls while hidden,
// disabled, or asleep, and only inspects identity attributes for Dock items
// that actually have a non-empty badge.
final class DockBadges {
    typealias Reader = ([URL: String], [String: String]) -> ([String: String], [URL: String])?

    private let queue = DispatchQueue(
        label: "PaneDock.badges", qos: .utility, autoreleaseFrequency: .workItem)
    private let interval: TimeInterval
    private let reader: Reader?
    private var timer: Timer?
    private var pendingWork: DispatchWorkItem?
    private var reading = false
    private var active = false
    private var paused = false
    private var urlCache: [URL: String] = [:]
    private var nameMap: [String: String] = [:]
    private(set) var values: [String: String] = [:]
    var onChange: (([String: String]) -> Void)?

    init(interval: TimeInterval = 10, reader: Reader? = nil) {
        self.interval = interval
        self.reader = reader
    }

    deinit {
        timer?.invalidate()
        pendingWork?.cancel()
    }

    static func normalize(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        if let count = Int(trimmed) {
            if count <= 0 { return nil }
            return count > 999 ? "999+" : String(count)
        }
        return trimmed.count > 4 ? String(trimmed.prefix(4)) : trimmed
    }

    static func resolveBundleID(
        url: URL?, title: String?, urlCache: inout [URL: String], nameMap: [String: String]
    ) -> String? {
        if let url {
            let key = url.standardizedFileURL
            if let cached = urlCache[key] { return cached }
            if let id = Bundle(url: key)?.bundleIdentifier, !id.isEmpty {
                urlCache[key] = id
                return id
            }
        }
        if let title, let id = nameMap[title] { return id }
        return nil
    }

    func seed(pins: [PinnedApp], running: [NSRunningApplication]) {
        var names: [String: String] = [:]
        for pin in pins {
            urlCache[pin.url.standardizedFileURL] = pin.id
            names[pin.name] = pin.id
        }
        for app in running where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, !id.isEmpty else { continue }
            if let url = app.bundleURL { urlCache[url.standardizedFileURL] = id }
            if let name = app.localizedName { names[name] = id }
        }
        nameMap = names
    }

    func setActive(_ next: Bool) {
        guard next != active else { return }
        active = next
        if !active {
            stopTimer()
            pendingWork?.cancel()
            pendingWork = nil
            if !values.isEmpty {
                values = [:]
                onChange?([:])
            }
            return
        }
        configureTimer()
        refreshNow()
    }

    func setPaused(_ next: Bool) {
        guard next != paused else { return }
        paused = next
        if paused {
            stopTimer()
            pendingWork?.cancel()
            pendingWork = nil
        } else if active {
            configureTimer()
            scheduleRefresh(after: 0.8)
        }
    }

    // Coalesce bursts of app switches / launches into a single low-priority read.
    func scheduleRefresh(after delay: TimeInterval = 1.2) {
        guard active, !paused else { return }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshNow() }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refreshNow() {
        guard active, !paused, !reading else { return }
        reading = true
        let urls = urlCache
        let names = nameMap
        let customReader = reader
        queue.async { [weak self] in
            let result: ([String: String], [URL: String])? = autoreleasepool {
                if let customReader { return customReader(urls, names) }
                return Self.readFromSystemDock(urlCache: urls, nameMap: names)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reading = false
                guard self.active, let (next, updatedURLs) = result else { return }
                if updatedURLs.count > self.urlCache.count { self.urlCache = updatedURLs }
                guard next != self.values else { return }
                self.values = next
                self.onChange?(next)
            }
        }
    }

    private func configureTimer() {
        stopTimer()
        guard active, !paused, interval > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshNow()
        }
        // Large tolerance lets macOS align badge checks with existing OS wakeups.
        timer.tolerance = min(3.0, interval * 0.3)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private static func readFromSystemDock(
        urlCache initialURLs: [URL: String], nameMap: [String: String]
    ) -> ([String: String], [URL: String])? {
        guard
            let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                .first(where: { $0.executableURL?.lastPathComponent == "Dock" && !$0.isTerminated })
        else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let children = Windows.attribute(kAXChildrenAttribute, of: root) as? [AXUIElement] else {
            return nil
        }
        var items: [AXUIElement]?
        for child in children {
            AXUIElementSetMessagingTimeout(child, 0.15)
            if Windows.attribute(kAXRoleAttribute, of: child) as? String == kAXListRole,
                let list = Windows.attribute(kAXChildrenAttribute, of: child) as? [AXUIElement]
            {
                items = list
                break
            }
        }
        guard let items else { return nil }

        let statusKeys = ["AXStatusLabel", kAXSubroleAttribute] as CFArray
        let identityKeys = [kAXURLAttribute, kAXTitleAttribute] as CFArray
        var badges: [String: String] = [:]
        var urls = initialURLs

        for item in items {
            AXUIElementSetMessagingTimeout(item, 0.12)
            var statusValues: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, statusKeys, [], &statusValues) == .success,
                let statusFields = statusValues as? [Any], statusFields.count == 2,
                let badge = normalize(statusFields[0] as? String),
                (statusFields[1] as? String) == "AXApplicationDockItem"
            else { continue }

            // Only resolve identity for the handful of Dock items that actually have a badge.
            var idValues: CFArray?
            let url: URL?
            let title: String?
            if AXUIElementCopyMultipleAttributeValues(item, identityKeys, [], &idValues) == .success,
                let idFields = idValues as? [Any], idFields.count == 2
            {
                url = idFields[0] as? URL
                title = idFields[1] as? String
            } else {
                url = Windows.attribute(kAXURLAttribute, of: item) as? URL
                title = Windows.attribute(kAXTitleAttribute, of: item) as? String
            }
            if let bundleID = resolveBundleID(url: url, title: title, urlCache: &urls, nameMap: nameMap) {
                badges[bundleID] = badge
            }
        }
        return (badges, urls)
    }
}
