import AppKit

private final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// A fixed surface needs no live sampling or blur of windows beneath the bar.
private final class Surface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 19, yRadius: 19)
        let top = NSColor(srgbRed: 0.195, green: 0.205, blue: 0.234, alpha: 0.99)
        let bottom = NSColor(srgbRed: 0.105, green: 0.112, blue: 0.135, alpha: 0.99)
        NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90)
        NSColor.white.withAlphaComponent(0.20).setStroke()
        path.stroke()
    }
}

struct AppActivity: Equatable {
    var running = Set<String>()
    var active: String?

    func indicator(for id: String) -> ActivityIndicator {
        if active == id { return .active }
        return running.contains(id) ? .running : .none
    }
}

enum ActivityIndicator: String {
    case none = ""
    case running = "Running"
    case open = "Open"
    case active = "Active"
    case minimized = "Minimized"

    init(window: Window) {
        self = window.minimized ? .minimized : window.focused ? .active : .open
    }
}

private final class Tile: NSButton {
    weak var bar: Bar?
    var slot: IconSlot? {
        didSet {
            if oldValue != nil && oldValue != slot { layer?.removeAnimation(forKey: "click") }
        }
    }
    var invoke: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    weak var label: HoverLabel?
    var hint: HoverText? {
        didSet {
            setAccessibilityLabel(hint?.description)
            if let hint { label?.update(self, text: hint) }
        }
    }
    private var item: Window?
    private var icon: NSImage?
    private var compact = false
    private var style = BarStyle()
    private var badge: Int?
    private var hover = false
    private var indicator = ActivityIndicator.none
    private var launching = false { didSet { needsDisplay = true } }
    private var launchReset: DispatchWorkItem?

    func updateLauncher(_ state: ActivityIndicator) {
        guard state != indicator else { return }
        indicator = state
        if let name = hint?.name {
            hint = HoverText(name: name, title: state == .none ? nil : state.rawValue)
        }
        launchReset?.cancel()
        launching = false
    }

