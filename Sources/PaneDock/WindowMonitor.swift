import AppKit

// The cache and all completions run on main. AX calls run independently off
// main, with at most one read and one pending refresh per process.
final class WindowMonitor {
    typealias Fetch = (Application, @escaping ([Window]?) -> Void) -> Void
    private final class Entry {
        var app: Application
        var windows: [Window] = []
        var reading = false
        var pending = false
        var stale = false
        var subscribing = false
        var retries = 0
        var titleUpdate: DispatchWorkItem?
        var observer: AXObserver?
        init(_ app: Application) { self.app = app }

        deinit {
            if let observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            }
        }
    }

    private let reads = OperationQueue()
    private let subscriptions = DispatchQueue(label: "PaneDock.observers", qos: .utility)
    private let fetch: Fetch?
    private var entries: [pid_t: Entry] = [:]
    private var order: [pid_t] = []
    private var fresh = Set<pid_t>()
    private var scheduled = false
    var onChange: (([Window], Set<pid_t>) -> Void)?

    init(fetch: Fetch? = nil) {
        self.fetch = fetch
        reads.maxConcurrentOperationCount = 4
        reads.qualityOfService = .userInitiated
    }

    func stop() {
        reads.cancelAllOperations()
        order.removeAll()
        entries.removeAll()
        fresh.removeAll()
    }

    func remove(_ pid: pid_t) {
        if entries.removeValue(forKey: pid) != nil { publish() }
    }

    // AX already identifies the owner. Never enumerate running apps for a window event.
    func refresh(_ pid: pid_t) {
        if let entry = entries[pid] { query(entry) }
    }

    // Some browsers and terminals update their titles continuously. Coalesce only
    // this kind of event. A real window change also picks up the latest title.
    func titleChanged(_ element: AXUIElement, pid: pid_t) {
        guard let entry = entries[pid], entry.titleUpdate == nil,
            entry.windows.contains(where: { CFEqual($0.element, element) })
        else { return }
        let work = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry, self.entries[pid] === entry else { return }
            self.query(entry)
        }
        entry.titleUpdate = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func destroyed(_ element: AXUIElement, pid: pid_t) {
        guard let entry = entries[pid],
            let index = entry.windows.firstIndex(where: { CFEqual($0.element, element) })
        else { return }
        entry.windows.remove(at: index)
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
            let needed = previous == nil || full || changed.contains(app.pid) || app.active != entry.app.active
            entry.app = app
            entries[app.pid] = entry
            if needed { query(entry) }
        }
    }

    private func query(_ entry: Entry) {
        entry.titleUpdate?.cancel()
        entry.titleUpdate = nil
        guard !entry.reading else {
            entry.pending = true
            return
        }
        entry.reading = true
        let app = entry.app
        let completion: ([Window]?) -> Void = { [weak self, weak entry] result in
            guard let self, let entry, self.entries[app.pid] === entry else { return }
            entry.reading = false
            if let result, !entry.stale {
                entry.windows = result
                self.fresh.insert(app.pid)
                self.publish()
            }
            entry.stale = false
            if entry.pending {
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
                    guard let entry else { return }
                    entry.subscribing = false
                    entry.observer = observer
                    if let observer {
                        CFRunLoopAddSource(
                            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                        // Cover any changes between the initial read and registration.
                        self?.query(entry)
                    } else if entry.retries < 3 {
                        let delay = [0.2, 1.0, 4.0][entry.retries]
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
        reads.addOperation {
            let result = Windows.read(app)
            DispatchQueue.main.async { completion(result) }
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
            self.onChange?(self.order.flatMap { self.entries[$0]?.windows ?? [] }, changed)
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
        for event in [
            kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
            kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
            kAXUIElementDestroyedNotification, kAXTitleChangedNotification, kAXWindowResizedNotification,
            kAXWindowMovedNotification,
        ] {
            let code = AXObserverAddNotification(
                observer, root, event as CFString, UnsafeMutableRawPointer(bitPattern: Int(pid)))
            if code == .cannotComplete { return nil }
        }
        return observer
    }
}
