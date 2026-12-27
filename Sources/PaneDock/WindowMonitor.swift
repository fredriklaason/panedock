import AppKit

// The cache and all completions run on main. AX calls run independently off
// main, with at most one full read and one pending refresh per process.
final class WindowMonitor {
    typealias Fetch = (Application, @escaping ([Window]?) -> Void) -> Void
    typealias CheckRole = (AXUIElement, @escaping (Bool) -> Void) -> Void
    typealias FetchTitles = ([AXUIElement], @escaping ([AXUIElement: String]) -> Void) -> Void

    private final class TitleBatch {
        var elements = Set<AXUIElement>()
        var events = 0
        var delayed = false
        let startedAt = ProcessInfo.processInfo.systemUptime
        var work: DispatchWorkItem?
        deinit { work?.cancel() }
    }

    // Keep creation events for reconciliation, but only display a candidate
    // after its role has been checked. A full scan or close invalidates it.
    private final class Opening {
        let window: Window
        var supported = false
        init(_ window: Window) { self.window = window }
    }

    private final class Entry {
        var app: Application
        var windows: [Window] = []
        var opening: [Opening] = []
        var reading = false
        var pending = false
        var stale = false
        var subscribing = false
        var retries = 0
        var detailRetry: DispatchWorkItem?
        var titles: TitleBatch?
        var lastTitleRead = -Double.infinity
        var observer: AXObserver?
        init(_ app: Application) { self.app = app }