    func launch(_ app: PinnedApp, started: @escaping (NSRunningApplication) -> Void) {
        guard !launching else { return }
        launching = true
        let reset = DispatchWorkItem { [weak self] in self?.launching = false }
        launchReset?.cancel()
        launchReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: reset)
        app.launch { [weak self] running in
            if let running { started(running) } else { self?.launching = false }
        }
    }
    private var tracking: NSTrackingArea?
    private static let mint = NSColor(srgbRed: 0.50, green: 0.92, blue: 0.84, alpha: 1)
    private static let style: NSParagraphStyle = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        return paragraph
    }()

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        target = self
        action = #selector(choose)
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc func choose() {
        label?.dismiss()
        // A fast click can start and finish between two display frames. Let the
        // compositor fade the press independently of the app's response.
        if slot != nil, let layer {
            let flash = CABasicAnimation(keyPath: "backgroundColor")
            flash.fromValue = NSColor(white: 1, alpha: 0.18).cgColor
            flash.toValue = NSColor(white: 1, alpha: 0).cgColor
            flash.duration = 0.22
            flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.cornerRadius = 12
            layer.add(flash, forKey: "click")
        }
        invoke?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        label?.dismiss()
        return contextMenu?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        showMenu(menu)
    }

    func showMenu(_ menu: NSMenu) {
        guard let bar = window, let screen = bar.screen else { return }
        menu.update()
        let center = bar.convertToScreen(convert(bounds, to: nil)).midX
        let point = TileMenu.anchor(
            center: center, barTop: bar.frame.maxY, size: menu.size,
            screen: screen.frame, rtl: NSApp.userInterfaceLayoutDirection == .rightToLeft)
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    override func mouseDown(with event: NSEvent) {
        label?.dismiss()
        if event.modifierFlags.contains(.control), contextMenu != nil {
            rightMouseDown(with: event)
        } else if let bar, bar.moveIcon != nil, slot != nil {
            bar.trackPress(self, event: event)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { label?.dismiss(self) }
        super.viewWillMove(toWindow: newWindow)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        if let hint { label?.enter(self, text: hint) }
        hover = true
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        label?.dismiss(self)
        hover = false
        needsDisplay = true
    }

    func recycle() {
        removeFromSuperview()
        slot = nil
        invoke = nil
        contextMenu = nil
        item = nil
        hint = nil
        icon = nil
        hover = false
    }

    func update(_ window: Window, compact: Bool, badge: Int?, icon: NSImage?, style: BarStyle) {
        if let item, item.matches(window), item.appName == window.appName,
            item.focused == window.focused, item.minimized == window.minimized,
            self.compact == compact, self.badge == badge, self.style == style, self.icon === icon
        {
            if item.title == window.title { return }
            if compact {
                // The title only appears in the hover label and accessibility text.
                self.item = window
                hint = HoverText(window: window, number: badge)
                return
            }
        }
        self.style = style
        item = window
        indicator = ActivityIndicator(window: window)
        setAccessibilityHelp(indicator.rawValue)
        self.compact = compact
        self.icon = icon
        self.badge = badge
        hint = HoverText(window: window, number: badge)
        needsDisplay = true
    }

    private func drawIndicator(at center: CGFloat) {
        let y = bounds.maxY - 3
        switch indicator {
        case .none:
            return
        case .open, .running:
            NSColor(white: 0.96, alpha: 0.94).setFill()
            NSBezierPath(ovalIn: NSRect(x: center - 2, y: y - 2, width: 4, height: 4)).fill()
        case .active:
            Self.mint.setFill()
            NSBezierPath(
                roundedRect: NSRect(x: center - 8, y: y - 1.5, width: 16, height: 3),
                xRadius: 1.5, yRadius: 1.5
            ).fill()
        case .minimized:
            NSColor(white: 0.68, alpha: 1).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: center - 4, y: y - 1, width: 8, height: 2),
                xRadius: 1, yRadius: 1
            ).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = indicator == .active
        let tint = active ? Self.mint : NSColor.white
        let fill: CGFloat =
            isHighlighted ? 0.26 : launching ? 0.18 : hover ? (active ? 0.21 : 0.11) : (active ? 0.14 : 0)
        if fill > 0 {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
            tint.withAlphaComponent(fill).setFill()
            path.fill()
            tint.withAlphaComponent(launching ? 0.48 : active ? 0.26 : 0.08).setStroke()
            path.stroke()
        }
        guard let item else {
            super.draw(dirtyRect)
            drawIndicator(at: bounds.midX)
            return
        }

        let x: CGFloat = compact ? floor((bounds.width - style.icon) / 2) : 5
        let iconRect = NSRect(x: x, y: 5 + (isHighlighted ? 1 : 0), width: style.icon, height: style.icon)
        icon?.draw(
            in: iconRect, from: .zero, operation: .sourceOver, fraction: item.minimized ? 0.50 : 1,
            respectFlipped: true, hints: nil)
        drawIndicator(at: iconRect.midX)
        if let badge {
            let text = String(badge) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let size = text.size(withAttributes: attrs)
            let rect = NSRect(x: iconRect.maxX - size.width - 5, y: 2, width: size.width + 8, height: 15)
            NSColor(white: 0.12, alpha: 1).setFill()
            let path = NSBezierPath(roundedRect: rect, xRadius: 7.5, yRadius: 7.5)
            path.fill()
            NSColor.white.withAlphaComponent(0.32).setStroke()
            path.stroke()
            text.draw(at: NSPoint(x: rect.minX + 4, y: 3), withAttributes: attrs)
        }
        guard !compact else { return }
        let secondary = item.minimized ? "Minimized" : item.appName
        let twoLines = item.title != secondary && style.icon >= 30
        func line(_ value: String, y: CGFloat, font: NSFont, color: NSColor) {
            (value as NSString).draw(
                in: NSRect(
                    x: style.icon + 10, y: y + (style.icon - 36) / 2, width: bounds.width - style.icon - 18,
                    height: 17),
                withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.style])
        }
        line(
            item.title, y: twoLines ? 6 : 15, font: .systemFont(ofSize: 12.5, weight: .semibold),
            color: .white.withAlphaComponent(item.minimized ? 0.68 : 0.98))
        if twoLines {
            line(
                secondary, y: 24, font: .systemFont(ofSize: 11, weight: .medium),
                color: active ? Self.mint : NSColor(white: 0.74, alpha: 1))
        }
    }
}

// Retain the original geometry so passing back over a neighbor is reversible,
// including when a labeled window is wider than a launcher.
private final class DragPreview {
    private let tile: Tile
    private let surface: NSView
    private let start: NSPoint
    private let original: NSRect
    private let neighbors: [(tile: Tile, frame: NSRect)]
    private let marker = NSView()
    private var destination: Tile?

