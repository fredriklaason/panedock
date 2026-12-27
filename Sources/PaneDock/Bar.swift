import AppKit

private final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// Rasterize app and launcher icons once into native BGRA8888 CGImages so
// IconServices representations are released immediately and shared across displays.
final class IconCache {
    struct Entry {
        let cgImage: CGImage
        let image: NSImage
        let size: CGFloat
        let scale: CGFloat
    }

    private enum Key: Hashable {
        case bundle(String)
        case pid(pid_t)
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private var entries: [Key: Entry] = [:]
    private var symbols: [String: CGImage] = [:]

    func symbol(_ name: String, size: CGFloat = 15, scale: CGFloat = 2) -> CGImage? {
        let key = "\(name)@\(Int(scale))"
        if let cached = symbols[key] { return cached }
        return autoreleasepool {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            else { return nil }
            let pixels = max(1, Int(ceil(size * 1.4 * max(1, scale))))
            let ptSize = CGFloat(pixels) / max(1, scale)
            guard let ctx = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: Self.colorSpace, bitmapInfo: Self.bitmapInfo)
            else { return nil }
            ctx.scaleBy(x: max(1, scale), y: max(1, scale))
            let imgSize = base.size
            let rect = NSRect(
                x: (ptSize - imgSize.width) / 2, y: (ptSize - imgSize.height) / 2,
                width: imgSize.width, height: imgSize.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: ptSize, height: ptSize))
            guard let cg = ctx.makeImage() else { return nil }
            symbols[key] = cg
            return cg
        }
    }

    static func rasterize(_ source: NSImage?, size: CGFloat, scale: CGFloat) -> Entry? {
        guard let source else { return nil }
        let backingScale = max(1, scale)
        let pixels = max(1, Int(ceil(size * backingScale)))
        guard let ctx = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: backingScale, y: backingScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        source.draw(
            in: NSRect(x: 0, y: 0, width: size, height: size),
            from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return Entry(
            cgImage: cg, image: NSImage(cgImage: cg, size: NSSize(width: size, height: size)),
            size: size, scale: backingScale)
    }

    func windowIcon(for pid: pid_t, bundleID: String?, size: CGFloat, scale: CGFloat) -> Entry? {
        let key: Key = bundleID.map(Key.bundle) ?? .pid(pid)
        if let existing = entries[key], existing.size == size, existing.scale >= scale {
            return existing
        }
        return autoreleasepool {
            let source = NSRunningApplication(processIdentifier: pid)?.icon ?? NSApp.applicationIconImage
            guard let entry = Self.rasterize(source, size: size, scale: scale) else { return nil }
            entries[key] = entry
            return entry
        }
    }

    func launcherIcon(for app: PinnedApp, size: CGFloat, scale: CGFloat) -> Entry? {
        let key = Key.bundle(app.id)
        if let existing = entries[key], existing.size == size, existing.scale >= scale {
            return existing
        }
        return autoreleasepool {
            let source = NSWorkspace.shared.icon(forFile: app.url.path)
            guard let entry = Self.rasterize(source, size: size, scale: scale) else { return nil }
            entries[key] = entry
            return entry
        }
    }

    func retain(pids: Set<pid_t>, bundleIDs: Set<String>) {
        entries = entries.filter { key, _ in
            switch key {
            case .pid(let pid): return pids.contains(pid)
            case .bundle(let id): return bundleIDs.contains(id)
            }
        }
    }
}