        deinit {
            if let observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            }
        }
    }

    private let reads = OperationQueue()
    private let titleReads = OperationQueue()
    private let subscriptions = DispatchQueue(
        label: "PaneDock.observers", qos: .utility, autoreleaseFrequency: .workItem)
    private let checkRole: CheckRole?
    private let fetch: Fetch?
    private let fetchTitles: FetchTitles?
    private var entries: [pid_t: Entry] = [:]
    private var order: [pid_t] = []
    private var fresh = Set<pid_t>()
    private var scheduled = false
    var onChange: (([Window], Set<pid_t>) -> Void)?

    convenience init(fetch: Fetch? = nil) {
        self.init(fetchTitles: nil, fetch: fetch)
    }

    init(fetchTitles: FetchTitles? = nil, checkRole: CheckRole? = nil, fetch: Fetch?) {
        self.checkRole = checkRole
        self.fetch = fetch
        self.fetchTitles = fetchTitles
        reads.maxConcurrentOperationCount = 4
        reads.qualityOfService = .userInitiated
        titleReads.maxConcurrentOperationCount = 2
        titleReads.qualityOfService = .utility
    }

    func stop() {
        reads.cancelAllOperations()
        titleReads.cancelAllOperations()
        order.removeAll()
        entries.removeAll()
        fresh.removeAll()
    }

    func remove(_ pid: pid_t) {
        if entries.removeValue(forKey: pid) != nil { publish() }
    }

    // AX already identifies the owner. Never enumerate running apps for a window event.
    func refresh(_ pid: pid_t, created element: AXUIElement? = nil) {
        guard let entry = entries[pid] else { return }
        // Finder sends window creation events for Quick Look animation panels.
        // Spotlight and Siri do the same for the system Apps grid. Wait for the
        // normal role check in these apps so transient panels never become tiles.
        if let element, entry.app.bundleID != "com.apple.finder", entry.app.bundleID != "com.apple.campo",
            entry.app.bundleID != "com.apple.Spotlight", !CFEqual(element, AXUIElementCreateApplication(pid)),
            !entry.windows.contains(where: { CFEqual($0.element, element) })
        {
            guard !entry.opening.contains(where: { CFEqual($0.window.element, element) }) else { return }
            let name = entry.app.name
            let candidate = Opening(
                Window(
                    pid: pid, element: element, appName: name, title: name, minimized: false, focused: false,
                    isOpening: true))
            entry.opening.append(candidate)
            verify(candidate)
            // Focus often starts a read just before the creation notification.
            // Only repeat that read if it missed the new window.
            if entry.reading { return }
        }
        query(entry)
    }

    // A browser popup can emit the same creation event as a real window.
    // Read only the new element's subrole without waiting on sibling titles.
    private func verify(_ candidate: Opening) {
        let element = candidate.window.element
        let finish: (Bool) -> Void = { [weak self, weak candidate] supported in
            guard supported, let candidate else { return }
            candidate.supported = true
            self?.publish()
        }
        if let checkRole {
            checkRole(element, finish)
            return
        }
        reads.addOperation { [weak candidate] in
            autoreleasepool {
                guard candidate != nil else { return }
                AXUIElementSetMessagingTimeout(element, 0.18)
                let supported = Windows.supportsRole(
                    Windows.attribute(kAXSubroleAttribute, of: element) as? String)
                DispatchQueue.main.async { finish(supported) }
            }
        }
    }

    // Normal tab/document switches feel instant (120 ms), while rapid title
    // bursts (3+ events or repeated updates within 3 s) automatically back off
    // to 3 s so busy terminals and browsers stay near zero CPU.
    func titleChanged(_ element: AXUIElement, pid: pid_t) {
        guard let entry = entries[pid],
            let window = entry.windows.first(where: { CFEqual($0.element, element) })
        else { return }
        if let batch = entry.titles {
            batch.elements.insert(window.element)
            batch.events += 1
            if !batch.delayed && batch.events >= 3 {
                batch.delayed = true
                let remaining = max(0.05, 3.0 - (ProcessInfo.processInfo.systemUptime - batch.startedAt))
                scheduleTitles(entry, delay: remaining)
            }
            return
        }
        let batch = TitleBatch()
        batch.elements.insert(window.element)
        batch.events = 1
        let cooling = ProcessInfo.processInfo.systemUptime - entry.lastTitleRead < 3.0
        batch.delayed = cooling
        entry.titles = batch
        scheduleTitles(entry, delay: cooling ? 3.0 : 0.12)
    }

    // Dropping the batch on a full refresh invalidates the timer and any late result.
    private func scheduleTitles(_ entry: Entry, delay: TimeInterval = 3.0) {
        guard let batch = entry.titles else { return }
        batch.work?.cancel()
        let work = DispatchWorkItem { [weak self, weak entry, weak batch] in
            guard let self, let entry, let batch, entry.titles === batch else { return }
            if entry.reading {
                self.scheduleTitles(entry, delay: batch.delayed ? 3.0 : 0.12)
            } else {
                self.readTitles(batch, for: entry)
            }
        }
        batch.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func readTitles(_ batch: TitleBatch, for entry: Entry) {
        let elements = Array(batch.elements)
        batch.elements.removeAll()
        batch.events = 0
        let finish: ([AXUIElement: String]) -> Void = { [weak self, weak entry, weak batch] values in
            guard let self, let entry, let batch, entry.titles === batch else { return }
            entry.lastTitleRead = ProcessInfo.processInfo.systemUptime
            for i in entry.windows.indices {
                let window = entry.windows[i]
                guard let value = values[window.element] else { continue }
                let title = Windows.title(value, fallback: window.appName)
                if title != window.title {
                    entry.windows[i].title = title
                    self.publish()
                }
            }
            // Notifications arriving during the read belong to the next batch.
            if batch.elements.isEmpty {
                entry.titles = nil
            } else {
                batch.delayed = true
                self.scheduleTitles(entry, delay: 3.0)
            }
        }
        if let fetchTitles {
            fetchTitles(elements, finish)
            return
        }
        // Slow title providers must not occupy workers needed for opens and closes.
        titleReads.addOperation { [weak batch] in
            autoreleasepool {
                var values: [AXUIElement: String] = [:]
                for element in elements {
                    guard batch != nil else { return }
                    values[element] = Windows.readTitle(element)
                }
                DispatchQueue.main.async { [values] in finish(values) }
            }
        }
    }

    // Switching between already-known windows of the active app needs zero AX IPC.
    func focusedChanged(_ element: AXUIElement, pid: pid_t) {
        guard let entry = entries[pid] else { return }
        guard entry.app.active, entry.opening.isEmpty, !entry.reading,
            entry.windows.contains(where: { CFEqual($0.element, element) })
        else {
            query(entry)
            return
        }
        var updated = false
        for i in entry.windows.indices {
            let isFocused = CFEqual(entry.windows[i].element, element)
            if entry.windows[i].focused != isFocused {
                entry.windows[i].focused = isFocused
                updated = true
            }
        }
        if updated { publish() }
    }

    func destroyed(_ element: AXUIElement, pid: pid_t) {
        guard let entry = entries[pid] else { return }
        if let index = entry.opening.firstIndex(where: { CFEqual($0.window.element, element) }) {
            entry.opening.remove(at: index)
        } else if let index = entry.windows.firstIndex(where: { CFEqual($0.element, element) }) {
            entry.windows.remove(at: index)
        } else {
            return
        }
        entry.titles?.elements.remove(element)
        if entry.windows.isEmpty { entry.titles = nil }
        // Discard any result that was already in flight at destruction time.
        if entry.reading {
            entry.stale = true
            entry.pending = true
        }
        publish()
    }

    func scan(_ apps: [Application], full: Bool, changed: Set<pid_t>) {
        if apps.isEmpty && full { publish() }
        order = apps.map(\.pid)
        let live = Set(order)
        for pid in entries.keys where !live.contains(pid) { remove(pid) }
        for app in apps {
            let previous = entries[app.pid]
            let entry = previous ?? Entry(app)
            if full && entry.observer == nil { entry.retries = 0 }
            let wasActive = entry.app.active
            let needed = previous == nil || full || changed.contains(app.pid) || app.active != wasActive
            entry.app = app
            entries[app.pid] = entry
            // An observed app that just lost focus needs no AX IPC to clear its highlight.
            if needed, previous != nil, !full, !changed.contains(app.pid),
                entry.observer != nil, wasActive, !app.active
            {
                var updated = false
                for i in entry.windows.indices where entry.windows[i].focused {
                    entry.windows[i].focused = false
                    updated = true
                }
                if updated { publish() }
                continue
            }
            if needed { query(entry) }
        }
    }

    private func query(_ entry: Entry, retryDetails: Bool = true) {
        entry.detailRetry?.cancel()
        entry.detailRetry = nil
        entry.titles = nil
        guard !entry.reading else {
            entry.pending = true
            return
        }
        entry.reading = true
        let app = entry.app
        let checking = entry.opening.map(\.window)
        let completion: ([Window]?) -> Void = { [weak self, weak entry] result in
            guard let self, let entry, self.entries[app.pid] === entry else { return }
            entry.reading = false
            if let result, !entry.stale {
                entry.windows = result
                self.fresh.insert(app.pid)
                self.publish()
            }
            if !entry.opening.isEmpty && !entry.stale {
                // A read started after creation is authoritative even when it fails.
                // Keep later arrivals only if this read did not already find them.
                entry.opening.removeAll { candidate in
                    checking.contains(where: { $0.matches(candidate.window) })
                        || entry.windows.contains(where: { $0.matches(candidate.window) })
                }
                self.publish()
            }
            entry.stale = false
            if entry.pending || !entry.opening.isEmpty {
                entry.pending = false
                self.query(entry)
            }
        }
        if let fetch {
            fetch(app, completion)
            return
        }
        if entry.observer == nil && !entry.subscribing {
            entry.subscribing = true
            subscriptions.async { [weak self, weak entry] in
                guard entry != nil else { return }
                let observer = Self.watch(app.pid)
                DispatchQueue.main.async { [weak self, weak entry] in
                    guard let self, let entry, self.entries[app.pid] === entry else { return }
                    entry.subscribing = false
                    entry.observer = observer
                    if let observer {
                        CFRunLoopAddSource(
                            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                        // Cover any changes between the initial read and registration.
                        self.query(entry)
                    } else {
                        let delays = [0.2, 0.8, 2.0, 4.0, 8.0]
                        if entry.retries < delays.count {
                            let delay = delays[entry.retries]
                            entry.retries += 1
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak entry] in
                                guard let self, let entry, self.entries[app.pid] === entry,
                                    entry.observer == nil, !entry.subscribing
                                else { return }
                                self.query(entry)
                            }
                        }
                    }
                }
            }
        }
        let previous = entry.windows
        reads.addOperation { [weak self, weak entry] in
            autoreleasepool {
                let result = Windows.read(app, previous: previous)
                DispatchQueue.main.async { [weak self, weak entry] in
                    completion(result?.windows)
                    // A newer refresh supersedes this retry. Never poll a hung app.
                    guard retryDetails, result?.incomplete == true, let self, let entry,
                        self.entries[app.pid] === entry, !entry.reading
                    else { return }
                    let retry = DispatchWorkItem { [weak self, weak entry] in
                        guard let entry else { return }
                        self?.query(entry, retryDetails: false)
                    }
                    entry.detailRetry = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: retry)
                }
            }
        }
    }

    private func publish() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            let changed = self.fresh
            self.fresh.removeAll()
            self.onChange?(
                self.order.flatMap { pid -> [Window] in
                    guard let entry = self.entries[pid] else { return [] }
                    guard !entry.opening.isEmpty else { return entry.windows }
                    return entry.windows + entry.opening.compactMap { $0.supported ? $0.window : nil }
                }, changed)
        }
    }
    private static func watch(_ pid: pid_t) -> AXObserver? {
        var result: AXObserver?
        let status = AXObserverCreate(
            pid,
            { _, element, notification, context in
                // A destroyed AX element can no longer resolve its owning PID.
                guard let context else { return }
                let owner = pid_t(Int(bitPattern: context))
                MainActor.assumeIsolated {
                    (NSApp.delegate as? App)?.windowChanged(
                        owner, element: element, notification: notification as String)
                }
            }, &result)
        guard status == .success, let observer = result else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let core = [
            kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
            kAXUIElementDestroyedNotification,
        ]
        let extra = [
            kAXMainWindowChangedNotification,
            kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification, kAXWindowResizedNotification, kAXWindowMovedNotification,
        ]
        var subscribedCore = 0
        for event in core {
            let code = AXObserverAddNotification(
                observer, root, event as CFString, UnsafeMutableRawPointer(bitPattern: Int(pid)))
            if code == .cannotComplete { return nil }
            if code == .success || code == .notificationAlreadyRegistered { subscribedCore += 1 }
        }
        guard subscribedCore > 0 else { return nil }
        for event in extra {
            _ = AXObserverAddNotification(
                observer, root, event as CFString, UnsafeMutableRawPointer(bitPattern: Int(pid)))
        }
        return observer
    }
}