    init(tile: Tile, surface: NSView, start: NSPoint) {
        self.tile = tile
        self.surface = surface
        self.start = start
        original = tile.frame
        neighbors = surface.subviews.compactMap { view in
            guard let other = view as? Tile, other !== tile, other.slot != nil else { return nil }
            return (other, other.frame)
        }.sorted { $0.frame.midX < $1.frame.midX }
        marker.wantsLayer = true
        marker.layer?.cornerRadius = 12
        marker.layer?.backgroundColor = NSColor(white: 1, alpha: 0.09).cgColor
        marker.frame = tile.frame
        surface.addSubview(marker, positioned: .below, relativeTo: tile)
        tile.layer?.zPosition = 1
        NSCursor.closedHand.push()
    }

    func update(_ point: NSPoint) -> IconSlot? {
        let inside = surface.bounds.insetBy(dx: -10, dy: -10).contains(point)
        let x = inside ? point.x : start.x
        let right = x > start.x
        let crossed =
            right
            ? neighbors.last { $0.frame.midX > original.midX && x >= $0.frame.midX }
            : neighbors.first { $0.frame.midX < original.midX && x <= $0.frame.midX }
        if destination !== crossed?.tile {
            destination = crossed?.tile
            let end = crossed?.frame.midX ?? original.midX
            for neighbor in neighbors {
                let center = neighbor.frame.midX
                let shift =
                    center > original.midX && center <= end
                    ? -(original.width + 2)
                    : center < original.midX && center >= end ? original.width + 2 : 0
                let frame = neighbor.frame.offsetBy(dx: shift, dy: 0)
                if neighbor.tile.frame != frame { neighbor.tile.frame = frame }
            }
            let slotX = crossed.map { right ? $0.frame.maxX - original.width : $0.frame.minX } ?? original.minX
            marker.setFrameOrigin(NSPoint(x: slotX, y: original.minY))
        }
        let origin = min(max(1, original.minX + x - start.x), surface.bounds.width - original.width - 1)
        tile.setFrameOrigin(NSPoint(x: origin, y: original.minY + (inside ? 3 : 0)))
        return destination?.slot
    }

    func finish() {
        NSCursor.pop()
        marker.removeFromSuperview()
        tile.layer?.zPosition = 0
        tile.frame = original
        for neighbor in neighbors where neighbor.tile.frame != neighbor.frame {
            neighbor.tile.frame = neighbor.frame
        }
    }
}

final class Bar {
    private let panel = StripPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
    private let surface = Surface()
    private let hoverLabel = HoverLabel()
    private var tiles: [Tile] = []
    private var spare: Tile?
    private var icons: [pid_t: NSImage] = [:]
    private var activity = AppActivity()
    private var launchers: [String: Tile] = [:]
    private var launcherIDs: [String] = []
    private var launcherImages: [String: NSImage] = [:]
    private var more: Tile?
    private let separator = NSView()
    private var offset = 0
    private let previous = Tile()
    private let next = Tile()
    private var tracking = false
    private var deferredDisplay = false
    var pinStore: PinStore?
    var moveIcon: ((IconSlot, IconSlot) -> Void)?
    var launched: ((NSRunningApplication) -> Void)?
    var choose: ((Window) -> Void)?
    var close: ((Window) -> Void)?
    var redraw: (() -> Void)?

    init() {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.wantsLayer = true
        panel.contentView = surface
    }

    // Keep an icon while its app runs, even with no visible windows.
    func retainIcons(for running: Set<pid_t>) {
        icons = icons.filter { running.contains($0.key) }
    }

    func resetPage() { offset = 0 }

    func hide() {
        hoverLabel.dismiss()
        panel.orderOut(nil)
    }