// GPU-composited bar pill with continuous corners, optional native glass,
// Fitts's Law bottom-edge hit routing, and trackpad/wheel overflow paging.
private final class Surface: NSView {
    private let pillLayer = CAGradientLayer()
    private var glassView: NSVisualEffectView?
    private var scrollAccumulator: CGFloat = 0
    var bottomInset: CGFloat = 0 { didSet { if oldValue != bottomInset { layoutBackdrop() } } }
    var glass = false { didSet { if oldValue != glass { updateGlass() } } }
    var onPage: ((Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        pillLayer.colors = [
            NSColor(srgbRed: 0.195, green: 0.205, blue: 0.234, alpha: 0.99).cgColor,
            NSColor(srgbRed: 0.105, green: 0.112, blue: 0.135, alpha: 0.99).cgColor,
        ]
        pillLayer.startPoint = CGPoint(x: 0.5, y: 1)
        pillLayer.endPoint = CGPoint(x: 0.5, y: 0)
        pillLayer.cornerRadius = 19
        pillLayer.cornerCurve = .continuous
        pillLayer.borderWidth = 1
        pillLayer.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        layer?.addSublayer(pillLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var pillFrame: NSRect {
        NSRect(x: 0, y: bottomInset, width: bounds.width, height: max(0, bounds.height - bottomInset))
    }

    private func updateGlass() {
        if glass {
            if glassView == nil {
                let effect = NSVisualEffectView(frame: pillFrame)
                effect.material = .hudWindow
                effect.blendingMode = .behindWindow
                effect.state = .active
                effect.wantsLayer = true
                effect.layer?.cornerRadius = 19
                effect.layer?.cornerCurve = .continuous
                effect.layer?.borderWidth = 1
                effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
                effect.layer?.masksToBounds = true
                addSubview(effect, positioned: .below, relativeTo: subviews.first)
                glassView = effect
            }
            pillLayer.isHidden = true
        } else {
            glassView?.removeFromSuperview()
            glassView = nil
            pillLayer.isHidden = false
        }
        layoutBackdrop()
    }

    private func layoutBackdrop() {
        let frame = pillFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.frame = frame
        CATransaction.commit()
        if let glassView, glassView.frame != frame { glassView.frame = frame }
    }

    override func layout() {
        super.layout()
        layoutBackdrop()
    }

    // Route bottom-edge and pill-margin clicks directly to the tile above them (Fitts's Law).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for view in subviews.reversed() where view is Tile && !view.isHidden {
            if view.frame.contains(local) { return view }
        }
        for view in subviews.reversed() where view is Tile && !view.isHidden {
            if local.x >= view.frame.minX && local.x <= view.frame.maxX { return view }
        }
        return self
    }

    override func scrollWheel(with event: NSEvent) {
        guard let onPage else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .ended || event.phase == .cancelled {
            scrollAccumulator = 0
            return
        }
        let delta =
            abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX : event.scrollingDeltaY
        guard delta != 0 else { return }
        if !event.hasPreciseScrollingDeltas {
            onPage(delta < 0 ? 1 : -1)
            return
        }
        scrollAccumulator += delta
        if abs(scrollAccumulator) >= 42 {
            onPage(scrollAccumulator < 0 ? 1 : -1)
            scrollAccumulator = 0
        }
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

private final class PillBadgeLayer: CALayer {
    private let textLayer = CATextLayer()
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    private static let measureAttrs: [NSAttributedString.Key: Any] = [.font: font]

    init(fill: CGColor, stroke: CGColor) {
        super.init()
        backgroundColor = fill
        borderColor = stroke
        borderWidth = 1
        cornerRadius = 7.5
        cornerCurve = .continuous
        textLayer.font = Self.font
        textLayer.fontSize = 10
        textLayer.foregroundColor = NSColor.white.cgColor
        textLayer.alignmentMode = .center
        addSublayer(textLayer)
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    func update(text: String, scale: CGFloat) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: Self.measureAttrs)
        let width = max(15, ceil(measured.width) + 8)
        textLayer.contentsScale = scale
        if (textLayer.string as? String) != text { textLayer.string = text }
        textLayer.frame = CGRect(x: 0, y: 1, width: width, height: 13)
        return width
    }
}

private final class Tile: NSButton {
    override var wantsUpdateLayer: Bool { true }
    weak var bar: Bar?
    var slot: IconSlot? {
        didSet {
            if oldValue != nil && oldValue != slot { layer?.removeAnimation(forKey: "click") }
        }
    }
    var invoke: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    var launcherURL: URL?
    // Resolve a running app only when handling a file drag. Looking up its
    // bundle URL for every visible window on every layout creates temporary
    // objects even on a simple focus change.
    private var dropURL: URL? {
        guard let item else { return launcherURL }
        return NSRunningApplication(processIdentifier: item.pid)?.bundleURL
    }
    weak var label: HoverLabel?
    var edgeBottomInset: CGFloat = 0 {
        didSet { if oldValue != edgeBottomInset { updateTrackingAreas() } }
    }
    var hint: HoverText? {
        didSet {
            setAccessibilityLabel(hint?.description)
            if let hint { label?.update(self, text: hint) }
        }
    }
    private let iconLayer = CALayer()
    private let indicatorLayer = CALayer()
    private var badgePill: PillBadgeLayer?
    private var notificationPill: PillBadgeLayer?
    private var titleLayer: CATextLayer?
    private var secondaryLayer: CATextLayer?
    private var symbolImage: CGImage?
    private var item: Window?
    private var isLauncher = false
    private var launcherName: String?
    private var icon: IconCache.Entry?
    private var compact = false
    private var style = BarStyle()
    private var badge: Int?
    private var notification: String?
    private var hover = false { didSet { if oldValue != hover { updatePill(animated: true) } } }
    private var dragHover = false { didSet { if oldValue != dragHover { updatePill(animated: true) } } }
    private var indicator = ActivityIndicator.none { didSet { if oldValue != indicator { updatePill(animated: false) } } }
    private var launching = false {
        didSet {
            if oldValue != launching {
                updatePill(animated: true)
                updateLaunchPulse()
            }
        }
    }
    private var launchReset: DispatchWorkItem?
    private var tracking: NSTrackingArea?
    private static let mint = NSColor(srgbRed: 0.50, green: 0.92, blue: 0.84, alpha: 1)
    private static let openDotColor = NSColor(white: 0.96, alpha: 0.94).cgColor
    private static let minimizedBarColor = NSColor(white: 0.68, alpha: 1).cgColor
    private static let badgeFillColor = NSColor(white: 0.12, alpha: 1).cgColor
    private static let badgeStrokeColor = NSColor.white.withAlphaComponent(0.32).cgColor
    private static let notificationFillColor = NSColor(srgbRed: 0.98, green: 0.24, blue: 0.22, alpha: 1).cgColor
    private static let notificationStrokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
    private static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let secondaryFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let titleColor = NSColor.white.withAlphaComponent(0.98).cgColor
    private static let titleMinimizedColor = NSColor.white.withAlphaComponent(0.68).cgColor
    private static let secondaryInactiveColor = NSColor(white: 0.74, alpha: 1).cgColor

    override var isEnabled: Bool {
        didSet { if oldValue != isEnabled { needsDisplay = true } }
    }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted {
                updatePill(animated: false)
                needsDisplay = true
            }
        }
    }

