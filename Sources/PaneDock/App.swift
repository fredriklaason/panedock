import AppKit

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var status: NSStatusItem!
    private var windows: [Window] = []
    private var bars: [Bar] = []
    private var permissionTimer: Timer?
    private var applications: [pid_t: Application] = [:]
    private var bundleIDs: [pid_t: String] = [:]
    private var activity = AppActivity()
    private var launchDates: [pid_t: Date] = [:]
    private var arrangement: AppArrangement?
    private var orderByPosition = !UserDefaults.standard.bool(forKey: "manualWindowOrder")
    private var customOrder = CustomOrder(
        saved: UserDefaults.standard.stringArray(forKey: "customAppOrder") ?? [])
    private var appOrder = AppOrder(preference: UserDefaults.standard.string(forKey: "appOrder"))
    private var setup: NSWindow?
    private var scheduled = false
    private var dirty = Set<pid_t>()
    private var needsFullScan = false
    private let fitting = DispatchQueue(label: "PaneDock.fitting", qos: .userInitiated)
    private let monitor = WindowMonitor()
    private let fitter = WindowFitter()
    private var resizeWork: DispatchWorkItem?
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
    private let focusQueue = DispatchQueue(label: "PaneDock.focus", qos: .userInitiated)
    private let preferences = UserDefaults.standard
    private var compact: Bool { preferences.bool(forKey: "iconsOnly") }
    private var allDisplays: Bool { preferences.bool(forKey: "allDisplays") }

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
            NSWorkspace.didWakeNotification,
        ] {
            space.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(layoutChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        trusted = AXIsProcessTrusted()
        if !trusted || !hidesDock { dock.setHidden(false) }
        configurePermissionCheck()
        refresh()
        if !trusted { showSetup() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        dock.setHidden(false)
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
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let app {
            switch note.name {
            case NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification:
                applications[app.processIdentifier] = nil
                // Hidden apps keep their running marker even though their windows leave the bar.
                if note.name == NSWorkspace.didTerminateApplicationNotification {
                    bundleIDs[app.processIdentifier] = nil
                    launchDates[app.processIdentifier] = nil
                }
                updateActivity()
                trimIcons()
                monitor.remove(app.processIdentifier)
                return
            case NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didUnhideApplicationNotification:
                followLaunch(app)
                return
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
            monitor.destroyed(element, pid: pid)
            return
        }
        if notification == kAXTitleChangedNotification {
            monitor.titleChanged(element, pid: pid)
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
        guard !hidden, !terminating else { return }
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
            add("Show on All Displays", #selector(toggleDisplays), checked: allDisplays)
            if windows.isEmpty && !hidden { add("No windows available", nil) }
        } else {
            add("Set Up Accessibility…", #selector(showSetup))
        }
        menu.addItem(.separator())
        add("Quit PaneDock", #selector(quit), key: "q")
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
        guard let current = arrangement?.icons,
            customOrder.move(source, to: target, in: current, continuing: appOrder == .custom)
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
    @objc private func toggleDisplays() {
        preferences.set(!allDisplays, forKey: "allDisplays")
        layoutChanged()
    }
    @objc private func toggleBar() {
        hidden.toggle()
        if hidden { monitor.stop() }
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
            if allowed {
                setup?.close()
            } else {
                monitor.stop()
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
        if full {
            applications.removeAll()
            bundleIDs.removeAll()
            launchDates.removeAll()
            arrangement = nil
            candidates = NSWorkspace.shared.runningApplications
        } else {
            // An activation can also change the previous owner's focus.
            let previous = applications.values.filter(\.active).map(\.pid)
            candidates = changed.union(previous).compactMap { NSRunningApplication(processIdentifier: $0) }
        }
        for app in candidates {
            let pid = app.processIdentifier
            guard pid != getpid(), app.activationPolicy == .regular, !app.isTerminated
            else {
                applications[pid] = nil
                bundleIDs[pid] = nil
                launchDates[pid] = nil
                continue
            }
            applications[pid] =
                app.isHidden
                ? nil
                : Application(
                    pid: pid, name: app.localizedName ?? "Window", active: app.isActive,
                    bundleID: app.bundleIdentifier)
            if launchDates[pid] == nil { launchDates[pid] = app.launchDate ?? .distantPast }
            if bundleIDs[pid] != app.bundleIdentifier {
                bundleIDs[pid] = app.bundleIdentifier
                arrangement = nil
            }
        }
        updateActivity()
        trimIcons()
        monitor.scan(Array(applications.values), full: full, changed: changed)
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
        let running = Set(applications.keys)
        for bar in bars { bar.retainIcons(for: running) }
    }

    private func received(_ list: [Window], fresh: Set<pid_t>) {
        guard trusted, !hidden, !terminating else { return }
        let next = Windows.ordered(list, after: windows)
        // A move can change the click target without changing the title or focus.
        let layoutChanged = !windows.elementsEqual(next) {
            $0.matches($1) && (!orderByPosition || $0.frame == $1.frame)
        }
        let needsDisplay =
            bars.isEmpty || layoutChanged
            || !windows.elementsEqual(
                next,
                by: { a, b in
                    a.title == b.title && a.focused == b.focused
                        && a.minimized == b.minimized && a.isOpening == b.isOpening
                })
        if layoutChanged { arrangement = nil }
        // Keep current positions even when manual ordering is enabled.
        windows = next
        if needsDisplay { drawBars() }
        if NSEvent.pressedMouseButtons & 1 != 0 && !fresh.isEmpty {
            resizing.formUnion(fresh)
            deferResize()
        } else {
            let areas = workAreas
            fitting.async { self.fitter.update(list, areas: areas, fresh: fresh) }
        }
    }

    @objc private func drawBars() {
        guard !terminating else { return }
        let screens = displays
        if arrangement == nil {
            arrangement = AppArrangement(
                order: appOrder, windows: windows, pins: pins.apps, excluded: pins.excluded,
                bundleIDs: bundleIDs, launchDates: launchDates, custom: customOrder,
                screens: orderByPosition ? NSScreen.screens.map(\.frame) : [])
        }
        guard let arrangement else { return }
        let ordered = arrangement.windowIndices.map { windows[$0] }
        while bars.count > screens.count { bars.removeLast().hide() }
        for (index, screen) in screens.enumerated() {
            if index == bars.count {
                let bar = Bar()
                bar.pinStore = pins
                bar.updateActivity(activity)
                bar.close = { [weak self] in self?.close($0) }
                bar.launched = { [weak self] in self?.followLaunch($0) }
                bar.choose = { [weak self] in self?.focus($0) }
                bar.moveIcon = { [weak self] in self?.moveIcon($0, to: $1) }
                bar.redraw = { [weak self] in self?.drawBars() }
                bars.append(bar)
            }
            if hidden || !trusted {
                bars[index].hide()
            } else {
                bars[index].display(
                    ordered, screen: screen, compact: compact, atScreenEdge: hidesDock, pins: arrangement.pins,
                    windowsBeforePins: arrangement.windowsBeforePins, style: style, bundleIDs: bundleIDs)
            }
        }
        // Avoid restarting the Dock as the last window closes or Spaces change.
        if (!windows.isEmpty || !arrangement.pins.isEmpty) && !screens.isEmpty { hasShownWindows = true }
        dock.setHidden(hidesDock && trusted && !hidden && hasShownWindows)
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
        focusQueue.async {
            let selected = Windows.select(window)
            DispatchQueue.main.sync {
                if !selected || !Windows.activate(window.pid) {
                    NSSound.beep()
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