    // Track locally, just while the button is down. No mouse monitor, polling,
    // pasteboard data, or model changes are needed for the drag preview.
    fileprivate func trackPress(_ tile: Tile, event: NSEvent) {
        guard let source = tile.slot, !tracking else { return }
        let start = surface.convert(event.locationInWindow, from: nil)
        tracking = true
        tile.highlight(true)
        var drag: DragPreview?
        var click = false
        var target: IconSlot?
        while let next = NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
            until: .distantFuture, inMode: .eventTracking, dequeue: true)
        {
            if next.type == .keyDown {
                if next.keyCode == 53 { break }
                continue
            }
            guard panel.isVisible else { break }
            let point = surface.convert(next.locationInWindow, from: nil)
            // Reordering is horizontal. Allow a little more vertical hand
            // movement, and never turn a release alone into a reorder.
            if drag == nil, next.type == .leftMouseDragged,
                abs(point.x - start.x) >= 6 || abs(point.y - start.y) >= 10
            {
                drag = DragPreview(tile: tile, surface: surface, start: start)
            }
            let destination = drag?.update(point)
            if next.type == .leftMouseUp {
                target = destination
                click = drag == nil && tile.frame.contains(point)
                break
            }
        }
        drag?.finish()
        tile.highlight(false)
        tracking = false
        let pending = deferredDisplay
        deferredDisplay = false
        if let target {
            moveIcon?(source, target)
        } else if click {
            tile.choose()
        }
        if pending { redraw?() }
    }

    private struct LabelKey: Hashable {
        let app: String
        let title: String
    }

    func updateActivity(_ next: AppActivity) {
        activity = next
        for (id, tile) in launchers {
            tile.updateLauncher(next.indicator(for: id))
        }
    }

    private func pinAction(_ app: PinnedApp?) -> TileMenu.PinAction? {
        guard let pinStore, let app else { return nil }
        let pinned = pinStore.isPinned(app.id)
        return TileMenu.PinAction(pinned: pinned) {
            pinStore.setPinned(!pinned, app: app)
        }
    }

    private func launcher(_ app: PinnedApp) -> Tile {
        let tile = Tile()
        tile.label = hoverLabel
        tile.bar = self
        tile.slot = IconSlot(pin: app.id)
        tile.hint = HoverText(name: app.name)
        tile.updateLauncher(activity.indicator(for: app.id))
        let open = { [weak self, weak tile] in
            guard let tile else { return }
            tile.launch(app) { [weak self] in self?.launched?($0) }
        }
        tile.contextMenu = { [weak self] in
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first
            return TileMenu(name: app.name, running: running, open: open, pin: self?.pinAction(app))
        }
        let image = launcherImages[app.id] ?? NSWorkspace.shared.icon(forFile: app.url.path)
        launcherImages[app.id] = image
        tile.imagePosition = .imageOnly
        tile.image = image
        tile.invoke = open
        return tile
    }

    private func displayPins(_ pins: [PinnedApp], layout: BarLayout, style: BarStyle, separate: Bool) {
        let ids = pins.map(\.id)
        if ids != launcherIDs || launchers.count != layout.visiblePins {
            let visible = pins.prefix(layout.visiblePins)
            let keep = Set(visible.map(\.id))
            for (id, tile) in launchers where !keep.contains(id) {
                tile.removeFromSuperview()
                launchers[id] = nil
            }
            for app in visible where launchers[app.id] == nil {
                let tile = launcher(app)
                launchers[app.id] = tile
                surface.addSubview(tile)
            }
            launcherIDs = ids
            more?.removeFromSuperview()
            more = nil
            if layout.morePins {
                let tile = Tile()
                tile.label = hoverLabel
                tile.hint = HoverText(name: "More pinned apps")
                tile.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More pinned apps")
                let menu = NSMenu()
                for app in pins.dropFirst(layout.visiblePins) {
                    let entry = menu.addItem(
                        withTitle: app.name, action: #selector(openPin(_:)), keyEquivalent: "")
                    entry.target = self
                    entry.representedObject = app
                }
                tile.invoke = { [weak self, weak tile] in
                    guard let self, let tile else { return }
                    for entry in menu.items {
                        guard let app = entry.representedObject as? PinnedApp else { continue }
                        let state = self.activity.indicator(for: app.id)
                        entry.title = state == .none ? app.name : "\(app.name) · \(state.rawValue)"
                    }
                    tile.showMenu(menu)
                }
                surface.addSubview(tile)
                more = tile
            }
        }
        for (index, x) in layout.launcherOrigins.enumerated() {
            let tile = index < layout.visiblePins ? launchers[pins[index].id] : more
            if index < layout.visiblePins, let image = tile?.image, image.size.width != style.icon {
                image.size = NSSize(width: style.icon, height: style.icon)
                tile?.needsDisplay = true
            }
            let box = NSRect(x: x + 1, y: 7, width: style.slot - 2, height: style.tileHeight)
            if tile?.frame != box { tile?.frame = box }
        }
        if separate && !pins.isEmpty && layout.count > 0 {
            if separator.superview == nil {
                separator.wantsLayer = true
                separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.23).cgColor
                surface.addSubview(separator)
            }
            separator.frame = NSRect(x: 8 + layout.pinWidth - 7, y: 14, width: 1, height: style.height - 28)
        } else {
            separator.removeFromSuperview()
        }
    }

    @objc private func openPin(_ sender: NSMenuItem) {
        (sender.representedObject as? PinnedApp)?.launch { [weak self] running in
            if let running { self?.launched?(running) }
        }
    }

    func display(
        _ windows: [Window], screen: NSScreen, compact: Bool, atScreenEdge: Bool = false,
        pins: [PinnedApp] = [], windowsBeforePins: [Int]? = nil, style: BarStyle = BarStyle(),
        bundleIDs: [pid_t: String] = [:]
    ) {
        if tracking {
            deferredDisplay = true
            return
        }
        guard !windows.isEmpty || !pins.isEmpty else {
            hide()
            return
        }
        // AppKit can keep the old Dock inset after auto-hide kicks in.
        let area = atScreenEdge ? screen.frame : screen.visibleFrame
        let layout = BarLayout(
            total: windows.count, available: area.width - 24, compact: compact, offset: offset,
            pins: pins.count, windowsBeforePins: windowsBeforePins, style: style)
        offset = layout.start
        let frame = NSRect(
            x: floor(area.midX - layout.barWidth / 2), y: area.minY + style.edge,
            width: layout.barWidth, height: style.height)
        if panel.frame != frame {
            hoverLabel.dismiss()
            panel.setFrame(frame, display: false)
        }
        displayPins(pins, layout: layout, style: style, separate: windowsBeforePins == nil)
        while tiles.count > layout.count {
            let tile = tiles.removeLast()
            tile.recycle()
            spare = tile
        }
        while tiles.count < layout.count {
            let tile = spare ?? Tile()
            spare = nil
            tile.label = hoverLabel
            surface.addSubview(tile)
            tiles.append(tile)
        }

        func arrow(_ button: Tile, back: Bool) {
            guard layout.overflow else {
                button.removeFromSuperview()
                return
            }
            if button.superview == nil {
                let label = back ? "Previous windows" : "Next windows"
                button.toolTip = label
                button.setAccessibilityLabel(label)
                button.image = NSImage(
                    systemSymbolName: back ? "chevron.left" : "chevron.right", accessibilityDescription: label)
                surface.addSubview(button)
            }
            button.frame = NSRect(
                x: back ? layout.backOrigin : layout.barWidth - 36, y: 7, width: 28, height: style.tileHeight)
            button.isEnabled = back ? offset > 0 : layout.range.upperBound < windows.count
            button.invoke = { [weak self] in
                self?.offset += back ? -layout.count : layout.count
                self?.redraw?()
            }
        }
        arrow(previous, back: true)
        arrow(next, back: false)

        let keys = windows.map {
            LabelKey(app: bundleIDs[$0.pid] ?? "pid:\($0.pid)", title: compact ? "" : $0.title)
        }
        var counts: [LabelKey: Int] = [:]
        let numbers = keys.map { key -> Int in
            counts[key, default: 0] += 1
            return counts[key]!
        }
        for (slot, index) in layout.range.enumerated() {
            let item = windows[index]
            let tile = tiles[slot]
            let x = layout.windowOrigins[slot]
            let box = NSRect(x: x + 1, y: 7, width: layout.width - 2, height: style.tileHeight)
            if tile.frame != box { tile.frame = box }
            let badge = counts[keys[index]]! > 1 ? numbers[index] : nil
            if icons[item.pid]?.size.width != style.icon {
                let source: NSImage? =
                    NSRunningApplication(processIdentifier: item.pid)?.icon ?? NSApp.applicationIconImage
                // Let AppKit cache a representation at each display scale. Drawing
                // the original system icon on every hover re-enters IconServices.
                let size = NSSize(width: style.icon, height: style.icon)
                icons[item.pid] = NSImage(size: size, flipped: false) { bounds in
                    guard let source else { return false }
                    source.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
                    return true
                }
            }
            tile.bar = self
            tile.slot = IconSlot(window: item, bundleIDs: bundleIDs)
            tile.update(item, compact: compact, badge: badge, icon: icons[item.pid], style: style)
            tile.invoke = { [weak self] in self?.choose?(item) }
            tile.contextMenu = { [weak self] in
                let app = NSRunningApplication(processIdentifier: item.pid)
                let pin = app.flatMap(PinnedApp.from)
                return TileMenu(
                    name: item.appName, running: app, close: { [weak self] in self?.close?(item) },
                    pin: self?.pinAction(pin))
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