    func updateLauncher(_ state: ActivityIndicator) {
        guard state != indicator else { return }
        indicator = state
        refreshLauncherHint()
        launchReset?.cancel()
        launching = false
        needsDisplay = true
    }

    func updateNotification(_ value: String?) {
        guard value != notification else { return }
        notification = value
        if let item {
            hint = HoverText(window: item, number: badge, notification: notification)
        } else if isLauncher {
            refreshLauncherHint()
        }
        needsDisplay = true
    }

    private func refreshLauncherHint() {
        guard let launcherName else { return }
        hint = HoverText(
            name: launcherName, title: indicator == .none ? nil : indicator.rawValue,
            notification: notification)
    }

    func launch(_ app: PinnedApp, started: @escaping (NSRunningApplication) -> Void) {
        guard !launching else { return }
        launching = true
        let reset = DispatchWorkItem { [weak self] in self?.launching = false }
        launchReset?.cancel()
        launchReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: reset)
        app.launch { [weak self] running in
            guard let self else { return }
            if let running {
                started(running)
                if running.isFinishedLaunching {
                    let finish = DispatchWorkItem { [weak self] in self?.launching = false }
                    self.launchReset?.cancel()
                    self.launchReset = finish
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: finish)
                }
            } else {
                self.launching = false
            }
        }
    }

    func configureLauncher(name: String, icon: IconCache.Entry?, style: BarStyle) {
        isLauncher = true
        symbolImage = nil
        launcherName = name
        self.icon = icon
        self.style = style
        image = icon?.image
        refreshLauncherHint()
        needsDisplay = true
    }

    func configureSymbol(_ cgImage: CGImage?, label: String) {
        isLauncher = false
        symbolImage = cgImage
        icon = nil
        image = nil
        setAccessibilityLabel(label)
        needsDisplay = true
    }

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        focusRingType = .none
        target = self
        action = #selector(choose)
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderColor = NSColor.clear.cgColor
        iconLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(iconLayer)
        layer?.addSublayer(indicatorLayer)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    private func updatePill(animated: Bool) {
        guard let layer else { return }
        let active = indicator == .active
        let tint = (active || dragHover) ? Self.mint : NSColor.white
        let fill: CGFloat =
            dragHover ? 0.28 : isHighlighted ? 0.26 : launching ? 0.18
            : hover ? (active ? 0.21 : 0.11) : (active ? 0.14 : 0)
        let stroke: CGFloat =
            fill > 0 ? (dragHover ? 0.65 : launching ? 0.48 : active ? 0.26 : 0.08) : 0
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.10 : 0)
        CATransaction.setDisableActions(!animated)
        layer.backgroundColor = fill > 0 ? tint.withAlphaComponent(fill).cgColor : NSColor.clear.cgColor
        layer.borderColor = stroke > 0 ? tint.withAlphaComponent(stroke).cgColor : NSColor.clear.cgColor
        CATransaction.commit()
    }

    private func updateLaunchPulse() {
        guard let layer else { return }
        if launching {
            let pulse = CABasicAnimation(keyPath: "borderColor")
            pulse.fromValue = NSColor.white.withAlphaComponent(0.55).cgColor
            pulse.toValue = Self.mint.withAlphaComponent(0.15).cgColor
            pulse.duration = 0.55
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: "launching")
        } else {
            layer.removeAnimation(forKey: "launching")
        }
    }

    private func flashClick() {
        guard slot != nil, let layer else { return }
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        flash.fromValue = NSColor(white: 1, alpha: 0.22).cgColor
        flash.toValue = layer.backgroundColor ?? NSColor.clear.cgColor
        flash.duration = 0.22
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.add(flash, forKey: "click")
    }

    @objc func choose() {
        label?.dismiss()
        // A fast click can start and finish between two display frames. Let the
        // compositor fade the press independently of the app's response.
        flashClick()
        if let item {
            bar?.choose?(item)
        } else {
            invoke?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        label?.dismiss()
        if let item { return bar?.windowMenu(for: item) }
        return contextMenu?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        showMenu(menu)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2, item != nil {
            label?.dismiss()
            isHighlighted = true
            return
        }
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let item {
            isHighlighted = false
            let point = convert(event.locationInWindow, from: nil)
            let expanded = NSRect(
                x: 0, y: -7, width: bounds.width, height: bounds.height + 14 + edgeBottomInset)
            if expanded.contains(point) {
                flashClick()
                bar?.close?(item)
            }
            return
        }
        super.otherMouseUp(with: event)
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
        if event.modifierFlags.contains(.control), item != nil || contextMenu != nil {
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
        // Extend hover tracking to the top and bottom edges of the bar (including the
        // screen-edge apron) without polling or mouseMoved events.
        let rect = NSRect(
            x: 0, y: -7, width: bounds.width, height: bounds.height + 14 + edgeBottomInset)
        let area = NSTrackingArea(
            rect: rect, options: [.activeAlways, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        if let hint { label?.enter(self, text: hint) }
        hover = true
    }
    override func mouseExited(with event: NSEvent) {
        label?.dismiss(self)
        hover = false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard
            sender.draggingPasteboard.canReadObject(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]),
            dropURL != nil
        else { return [] }
        dragHover = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dragHover = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dragHover = false
        guard let appURL = dropURL,
            let urls = sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty
        else { return false }
        NSWorkspace.shared.open(
            urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        flashClick()
        return true
    }

    func recycle() {
        removeFromSuperview()
        layer?.removeAnimation(forKey: "click")
        layer?.removeAnimation(forKey: "launching")
        launchReset?.cancel()
        launchReset = nil
        slot = nil
        invoke = nil
        contextMenu = nil
        launcherURL = nil
        item = nil
        isLauncher = false
        symbolImage = nil
        launcherName = nil
        hint = nil
        icon = nil
        image = nil
        badge = nil
        notification = nil
        hover = false
        dragHover = false
        launching = false
        indicator = .none
        isHighlighted = false
        iconLayer.contents = nil
        indicatorLayer.isHidden = true
        badgePill?.isHidden = true
        notificationPill?.isHidden = true
        titleLayer?.isHidden = true
        secondaryLayer?.isHidden = true
    }

    func update(
        _ window: Window, compact: Bool, badge: Int?, notification: String?, icon: IconCache.Entry?,
        style: BarStyle
    ) {
        isLauncher = false
        symbolImage = nil
        launcherName = nil
        if let item, item.matches(window), item.appName == window.appName,
            item.focused == window.focused, item.minimized == window.minimized,
            self.compact == compact, self.badge == badge, self.notification == notification,
            self.style == style, self.icon?.cgImage === icon?.cgImage
        {
            if item.title == window.title { return }
            if compact {
                // The title only appears in the hover label and accessibility text.
                self.item = window
                hint = HoverText(window: window, number: badge, notification: notification)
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
        self.notification = notification
        hint = HoverText(window: window, number: badge, notification: notification)
        needsDisplay = true
    }

    private func updateIndicatorLayer(at center: CGFloat) {
        let y = bounds.maxY - 3
        switch indicator {
        case .none:
            indicatorLayer.isHidden = true
        case .open, .running:
            indicatorLayer.isHidden = false
            indicatorLayer.backgroundColor = Self.openDotColor
            indicatorLayer.cornerRadius = 2
            indicatorLayer.frame = CGRect(x: center - 2, y: y - 2, width: 4, height: 4)
        case .active:
            indicatorLayer.isHidden = false
            indicatorLayer.backgroundColor = Self.mint.cgColor
            indicatorLayer.cornerRadius = 1.5
            indicatorLayer.frame = CGRect(x: center - 8, y: y - 1.5, width: 16, height: 3)
        case .minimized:
            indicatorLayer.isHidden = false
            indicatorLayer.backgroundColor = Self.minimizedBarColor
            indicatorLayer.cornerRadius = 1
            indicatorLayer.frame = CGRect(x: center - 4, y: y - 1, width: 8, height: 2)
        }
    }

    private func updateNotificationLayer(around iconRect: CGRect, avoidTopRight: Bool, scale: CGFloat) {
        guard let notification else {
            notificationPill?.isHidden = true
            return
        }
        let pill = notificationPill ?? {
            let p = PillBadgeLayer(fill: Self.notificationFillColor, stroke: Self.notificationStrokeColor)
            layer?.addSublayer(p)
            notificationPill = p
            return p
        }()
        pill.isHidden = false
        let width = pill.update(text: notification, scale: scale)
        let x =
            avoidTopRight
            ? max(1, iconRect.minX - 3)
            : min(bounds.width - width - 1, iconRect.maxX - width + 4)
        pill.frame = CGRect(x: x, y: 1, width: width, height: 15)
    }

    private func ensureTextLayer(_ existing: inout CATextLayer?, font: NSFont, size: CGFloat) -> CATextLayer {
        if let existing { return existing }
        let text = CATextLayer()
        text.font = font
        text.fontSize = size
        text.truncationMode = .middle
        text.alignmentMode = .left
        layer?.addSublayer(text)
        existing = text
        return text
    }

    // Pure GPU sublayer rendering: zero per-tile CoreAnimation backing bitmaps.
    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let item else {
            badgePill?.isHidden = true
            titleLayer?.isHidden = true
            secondaryLayer?.isHidden = true
            if isLauncher {
                let x = floor((bounds.width - style.icon) / 2)
                let iconRect = CGRect(
                    x: x, y: 5 + (isHighlighted ? 1 : 0), width: style.icon, height: style.icon)
                iconLayer.isHidden = false
                iconLayer.frame = iconRect
                iconLayer.contents = icon?.cgImage
                iconLayer.opacity = 1
                updateNotificationLayer(around: iconRect, avoidTopRight: false, scale: scale)
            } else if let symbolImage {
                let dim: CGFloat = 20
                iconLayer.isHidden = false
                iconLayer.frame = CGRect(
                    x: floor((bounds.width - dim) / 2), y: floor((bounds.height - dim) / 2),
                    width: dim, height: dim)
                iconLayer.contents = symbolImage
                iconLayer.opacity = isEnabled ? 1 : 0.32
                notificationPill?.isHidden = true
            } else {
                iconLayer.isHidden = true
                notificationPill?.isHidden = true
            }
            updateIndicatorLayer(at: bounds.midX)
            return
        }

        let active = indicator == .active
        let x: CGFloat = compact ? floor((bounds.width - style.icon) / 2) : 5
        let iconRect = CGRect(x: x, y: 5 + (isHighlighted ? 1 : 0), width: style.icon, height: style.icon)
        iconLayer.isHidden = false
        iconLayer.frame = iconRect
        iconLayer.contents = icon?.cgImage
        iconLayer.opacity = item.minimized ? 0.50 : 1
        updateIndicatorLayer(at: iconRect.midX)

        if let badge {
            let pill = badgePill ?? {
                let p = PillBadgeLayer(fill: Self.badgeFillColor, stroke: Self.badgeStrokeColor)
                layer?.addSublayer(p)
                badgePill = p
                return p
            }()
            pill.isHidden = false
            let width = pill.update(text: String(badge), scale: scale)
            pill.frame = CGRect(x: iconRect.maxX - width + 3, y: 2, width: width, height: 15)
        } else {
            badgePill?.isHidden = true
        }
        updateNotificationLayer(around: iconRect, avoidTopRight: badge != nil, scale: scale)

        guard !compact else {
            titleLayer?.isHidden = true
            secondaryLayer?.isHidden = true
            return
        }
        let secondary = item.minimized ? "Minimized" : item.appName
        let twoLines = item.title != secondary && style.icon >= 30
        let textX = style.icon + 10
        let textWidth = max(0, bounds.width - style.icon - 18)
        let yOffset = (style.icon - 36) / 2

        let primary = ensureTextLayer(&titleLayer, font: Self.titleFont, size: 12.5)
        primary.isHidden = false
        primary.contentsScale = scale
        primary.foregroundColor = item.minimized ? Self.titleMinimizedColor : Self.titleColor
        if (primary.string as? String) != item.title { primary.string = item.title }
        primary.frame = CGRect(x: textX, y: (twoLines ? 6 : 15) + yOffset, width: textWidth, height: 17)

        if twoLines {
            let sub = ensureTextLayer(&secondaryLayer, font: Self.secondaryFont, size: 11)
            sub.isHidden = false
            sub.contentsScale = scale
            sub.foregroundColor = active ? Self.mint.cgColor : Self.secondaryInactiveColor
            if (sub.string as? String) != secondary { sub.string = secondary }
            sub.frame = CGRect(x: textX, y: 24 + yOffset, width: textWidth, height: 17)
        } else {
            secondaryLayer?.isHidden = true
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
        marker.layer?.cornerCurve = .continuous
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
            let slotX = crossed.map { right ? $0.frame.maxX - original.width : $0.frame.minX } ?? original.minX
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for neighbor in neighbors {
                    let center = neighbor.frame.midX
                    let shift =
                        center > original.midX && center <= end
                        ? -(original.width + 2)
                        : center < original.midX && center >= end ? original.width + 2 : 0
                    let frame = neighbor.frame.offsetBy(dx: shift, dy: 0)
                    if neighbor.tile.frame != frame { neighbor.tile.animator().frame = frame }
                }
                marker.animator().setFrameOrigin(NSPoint(x: slotX, y: original.minY))
            }
        }
        let origin = min(max(1, original.minX + x - start.x), surface.bounds.width - original.width - 1)
        tile.setFrameOrigin(NSPoint(x: origin, y: original.minY + (inside ? 3 : 0)))
        return destination?.slot
    }

    func finish() {
        NSCursor.pop()
        marker.removeFromSuperview()
        tile.layer?.zPosition = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            tile.animator().frame = original
            for neighbor in neighbors {
                neighbor.tile.animator().frame = neighbor.frame
            }
        }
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
    private let iconCache: IconCache
    private var tiles: [Tile] = []
    private var spare: [Tile] = []
    private var activity = AppActivity()
    private var badges: [String: String] = [:]
    private var launchers: [String: Tile] = [:]
    private var launcherIDs: [String] = []
    private var more: Tile?
    private let separator = NSView()
    private var offset = 0
    private var pageSize = 1
    private var totalWindows = 0
    private var hasOverflow = false
    private let previous = Tile()
    private let next = Tile()
    private var tracking = false
    private var deferredDisplay = false
    var pinStore: PinStore?
    var moveIcon: ((IconSlot, IconSlot) -> Void)?
    var launched: ((NSRunningApplication) -> Void)?
    var choose: ((Window) -> Void)?
    var close: ((Window) -> Void)?
    var minimize: ((Window) -> Void)?
    var newWindow: ((pid_t) -> Void)?
    var redraw: (() -> Void)?

    init(iconCache: IconCache = IconCache()) {
        self.iconCache = iconCache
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
        surface.onPage = { [weak self] direction in
            guard let self, self.hasOverflow else { return }
            let nextOffset = max(0, min(self.totalWindows - self.pageSize, self.offset + direction * self.pageSize))
            guard nextOffset != self.offset else { return }
            self.offset = nextOffset
            self.redraw?()
        }
        panel.contentView = surface
    }

    // Keep icons for running apps and pinned launchers, evicting everything else.
    func retainIcons(for running: Set<pid_t>, bundleIDs: Set<String> = []) {
        iconCache.retain(pids: running, bundleIDs: bundleIDs)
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
                let expanded = NSRect(
                    x: tile.frame.minX, y: 0, width: tile.frame.width, height: surface.bounds.height)
                click = drag == nil && expanded.contains(point)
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

    private enum AppKey: Hashable {
        case bundle(String)
        case pid(pid_t)
    }

    private struct LabelKey: Hashable {
        let app: AppKey
        let title: String
    }

    func updateActivity(_ next: AppActivity) {
        activity = next
        for (id, tile) in launchers {
            tile.updateLauncher(next.indicator(for: id))
        }
    }

    // Update only tiles whose notification badge changed, without re-laying out the bar.
    func updateBadges(_ next: [String: String]) {
        guard next != badges else { return }
        badges = next
        for (id, tile) in launchers {
            tile.updateNotification(next[id])
        }
        var badgedApps = Set<String>()
        for tile in tiles {
            guard let app = tile.slot?.app, !app.hasPrefix("pid:") else {
                tile.updateNotification(nil)
                continue
            }
            let badge = badgedApps.insert(app).inserted ? next[app] : nil
            tile.updateNotification(badge)
        }
    }

    fileprivate func windowMenu(for item: Window) -> NSMenu {
        let app = NSRunningApplication(processIdentifier: item.pid)
        let pin = app.flatMap(PinnedApp.from)
        return TileMenu(
            name: item.appName, running: app,
            close: { [weak self] in self?.close?(item) },
            minimize: item.minimized ? nil : { [weak self] in self?.minimize?(item) },
            newWindow: { [weak self] in self?.newWindow?(item.pid) },
            pin: pinAction(pin))
    }

    private func pinAction(_ app: PinnedApp?) -> TileMenu.PinAction? {
        guard let pinStore, let app else { return nil }
        let pinned = pinStore.isPinned(app.id)
        return TileMenu.PinAction(pinned: pinned) {
            pinStore.setPinned(!pinned, app: app)
        }
    }

    private func launcher(_ app: PinnedApp, style: BarStyle, scale: CGFloat) -> Tile {
        let tile = Tile()
        tile.label = hoverLabel
        tile.bar = self
        tile.slot = IconSlot(pin: app.id)
        tile.launcherURL = app.url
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
        tile.configureLauncher(
            name: app.name, icon: iconCache.launcherIcon(for: app, size: style.icon, scale: scale),
            style: style)
        tile.updateNotification(badges[app.id])
        tile.invoke = open
        return tile
    }

    private func displayPins(
        _ pins: [PinnedApp], layout: BarLayout, style: BarStyle, separate: Bool,
        bottomInset: CGFloat, scale: CGFloat
    ) {
        let sameIDs = pins.count == launcherIDs.count && zip(pins, launcherIDs).allSatisfy { $0.id == $1 }
        if !sameIDs || launchers.count != layout.visiblePins {
            let visible = pins.prefix(layout.visiblePins)
            let keep = Set(visible.map(\.id))
            for (id, tile) in launchers where !keep.contains(id) {
                tile.removeFromSuperview()
                launchers[id] = nil
            }
            for app in visible where launchers[app.id] == nil {
                let tile = launcher(app, style: style, scale: scale)
                launchers[app.id] = tile
                surface.addSubview(tile)
            }
            launcherIDs = pins.map(\.id)
            more?.removeFromSuperview()
            more = nil
            if layout.morePins {
                let tile = Tile()
                tile.label = hoverLabel
                tile.hint = HoverText(name: "More pinned apps")
                tile.configureSymbol(iconCache.symbol("ellipsis", scale: scale), label: "More pinned apps")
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
            if index < layout.visiblePins, let tile, tile.image?.size.width != style.icon {
                tile.configureLauncher(
                    name: pins[index].name,
                    icon: iconCache.launcherIcon(for: pins[index], size: style.icon, scale: scale),
                    style: style)
            }
            tile?.edgeBottomInset = bottomInset
            let box = NSRect(x: x + 1, y: bottomInset + 7, width: style.slot - 2, height: style.tileHeight)
            if tile?.frame != box { tile?.frame = box }
        }
        if separate && !pins.isEmpty && layout.count > 0 {
            if separator.superview == nil {
                separator.wantsLayer = true
                separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.23).cgColor
                surface.addSubview(separator)
            }
            separator.frame = NSRect(
                x: 8 + layout.pinWidth - 7, y: bottomInset + 14, width: 1, height: style.height - 28)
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
        bundleIDs: [pid_t: String] = [:], glass: Bool = false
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
        let scale = max(1, screen.backingScaleFactor)
        let bottomInset = atScreenEdge ? style.edge : 0
        let layout = BarLayout(
            total: windows.count, available: area.width - 24, compact: compact, offset: offset,
            pins: pins.count, windowsBeforePins: windowsBeforePins, style: style)
        offset = layout.start
        pageSize = max(1, layout.count)
        totalWindows = windows.count
        hasOverflow = layout.overflow
        surface.glass = glass
        surface.bottomInset = bottomInset
        // Extend the transparent hit area to the very bottom edge of the screen
        // while keeping the visual pill floating at style.edge.
        let frame = NSRect(
            x: floor(area.midX - layout.barWidth / 2),
            y: atScreenEdge ? area.minY : area.minY + style.edge,
            width: layout.barWidth,
            height: style.height + bottomInset)
        if panel.frame != frame {
            hoverLabel.dismiss()
            panel.setFrame(frame, display: false)
        }
        displayPins(
            pins, layout: layout, style: style, separate: windowsBeforePins == nil,
            bottomInset: bottomInset, scale: scale)
        while tiles.count > layout.count {
            let tile = tiles.removeLast()
            tile.recycle()
            if spare.count < 12 { spare.append(tile) }
        }
        while tiles.count < layout.count {
            let tile = spare.popLast() ?? Tile()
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
                button.configureSymbol(
                    iconCache.symbol(back ? "chevron.left" : "chevron.right", scale: scale), label: label)
                surface.addSubview(button)
            }
            button.edgeBottomInset = bottomInset
            button.frame = NSRect(
                x: back ? layout.backOrigin : layout.barWidth - 36, y: bottomInset + 7, width: 28,
                height: style.tileHeight)
            button.isEnabled = back ? offset > 0 : layout.range.upperBound < windows.count
            button.invoke = { [weak self] in
                self?.offset += back ? -layout.count : layout.count
                self?.redraw?()
            }
        }
        arrow(previous, back: true)
        arrow(next, back: false)

        var counts: [LabelKey: Int] = [:]
        counts.reserveCapacity(windows.count)
        var keys: [LabelKey] = []
        keys.reserveCapacity(windows.count)
        var numbers: [Int] = []
        numbers.reserveCapacity(windows.count)
        for window in windows {
            let appKey: AppKey = bundleIDs[window.pid].map(AppKey.bundle) ?? .pid(window.pid)
            let key = LabelKey(app: appKey, title: compact ? "" : window.title)
            let nextNumber = counts[key, default: 0] + 1
            counts[key] = nextNumber
            keys.append(key)
            numbers.append(nextNumber)
        }
        var badgedApps = Set<String>()
        for (slot, index) in layout.range.enumerated() {
            let item = windows[index]
            let tile = tiles[slot]
            let x = layout.windowOrigins[slot]
            let box = NSRect(x: x + 1, y: bottomInset + 7, width: layout.width - 2, height: style.tileHeight)
            if tile.frame != box { tile.frame = box }
            tile.edgeBottomInset = bottomInset
            let badge = counts[keys[index]]! > 1 ? numbers[index] : nil
            let bundleID = bundleIDs[item.pid]
            let notification =
                bundleID.flatMap { id in badgedApps.insert(id).inserted ? badges[id] : nil }
            let icon = iconCache.windowIcon(
                for: item.pid, bundleID: bundleID, size: style.icon, scale: scale)
            tile.bar = self
            tile.slot = IconSlot(window: item, bundleIDs: bundleIDs)
            tile.update(
                item, compact: compact, badge: badge, notification: notification, icon: icon, style: style)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
