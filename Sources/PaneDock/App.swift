import AppKit
import Darwin
import ServiceManagement

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var status: NSStatusItem!
    private var windows: [Window] = []
    private var bars: [Bar] = []
    private var fullScreenBars = Set<Int>()
    private var permissionTimer: Timer?
    private var applications: [pid_t: Application] = [:]
    private var runningApps: [pid_t: PinnedApp] = [:]
    private var runningAppsObserver: NSKeyValueObservation?
    private let policyWatcher = AppPolicyWatcher()
    private var agentBundles: [String: Bool] = [:]
    private var bundleIDs: [pid_t: String] = [:]
    private var activity = AppActivity()
    private var launchDates: [pid_t: Date] = [:]
    private var arrangement: AppArrangement?
    private let iconCache = IconCache()
    private var orderByPosition = !UserDefaults.standard.bool(forKey: "manualWindowOrder")
    private var customOrder = CustomOrder(
        saved: UserDefaults.standard.stringArray(forKey: "customAppOrder") ?? [])
    private var appOrder = AppOrder(preference: UserDefaults.standard.string(forKey: "appOrder"))
    private var setup: NSWindow?
    private var scheduled = false
    private var dirty = Set<pid_t>()
    private var needsFullScan = false
    private let fitting = DispatchQueue(
        label: "PaneDock.fitting", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let monitor = WindowMonitor()
    private let fitter = WindowFitter()
    private let badges = DockBadges()
    private var resizeWork: DispatchWorkItem?
    private var reliefWork: DispatchWorkItem?
    private var resizing = Set<pid_t>()
    private let pins = PinStore()
    private var style: BarStyle {
        BarStyle(size: preferences.integer(forKey: "iconSize"), spacing: preferences.integer(forKey: "spacing"))
    }
    private var reservesSpace: Bool { !preferences.bool(forKey: "allowOverlap") }
    private var displays: [NSScreen] { allDisplays ? NSScreen.screens : Array(NSScreen.screens.prefix(1)) }
    private var workAreas: [WorkArea] {
        guard reservesSpace, let top = NSScreen.screens.first?.frame.maxY else { return [] }
        return displays.map {
            WorkArea(
                screen: $0.frame, visible: $0.visibleFrame, primaryTop: top, atScreenEdge: hidesDock,
                style: style)
        }
    }
    private let dock = SystemDock()
    private var terminating = false
    private var hasShownWindows = false
    private var hidesDock: Bool { !preferences.bool(forKey: "keepSystemDock") }
    private var trusted = false
    private var hidden = false
    private let focusQueue = DispatchQueue(
        label: "PaneDock.focus", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let preferences = UserDefaults.standard
    private var compact: Bool { preferences.bool(forKey: "iconsOnly") }
    private var allDisplays: Bool { preferences.bool(forKey: "allDisplays") }
    private var perDisplayWindows: Bool { preferences.bool(forKey: "perDisplayWindows") }
    private var glassBar: Bool { preferences.bool(forKey: "glassBar") }
    private var showBadges: Bool { !preferences.bool(forKey: "hideBadges") }
    private var clickToMinimize: Bool { preferences.bool(forKey: "clickToMinimize") }
    private var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    static func prepareLaunchEnvironment() {
        // NSWorkspace can pass our environment to pinned apps. An Electron-based
        // development tool may have started us in a Node helper environment.
        unsetenv("ELECTRON_RUN_AS_NODE")
    }

    @MainActor static func main() {
        prepareLaunchEnvironment()
        let app = NSApplication.shared
        let delegate = App()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        pins.onChange = { [weak self] in
            self?.arrangement = nil
            self?.drawBars()
        }
        monitor.onChange = { [weak self] windows, fresh in self?.received(windows, fresh: fresh) }
        badges.onChange = { [weak self] next in
            guard let self else { return }
            for bar in self.bars { bar.updateBadges(next) }
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(
            systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "PaneDock")
        status.button?.toolTip = "PaneDock"
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        let space = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didWakeNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
        ] {
            space.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(layoutChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Mac Catalyst apps (such as Messages) switch to BackgroundOnly immediately on quit
        // and only exit later, suppressing NSWorkspace.didTerminateApplicationNotification.
        // Observe each tracked app's activationPolicy for instant removal, and keep the
        // runningApplications observer as a fallback for unexpected exits.
        policyWatcher.onUnavailable = { [weak self] pid in
            guard let self, !self.terminating, self.isTracked(pid) else { return }
            if let app = self.policyWatcher.application(for: pid)
                ?? NSRunningApplication(processIdentifier: pid),
                app.activationPolicy == .regular, !app.isTerminated
            {
                return
            }
            self.removeTerminated(pid)
        }
        runningAppsObserver = NSWorkspace.shared.observe(\.runningApplications, options: [.old]) {
            [weak self] _, change in
            guard let removed = change.oldValue, !removed.isEmpty else { return }
            let pids = removed.map(\.processIdentifier)
            let handle = { [weak self] in
                guard let self else { return }
                for pid in pids where self.isTracked(pid) {
                    self.removeTerminated(pid)
                }
            }
            if Thread.isMainThread { handle() } else { DispatchQueue.main.async(execute: handle) }
        }
        trusted = AXIsProcessTrusted()
        if !trusted || !hidesDock { dock.setHidden(false) }
        configurePermissionCheck()
        updateBadgesActive()
        refresh()
        if !trusted { showSetup() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        runningAppsObserver?.invalidate()
        runningAppsObserver = nil
        policyWatcher.stop()
        badges.setActive(false)
        fitting.sync { self.fitter.restoreAll() }
        dock.setHidden(false)
    }

    private func updateBadgesActive() {
        badges.setActive(trusted && !hidden && !terminating && showBadges)
    }

    private func configurePermissionCheck() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        guard !trusted else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        permissionTimer?.tolerance = 0.2
    }

    @objc private func workspaceChanged(_ note: Notification) {
        switch note.name {
        case NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification:
            badges.setPaused(true)
            return
        case NSWorkspace.screensDidWakeNotification:
            badges.setPaused(false)
            return
        case NSWorkspace.didWakeNotification:
            badges.setPaused(false)
        default: break
        }
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let app {
            switch note.name {
            case NSWorkspace.didTerminateApplicationNotification:
                removeTerminated(app.processIdentifier)
                return
            case NSWorkspace.didHideApplicationNotification:
                let pid = app.processIdentifier
                applications[pid] = nil
                let removedWindows = windows.contains { $0.pid == pid }
                var needsRedraw = removedWindows
                if removedWindows {
                    windows.removeAll { $0.pid == pid }
                    arrangement = nil
                    let live = Set(windows.map(\.element))
                    fitting.async { self.fitter.prune(keeping: live) }
                }
                // Running apps without visible windows stay reachable until they terminate.
                if app.activationPolicy == .regular, pid != getpid() {
                    policyWatcher.track(app)
                    if runningApps[pid] == nil, let entry = windowlessEntry(for: app) {
                        runningApps[pid] = entry
                    }
                    arrangement = nil
                    needsRedraw = true
                }
                updateActivity()
                trimIcons()
                monitor.remove(pid)
                if needsRedraw { drawBars() }
                return
            case NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didUnhideApplicationNotification:
                let pid = app.processIdentifier
                if note.name == NSWorkspace.didLaunchApplicationNotification {
                    if app.activationPolicy == .regular, pid != getpid() {
                        policyWatcher.track(app)
                        if runningApps[pid] == nil, let entry = windowlessEntry(for: app) {
                            runningApps[pid] = entry
                            if launchDates[pid] == nil { launchDates[pid] = app.launchDate ?? Date() }
                            if let id = app.bundleIdentifier { bundleIDs[pid] = id }
                            arrangement = nil
                            updateActivity()
                            drawBars()
                        }
                    }
                    badges.scheduleRefresh()
                }
                followLaunch(app)
                return
            case NSWorkspace.didActivateApplicationNotification:
                badges.scheduleRefresh()
            default: break
            }
        }
        schedule(
            pid: app?.processIdentifier,
            full: note.name == NSWorkspace.activeSpaceDidChangeNotification
                || note.name == NSWorkspace.didWakeNotification)
    }

    // A launch notification can precede both the first window and the app's AX
    // service. Retry just this process until the first window has appeared.
    private func followLaunch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard app.activationPolicy == .regular else { return }
        schedule(pid: pid)
        for delay in [0.09, 0.3, 0.8, 1.8, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !app.isTerminated, !app.isHidden,
                    app.activationPolicy == .regular,
                    !self.windows.contains(where: { $0.pid == pid })
                else { return }
                self.schedule(pid: pid)
            }
        }
    }

    func windowChanged(_ pid: pid_t, element: AXUIElement, notification: String) {
        if notification == kAXWindowResizedNotification || notification == kAXWindowMovedNotification {
            // Wait for live resizes to settle and combine a move/resize pair.
            resizing.insert(pid)
            deferResize()
            return
        }
        if notification == kAXUIElementDestroyedNotification {
            if let app = policyWatcher.application(for: pid),
                app.activationPolicy != .regular || app.isTerminated
            {
                removeTerminated(pid)
                return
            }
            monitor.destroyed(element, pid: pid)
            return
        }
        if notification == kAXTitleChangedNotification {
            monitor.titleChanged(element, pid: pid)
            return
        }
        if notification == kAXFocusedWindowChangedNotification {
            monitor.focusedChanged(element, pid: pid)
            return
        }
        monitor.refresh(pid, created: notification == kAXWindowCreatedNotification ? element : nil)
    }

    private func deferResize() {
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishResize() }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
    }

    private func finishResize() {
        guard !hidden, !terminating else {
            resizing.removeAll()
            return
        }
        if NSEvent.pressedMouseButtons & 1 != 0 {
            deferResize()
            return
        }
        for pid in resizing { monitor.refresh(pid) }
        resizing.removeAll()
    }

    private func schedule(pid: pid_t? = nil, full: Bool = false) {
        guard !hidden, !terminating else { return }
        if let pid { dirty.insert(pid) }
        needsFullScan = needsFullScan || full
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.scan()
        }
    }

    @objc private func refresh() { schedule(full: true) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if trusted {
            hidden = false
            drawBars()
            refresh()
        } else {
            showSetup()
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ name: String, _ action: Selector?, checked: Bool = false, key: String = "") {
            let item = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            item.target = self
            item.state = checked ? .on : .off
        }
        add("PaneDock", nil)
        menu.addItem(.separator())
        if trusted {
            add(hidden ? "Show Window Bar" : "Hide Window Bar", #selector(toggleBar))
            if !hidden { add("Refresh Windows", #selector(refresh)) }
            add("Hide macOS Dock", #selector(toggleDock), checked: hidesDock)
            add("Reserve Space for Maximized Windows", #selector(toggleReserve), checked: reservesSpace)
            menu.addItem(.separator())
            func submenu(_ title: String) -> NSMenu {
                let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: title)
                item.submenu = sub
                return sub
            }
            func option(_ sub: NSMenu, _ name: String, _ action: Selector, _ value: Any, _ selected: Bool) {
                let entry = sub.addItem(withTitle: name, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = value
                entry.state = selected ? .on : .off
            }
            let order = submenu("App Order")
            for mode in AppOrder.allCases {
                option(order, mode.title, #selector(changeOrder(_:)), mode.rawValue, mode == appOrder)
            }
            add("Order Windows by Position", #selector(togglePositionOrder), checked: orderByPosition)
            let sizes = submenu("Icon Size")
            for size in BarStyle.sizes {
                let name = size == 36 ? "36 pt (Default)" : "\(size) pt"
                option(sizes, name, #selector(changeSize(_:)), size, CGFloat(size) == style.icon)
            }
            let spacing = submenu("Spacing")
            for (gap, name) in zip(BarStyle.gaps, ["Tight", "Standard", "Roomy"]) {
                option(spacing, name, #selector(changeSpacing(_:)), gap, CGFloat(gap) == style.gap)
            }
            if !pins.apps.isEmpty {
                let launchers = submenu("Pinned Apps")
                for pin in pins.apps {
                    option(launchers, pin.name, #selector(togglePin(_:)), pin, pins.isPinned(pin.id))
                }
            }
            add("Icons Only", #selector(toggleIcons), checked: compact)
            add("Frosted Glass", #selector(toggleGlass), checked: glassBar)
            add("Show Notification Badges", #selector(toggleBadges), checked: showBadges)
            add("Click Active Window to Minimize", #selector(toggleClickToMinimize), checked: clickToMinimize)
            add("Show on All Displays", #selector(toggleDisplays), checked: allDisplays)
            if allDisplays {
                add("Show Each Display’s Windows", #selector(togglePerDisplay), checked: perDisplayWindows)
            }
            add("Launch at Login", #selector(toggleLoginItem), checked: launchesAtLogin)
            if windows.isEmpty && !hidden { add("No windows available", nil) }
        } else {
            add("Set Up Accessibility…", #selector(showSetup))
        }
        menu.addItem(.separator())
        add("Quit PaneDock", #selector(quit), key: "q")
    }

    func menuDidClose(_ menu: NSMenu) {
        scheduleMemoryRelief(after: 2.5)
    }

    private func scheduleMemoryRelief(after delay: TimeInterval) {
        reliefWork?.cancel()
        let work = DispatchWorkItem {
            DispatchQueue.global(qos: .utility).async {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        reliefWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func togglePositionOrder() {
        orderByPosition.toggle()
        preferences.set(!orderByPosition, forKey: "manualWindowOrder")
        arrangement = nil
        drawBars()
    }

    @objc private func layoutChanged() {
        arrangement = nil
        drawBars()
        refresh()
    }

    @objc private func changeOrder(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let mode = AppOrder(rawValue: value),
            mode != appOrder
        else { return }
        appOrder = mode
        preferences.set(value, forKey: "appOrder")
        arrangement = nil
        for bar in bars { bar.resetPage() }
        drawBars()
    }

    private func moveIcon(_ source: IconSlot, to target: IconSlot) {
        guard let current = arrangement?.icons else { return }
        // With spatial ordering on, dragging a window only past its own siblings
        // would immediately snap back; ignore it rather than switching to Custom.
        if orderByPosition, source.app == target.app,
            let from = current.firstIndex(of: source), let to = current.firstIndex(of: target)
        {
            let range = min(from, to)...max(from, to)
            if current[range].allSatisfy({ $0.app == source.app }) { return }
        }
        guard customOrder.move(source, to: target, in: current, continuing: appOrder == .custom)
        else { return }
        appOrder = .custom
        preferences.set(customOrder.saved, forKey: "customAppOrder")
        preferences.set(appOrder.rawValue, forKey: "appOrder")
        arrangement = nil
        drawBars()
    }

    @objc private func changeSize(_ item: NSMenuItem) {
        preferences.set(item.representedObject, forKey: "iconSize")
        layoutChanged()
    }
    @objc private func changeSpacing(_ item: NSMenuItem) {
        preferences.set(item.representedObject, forKey: "spacing")
        drawBars()
    }
    @objc private func togglePin(_ item: NSMenuItem) {
        guard let pin = item.representedObject as? PinnedApp else { return }
        pins.setPinned(item.state != .on, app: pin)
    }
    @objc private func toggleReserve() {
        preferences.set(reservesSpace, forKey: "allowOverlap")
        refresh()
    }
    @objc private func toggleDock() {
        preferences.set(hidesDock, forKey: "keepSystemDock")
        layoutChanged()
    }
    @objc private func toggleIcons() {
        preferences.set(!compact, forKey: "iconsOnly")
        drawBars()
    }
    @objc private func toggleGlass() {
        preferences.set(!glassBar, forKey: "glassBar")
        drawBars()
    }
    @objc private func toggleBadges() {
        preferences.set(showBadges, forKey: "hideBadges")
        updateBadgesActive()
    }
    @objc private func toggleClickToMinimize() {
        preferences.set(!clickToMinimize, forKey: "clickToMinimize")
    }
    @objc private func toggleDisplays() {
        preferences.set(!allDisplays, forKey: "allDisplays")
        layoutChanged()
    }
    @objc private func togglePerDisplay() {
        preferences.set(!perDisplayWindows, forKey: "perDisplayWindows")
        drawBars()
    }
    @objc private func toggleLoginItem() {
        do {
            if launchesAtLogin {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
    }
    @objc private func toggleBar() {
        hidden.toggle()
        if hidden {
            monitor.stop()
            policyWatcher.stop()
            resizing.removeAll()
            fitting.async { self.fitter.restoreAll() }
        }
        updateBadgesActive()
        drawBars()
        refresh()
    }

    private func scan() {
        guard !hidden, !terminating else { return }
        let allowed = AXIsProcessTrusted()
        if allowed != trusted {
            needsFullScan = true
            trusted = allowed
            configurePermissionCheck()
            updateBadgesActive()
            if allowed {
                setup?.close()
            } else {
                monitor.stop()
                policyWatcher.stop()
                windows = []
                arrangement = nil
                drawBars()
                showSetup()
            }
        }
        guard trusted else { return }
        let changed = dirty
        dirty.removeAll()
        let full = needsFullScan
        needsFullScan = false
        let candidates: [NSRunningApplication]
        var layoutDirty = false
        if full {
            applications.removeAll()
            runningApps.removeAll()
            bundleIDs.removeAll()
            launchDates.removeAll()
            arrangement = nil
            candidates = NSWorkspace.shared.runningApplications
        } else {
            // An activation can also change the previous owner's focus, and a Catalyst
            // app can switch to BackgroundOnly before exiting.
            let previous = applications.values.filter(\.active).map(\.pid)
            let inspect = changed.union(previous).union(runningApps.keys)
            var found: [NSRunningApplication] = []
            found.reserveCapacity(inspect.count)
            for pid in inspect {
                if let app = NSRunningApplication(processIdentifier: pid) {
                    found.append(app)
                } else if removeTerminated(pid, redraw: false) {
                    layoutDirty = true
                }
            }
            candidates = found
        }
        for app in candidates {
            let pid = app.processIdentifier
            guard pid != getpid(), app.activationPolicy == .regular, !app.isTerminated
            else {
                if removeTerminated(pid, redraw: false) { layoutDirty = true }
                continue
            }
            policyWatcher.track(app)
            applications[pid] =
                app.isHidden
                ? nil
                : Application(
                    pid: pid, name: app.localizedName ?? "Window", active: app.isActive,
                    bundleID: app.bundleIdentifier)
            if runningApps[pid] == nil, let entry = windowlessEntry(for: app) {
                runningApps[pid] = entry
                arrangement = nil
                layoutDirty = true
            }
            if launchDates[pid] == nil { launchDates[pid] = app.launchDate ?? .distantPast }
            if bundleIDs[pid] != app.bundleIdentifier {
                bundleIDs[pid] = app.bundleIdentifier
                arrangement = nil
                layoutDirty = true
            }
        }
        updateActivity()
        if full {
            policyWatcher.retain(
                pids: Set(applications.keys).union(runningApps.keys).union(bundleIDs.keys))
            trimIcons()
            badges.seed(pins: pins.apps, running: candidates)
            badges.scheduleRefresh(after: 0.4)
            scheduleMemoryRelief(after: 4.0)
        }
        monitor.scan(Array(applications.values), full: full, changed: changed)
        if layoutDirty { drawBars() }
    }

    private func isTracked(_ pid: pid_t) -> Bool {
        runningApps[pid] != nil || applications[pid] != nil || bundleIDs[pid] != nil
            || windows.contains { $0.pid == pid }
    }

    // Drop this process's windows synchronously before clearing bundleIDs or
    // redrawing; monitor.remove(pid) publishes asynchronously and a stale window
    // without a bundle ID would briefly duplicate a pinned launcher for one frame.
    @discardableResult
    private func removeTerminated(_ pid: pid_t, redraw: Bool = true) -> Bool {
        policyWatcher.untrack(pid)
        applications[pid] = nil
        let removedWindows = windows.contains { $0.pid == pid }
        if removedWindows {
            windows.removeAll { $0.pid == pid }
            arrangement = nil
            let live = Set(windows.map(\.element))
            fitting.async { self.fitter.prune(keeping: live) }
        }
        bundleIDs[pid] = nil
        launchDates[pid] = nil
        let removedRunning = runningApps.removeValue(forKey: pid) != nil
        if removedRunning { arrangement = nil }
        let changed = removedWindows || removedRunning
        if redraw {
            badges.scheduleRefresh()
            updateActivity()
            trimIcons()
            monitor.remove(pid)
            if changed { drawBars() }
        }
        return changed
    }

    // Workspace events also cover apps that have no AX windows to publish.
    private func updateActivity() {
        let active = applications.values.first(where: \.active)
        let next = AppActivity(running: Set(bundleIDs.values), active: active.flatMap { bundleIDs[$0.pid] })
        guard next != activity else { return }
        activity = next
        for bar in bars { bar.updateActivity(next) }
    }

    private func trimIcons() {
        var keepBundles = Set(bundleIDs.values)
        for pin in pins.apps where !pins.excluded.contains(pin.id) { keepBundles.insert(pin.id) }
        for running in runningApps.values { keepBundles.insert(running.id) }
        iconCache.retain(pids: Set(applications.keys), bundleIDs: keepBundles)
    }

    private func windowlessEntry(for app: NSRunningApplication) -> PinnedApp? {
        guard let entry = PinnedApp.from(app) else { return nil }
        let isAgent: Bool
        if let cached = agentBundles[entry.id] {
            isAgent = cached
        } else {
            isAgent = PinnedApp.isBackgroundAgent(bundleID: entry.id, bundleURL: entry.url)
            agentBundles[entry.id] = isAgent
        }
        return isAgent ? nil : entry
    }

    private func runningAppEntries() -> [AppArrangement.RunningApp] {
        runningApps.map { pid, app in
            AppArrangement.RunningApp(app: app, pid: pid, launchDate: launchDates[pid] ?? .distantPast)
        }
    }

    private func makeArrangement(for list: [Window], includePins: Bool = true) -> AppArrangement {
        AppArrangement(
            order: appOrder, windows: list, pins: includePins ? pins.apps : [],
            excluded: pins.excluded, bundleIDs: bundleIDs, launchDates: launchDates, custom: customOrder,
            screens: orderByPosition ? NSScreen.screens.map(\.frame) : [],
            runningApps: includePins ? runningAppEntries() : [])
    }

    private static func axRect(for screen: NSScreen, primaryTop: CGFloat) -> CGRect {
        let f = screen.frame
        return CGRect(x: f.minX, y: primaryTop - f.maxY, width: f.width, height: f.height)
    }

    private func hasFullScreenWindow(on screen: NSScreen, primaryTop: CGFloat) -> Bool {
        let display = Self.axRect(for: screen, primaryTop: primaryTop)
        return windows.contains { window in
            guard !window.minimized, let frame = window.frame else { return false }
            let overlap = display.intersection(frame)
            guard !overlap.isNull, overlap.width * overlap.height > 0 else { return false }
            if window.fullScreen { return true }
            return window.focused
                && abs(frame.minX - display.minX) <= 4
                && abs(frame.minY - display.minY) <= 4
                && abs(frame.width - display.width) <= 4
                && abs(frame.height - display.height) <= 4
        }
    }

    private func windowsOwned(by screen: NSScreen, among allScreens: [NSScreen], primaryTop: CGFloat) -> [Window] {
        let axScreens = allScreens.map { Self.axRect(for: $0, primaryTop: primaryTop) }
        guard let targetIndex = allScreens.firstIndex(of: screen) else { return windows }
        return windows.filter { window in
            guard let frame = window.frame else { return targetIndex == 0 }
            var best = 0
            var largest: CGFloat = 0
            for (index, display) in axScreens.enumerated() {
                let overlap = display.intersection(frame)
                guard !overlap.isNull else { continue }
                let area = overlap.width * overlap.height
                if area > largest {
                    largest = area
                    best = index
                }
            }
            return best == targetIndex
        }
    }

    private func received(_ list: [Window], fresh: Set<pid_t>) {
        guard trusted, !hidden, !terminating else { return }
        let next = Windows.ordered(list, after: windows)
        let sameElements = windows.elementsEqual(next, by: { $0.matches($1) })
        let framesChanged = !sameElements || !windows.elementsEqual(next, by: { $0.frame == $1.frame })
        let detailsChanged =
            !sameElements
            || !windows.elementsEqual(
                next,
                by: { a, b in
                    a.title == b.title && a.focused == b.focused
                        && a.minimized == b.minimized && a.isOpening == b.isOpening
                        && a.fullScreen == b.fullScreen
                })
        windows = next
        var orderChanged = !sameElements
        if !sameElements {
            arrangement = nil
        } else if framesChanged && orderByPosition {
            let updated = makeArrangement(for: windows)
            if updated.windowIndices != arrangement?.windowIndices {
                arrangement = updated
                orderChanged = true
            }
        }
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let fullScreenChanged =
            framesChanged
            && displays.enumerated().contains { index, screen in
                hasFullScreenWindow(on: screen, primaryTop: primaryTop) != fullScreenBars.contains(index)
            }
        let needsDisplay =
            bars.isEmpty || orderChanged || detailsChanged || fullScreenChanged
            || (framesChanged && perDisplayWindows && allDisplays)
        if needsDisplay { drawBars() }
        if NSEvent.pressedMouseButtons & 1 != 0 && !fresh.isEmpty {
            resizing.formUnion(fresh)
            deferResize()
        } else if !fresh.isEmpty {
            let areas = workAreas
            fitting.async { self.fitter.update(list, areas: areas, fresh: fresh) }
        } else if !sameElements {
            let live = Set(list.map(\.element))
            fitting.async { self.fitter.prune(keeping: live) }
        }
    }

    @objc private func drawBars() {
        guard !terminating else { return }
        let screens = displays
        let allScreens = NSScreen.screens
        let primaryTop = allScreens.first?.frame.maxY ?? 0
        if arrangement == nil {
            arrangement = makeArrangement(for: windows)
        }
        guard let arrangement else { return }
        let ordered = arrangement.windowIndices.map { windows[$0] }
        while bars.count > screens.count { bars.removeLast().hide() }
        fullScreenBars.removeAll()
        for (index, screen) in screens.enumerated() {
            if index == bars.count {
                let bar = Bar(iconCache: iconCache)
                bar.pinStore = pins
                bar.updateActivity(activity)
                bar.updateBadges(badges.values)
                bar.close = { [weak self] in self?.close($0) }
                bar.minimize = { [weak self] in self?.minimize($0) }
                bar.newWindow = { [weak self] in self?.openNewWindow(for: $0) }
                bar.launched = { [weak self] in self?.followLaunch($0) }
                bar.choose = { [weak self] in self?.focus($0) }
                bar.moveIcon = { [weak self] in self?.moveIcon($0, to: $1) }
                bar.redraw = { [weak self] in self?.drawBars() }
                bars.append(bar)
            }
            let isFullScreen = hasFullScreenWindow(on: screen, primaryTop: primaryTop)
            if isFullScreen { fullScreenBars.insert(index) }
            if hidden || !trusted || isFullScreen {
                bars[index].hide()
            } else if allDisplays && perDisplayWindows && screens.count > 1 {
                let scoped = windowsOwned(by: screen, among: allScreens, primaryTop: primaryTop)
                let plan = makeArrangement(for: scoped, includePins: index == 0)
                bars[index].display(
                    plan.windowIndices.map { scoped[$0] }, screen: screen, compact: compact,
                    atScreenEdge: hidesDock, pins: plan.pins, windowsBeforePins: plan.windowsBeforePins,
                    style: style, bundleIDs: bundleIDs, glass: glassBar)
            } else {
                bars[index].display(
                    ordered, screen: screen, compact: compact, atScreenEdge: hidesDock, pins: arrangement.pins,
                    windowsBeforePins: arrangement.windowsBeforePins, style: style, bundleIDs: bundleIDs,
                    glass: glassBar)
            }
        }
        // Avoid restarting the Dock as the last window closes or Spaces change.
        if (!windows.isEmpty || !arrangement.pins.isEmpty) && !screens.isEmpty { hasShownWindows = true }
        dock.setHidden(hidesDock && trusted && !hidden && hasShownWindows)
    }

    private func minimize(_ window: Window) {
        focusQueue.async {
            let accepted = Windows.minimize(window)
            DispatchQueue.main.async {
                if !accepted { NSSound.beep() }
                self.schedule(pid: window.pid)
            }
        }
    }

    private func openNewWindow(for pid: pid_t) {
        focusQueue.async {
            let opened = Windows.openNewWindow(for: pid)
            DispatchQueue.main.async {
                if !opened { NSSound.beep() }
                _ = Windows.activate(pid)
                self.schedule(pid: pid)
            }
        }
    }

    private func close(_ window: Window) {
        focusQueue.async {
            let accepted = Windows.close(window)
            DispatchQueue.main.async {
                if !accepted { NSSound.beep() }
                self.schedule(pid: window.pid)
                if accepted {
                    for delay in [0.12, 0.45] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            guard self.windows.contains(where: { $0.matches(window) }) else { return }
                            self.schedule(pid: window.pid)
                        }
                    }
                }
            }
        }
    }

    private func focus(_ window: Window) {
        if clickToMinimize, window.focused, !window.minimized,
            applications[window.pid]?.active == true
        {
            minimize(window)
            return
        }
        focusQueue.async {
            let selected = Windows.select(window)
            DispatchQueue.main.async {
                if !selected || !Windows.activate(window.pid) {
                    NSSound.beep()
                } else {
                    // Move the active mint indicator immediately after confirmed
                    // activation without waiting for sibling AX reads to finish.
                    var updated = false
                    for i in self.windows.indices {
                        let nextFocused = self.windows[i].matches(window)
                        if self.windows[i].focused != nextFocused {
                            self.windows[i].focused = nextFocused
                            updated = true
                        }
                    }
                    if updated { self.drawBars() }
                }
                self.schedule(pid: window.pid)
            }
        }
    }

    @objc private func showSetup() {
        if setup == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 410, height: 350),
                styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "PaneDock"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.frame = NSRect(x: 169, y: 257, width: 72, height: 72)
            window.contentView?.addSubview(icon)
            func label(_ text: String, y: CGFloat, height: CGFloat, font: NSFont, color: NSColor) {
                let field = NSTextField(wrappingLabelWithString: text)
                field.frame = NSRect(x: 26, y: y, width: 358, height: height)
                field.alignment = .center
                field.font = font
                field.textColor = color
                window.contentView?.addSubview(field)
            }
            label(
                "One button per window", y: 222, height: 29, font: .systemFont(ofSize: 21, weight: .bold),
                color: .labelColor)
            label(
                "Turn on PaneDock in Accessibility so it can read window titles and bring the window you click to the front.",
                y: 158, height: 57, font: .systemFont(ofSize: 14), color: .secondaryLabelColor)
            let button = NSButton(
                title: "Open Accessibility Settings", target: self, action: #selector(openSettings))
            button.controlSize = .large
            button.bezelStyle = .rounded
            button.keyEquivalent = "\r"
            button.frame = NSRect(x: 75, y: 116, width: 260, height: 40)
            window.contentView?.addSubview(button)
            label(
                "Already enabled? Remove the old PaneDock entry with −, then drag this copy into Accessibility and turn it on.",
                y: 54, height: 49, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
            let reveal = NSButton(title: "Show This Copy in Finder", target: self, action: #selector(revealApp))
            reveal.bezelStyle = .rounded
            reveal.frame = NSRect(x: 85, y: 24, width: 240, height: 32)
            window.contentView?.addSubview(reveal)
            window.center()
            setup = window
        }
        NSApp.activate()
        setup?.makeKeyAndOrderFront(nil)
    }

    @objc private func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    @objc private func openSettings() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
}

// Observe activationPolicy and isTerminated on tracked regular apps so Mac Catalyst
// apps (such as Messages) that switch to BackgroundOnly before exiting disappear
// immediately instead of lingering until the process terminates.
// Retain each observed NSRunningApplication until its KVO tokens are invalidated;
// NSRunningApplication crashes on dealloc if any KVO observer is still attached.
final class AppPolicyWatcher {
    private final class Entry {
        let app: NSRunningApplication
        private var policy: NSKeyValueObservation?
        private var terminated: NSKeyValueObservation?

        init(_ app: NSRunningApplication, onUnavailable: @escaping (pid_t) -> Void) {
            self.app = app
            let pid = app.processIdentifier
            let notify = {
                // Always bounce asynchronously onto main so untracking/invalidating
                // never re-enters KVO delivery or deallocates the observed app inline.
                DispatchQueue.main.async { onUnavailable(pid) }
            }
            policy = app.observe(\.activationPolicy, options: [.new]) { app, _ in
                guard app.activationPolicy != .regular else { return }
                notify()
            }
            terminated = app.observe(\.isTerminated, options: [.new]) { app, _ in
                guard app.isTerminated else { return }
                notify()
            }
        }

        func invalidate() {
            policy?.invalidate()
            policy = nil
            terminated?.invalidate()
            terminated = nil
        }

        deinit { invalidate() }
    }

    private var entries: [pid_t: Entry] = [:]
    var onUnavailable: ((pid_t) -> Void)?

    func application(for pid: pid_t) -> NSRunningApplication? {
        entries[pid]?.app
    }

    func track(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        if let existing = entries[pid] {
            if existing.app.isEqual(app) { return }
            existing.invalidate()
            entries[pid] = nil
        }
        let entry = Entry(app) { [weak self] pid in
            self?.onUnavailable?(pid)
        }
        if app.activationPolicy != .regular || app.isTerminated {
            entry.invalidate()
            DispatchQueue.main.async { [weak self] in self?.onUnavailable?(pid) }
            return
        }
        entries[pid] = entry
    }

    func untrack(_ pid: pid_t) {
        entries.removeValue(forKey: pid)?.invalidate()
    }

    func retain(pids: Set<pid_t>) {
        for pid in Array(entries.keys) where !pids.contains(pid) {
            untrack(pid)
        }
    }

    func stop() {
        let active = entries
        entries.removeAll()
        for entry in active.values { entry.invalidate() }
    }

    deinit { stop() }
}
