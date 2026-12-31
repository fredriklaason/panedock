import AppKit

struct Window {
    let pid: pid_t
    let element: AXUIElement
    let appName: String
    var title: String
    let minimized: Bool
    var focused: Bool
    var frame: CGRect? = nil
    var canFit = false
    var fullScreen = false
    var isOpening = false

    func matches(_ other: Window) -> Bool {
        pid == other.pid && CFEqual(element, other.element)
    }
}

struct Application {
    let pid: pid_t
    let name: String
    let active: Bool
    var bundleID: String?
}

enum Windows {
    static func title(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    static func readTitle(_ element: AXUIElement) -> String? {
        attribute(kAXTitleAttribute, of: element) as? String
    }

    static func attribute(_ key: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func size(from field: Any) -> CGSize? {
        guard CFGetTypeID(field as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(field as! AXValue, .cgSize, &size),
            size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0
        else { return nil }
        return size
    }

    private static func frame(_ fields: [Any]) -> CGRect? {
        guard CFGetTypeID(fields[3] as CFTypeRef) == AXValueGetTypeID(),
            let size = size(from: fields[4]), size.width > 0, size.height > 0
        else { return nil }
        var position = CGPoint.zero
        guard AXValueGetValue(fields[3] as! AXValue, .cgPoint, &position),
            position.x.isFinite, position.y.isFinite
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func hasElement(_ field: Any?) -> Bool {
        guard let field else { return false }
        return CFGetTypeID(field as CFTypeRef) == AXUIElementGetTypeID()
    }

    static func supportsRole(_ role: String?) -> Bool {
        role == kAXStandardWindowSubrole || role == kAXDialogSubrole
    }

    // Filter tiny borderless overlay pills (e.g. macOS input-source "SE"/Caps Lock
    // cursor indicators, accent pickers, tooltips) that report AXStandardWindow.
    static func isOverlay(size: CGSize?, minimized: Bool, hasCloseButton: Bool) -> Bool {
        guard !minimized, !hasCloseButton, let size else { return false }
        return size.height < 64 || (size.width < 160 && size.height < 100)
    }

    static func supportsWindow(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.18)
        let keys = [kAXSubroleAttribute, kAXSizeAttribute, kAXCloseButtonAttribute] as CFArray
        var values: CFArray?
        if AXUIElementCopyMultipleAttributeValues(element, keys, [], &values) == .success,
            let fields = values as? [Any], fields.count == 3
        {
            guard supportsRole(fields[0] as? String) else { return false }
            return !isOverlay(
                size: size(from: fields[1]), minimized: false, hasCloseButton: hasElement(fields[2]))
        }
        guard supportsRole(attribute(kAXSubroleAttribute, of: element) as? String) else { return false }
        let rawSize = attribute(kAXSizeAttribute, of: element).flatMap(size(from:))
        return !isOverlay(
            size: rawSize, minimized: false,
            hasCloseButton: hasElement(attribute(kAXCloseButtonAttribute, of: element)))
    }

    struct Snapshot {
        var windows: [Window]
        var incomplete: Bool
    }

    static func read(_ app: Application, previous: [Window] = []) -> Snapshot? {
        let root = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(root, 0.18)
        let elements: [AXUIElement]
        let focused: CFTypeRef?
        var attributes: CFArray?
        if app.active,
            AXUIElementCopyMultipleAttributeValues(
                root, [kAXWindowsAttribute, kAXFocusedWindowAttribute] as CFArray, [], &attributes) == .success,
            let result = attributes as? [Any], result.count == 2, let list = result[0] as? [AXUIElement]
        {
            elements = list
            focused = result[1] as CFTypeRef
        } else {
            // Some AX providers only support individual attribute reads.
            guard let list = attribute(kAXWindowsAttribute, of: root) as? [AXUIElement] else { return nil }
            elements = list
            focused = app.active ? attribute(kAXFocusedWindowAttribute, of: root) : nil
        }
        let keys =
            [
                kAXSubroleAttribute, kAXTitleAttribute, kAXMinimizedAttribute, kAXPositionAttribute,
                kAXSizeAttribute, "AXFullScreen", kAXCloseButtonAttribute,
            ] as CFArray
        return snapshot(app, elements: elements, focused: focused, previous: previous) { element in
            AXUIElementSetMessagingTimeout(element, 0.18)
            var values: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(element, keys, [], &values)
            return (status, values as? [Any])
        }
    }

    // A multiple-attribute read can also succeed with an error in the role field.
    private static func timedOut(_ field: Any?) -> Bool {
        guard let field, CFGetTypeID(field as CFTypeRef) == AXValueGetTypeID() else { return false }
        var error = AXError.success
        return AXValueGetValue(field as! AXValue, .axError, &error) && error == .cannotComplete
    }

    static func snapshot(
        _ app: Application, elements: [AXUIElement], focused: CFTypeRef?, previous: [Window],
        details: (AXUIElement) -> (AXError, [Any]?)
    ) -> Snapshot {
        var incomplete = false
        let windows = elements.compactMap { element -> Window? in
            let (status, fields) = details(element)
            let selected = focused.map { CFEqual($0, element) } ?? false
            let role = fields?.first as? String
            if status == .cannotComplete || (status == .success && role == nil && timedOut(fields?.first)) {
                // The app still lists this exact window. Keep its slot through a
                // timeout, but never resize it using an old frame.
                incomplete = true
                guard let old = previous.first(where: { CFEqual($0.element, element) }) else { return nil }
                return Window(
                    pid: app.pid, element: element, appName: app.name, title: old.title,
                    minimized: old.minimized, focused: selected, frame: old.frame, fullScreen: old.fullScreen)
            }
            guard status == .success, let fields, fields.count >= 6, supportsRole(role)
            else { return nil }
            let minimized = fields[2] as? Bool ?? false
            let hasCloseButton = fields.count > 6 && hasElement(fields[6])
            if isOverlay(size: size(from: fields[4]), minimized: minimized, hasCloseButton: hasCloseButton) {
                return nil
            }
            let isFullScreen = fields[5] as? Bool == true
            return Window(
                pid: app.pid, element: element, appName: app.name,
                title: title(fields[1] as? String ?? "", fallback: app.name),
                minimized: minimized,
                focused: selected,
                frame: frame(fields), canFit: role == kAXStandardWindowSubrole && !isFullScreen,
                fullScreen: isFullScreen)
        }
        return Snapshot(windows: windows, incomplete: incomplete)
    }

    // AX lists often come back in front-to-back order. A click must not move its button.
    static func ordered(_ fresh: [Window], after previous: [Window]) -> [Window] {
        var live = Dictionary(fresh.map { ($0.element, $0) }, uniquingKeysWith: { first, _ in first })
        var groups: [pid_t: [Window]] = [:]
        var order: [pid_t] = []
        func append(_ item: Window) {
            if groups[item.pid] == nil { order.append(item.pid) }
            groups[item.pid, default: []].append(item)
        }
        for old in previous {
            guard var item = live.removeValue(forKey: old.element) else { continue }
            // Minimized windows may report the Dock's location or no frame at all.
            // Retain the last position for ordering only, never for a resize.
            if item.minimized || item.frame == nil, let previousFrame = old.frame {
                item.frame = previousFrame
                item.canFit = false
            }
            append(item)
        }
        for window in fresh {
            if let item = live.removeValue(forKey: window.element) { append(item) }
        }
        let result = order.flatMap { groups[$0] ?? [] }
        return result
    }

    private static func liveWindows(for window: Window, in root: AXUIElement) -> [AXUIElement]? {
        guard let live = attribute(kAXWindowsAttribute, of: root) as? [AXUIElement],
            live.contains(where: { CFEqual($0, window.element) })
        else { return nil }
        // A click can beat discovery. Apply the same role check before acting on
        // a provisional button, including one whose menu was left open.
        guard window.isOpening else { return live }
        return supportsWindow(window.element) ? live : nil
    }

    // Use the window's own close button so the owning app can ask to save.
    // Never fall back to a keystroke or quitting when a window has gone away.
    static func close(_ window: Window) -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        guard liveWindows(for: window, in: root) != nil,
            let value = attribute(kAXCloseButtonAttribute, of: window.element),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }
        let button = value as! AXUIElement
        AXUIElementSetMessagingTimeout(button, 0.5)
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    static func minimize(_ window: Window) -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        guard liveWindows(for: window, in: root) != nil else { return false }
        AXUIElementSetMessagingTimeout(window.element, 0.35)
        return AXUIElementSetAttributeValue(
            window.element, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    // Trigger the app's own Cmd+N menu item (language-independent) to open a new window.
    static func openNewWindow(for pid: pid_t) -> Bool {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        guard let barRef = attribute(kAXMenuBarAttribute, of: root),
            CFGetTypeID(barRef) == AXUIElementGetTypeID()
        else { return false }
        let bar = barRef as! AXUIElement
        AXUIElementSetMessagingTimeout(bar, 0.25)
        guard let menus = attribute(kAXChildrenAttribute, of: bar) as? [AXUIElement] else { return false }
        // File menu is typically index 2 (Apple=0, App=1, File=2); check first 4 top menus.
        for menuBarItem in menus.dropFirst().prefix(4) {
            AXUIElementSetMessagingTimeout(menuBarItem, 0.2)
            guard let submenus = attribute(kAXChildrenAttribute, of: menuBarItem) as? [AXUIElement],
                let menu = submenus.first,
                let items = attribute(kAXChildrenAttribute, of: menu) as? [AXUIElement]
            else { continue }
            for item in items {
                AXUIElementSetMessagingTimeout(item, 0.15)
                var values: CFArray?
                let keys = [
                    kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute, kAXEnabledAttribute,
                ] as CFArray
                guard AXUIElementCopyMultipleAttributeValues(item, keys, [], &values) == .success,
                    let fields = values as? [Any], fields.count == 3,
                    (fields[0] as? String)?.uppercased() == "N",
                    (fields[1] as? Int ?? -1) == 0,
                    fields[2] as? Bool != false
                else { continue }
                return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    private static func selectionState(of root: AXUIElement) -> (main: CFTypeRef?, focused: CFTypeRef?) {
        var values: CFArray?
        if AXUIElementCopyMultipleAttributeValues(
            root, [kAXMainWindowAttribute, kAXFocusedWindowAttribute] as CFArray, [], &values) == .success,
            let fields = values as? [Any], fields.count == 2
        {
            let valid: (Any) -> CFTypeRef? = { value in
                let ref = value as CFTypeRef
                return CFGetTypeID(ref) == AXUIElementGetTypeID() ? ref : nil
            }
            return (valid(fields[0]), valid(fields[1]))
        }
        return (attribute(kAXMainWindowAttribute, of: root), attribute(kAXFocusedWindowAttribute, of: root))
    }

    static func acceptSelection(
        target: AXUIElement, raised: Bool, wasMinimized: Bool, main: CFTypeRef?, focused: CFTypeRef?,
        live: [AXUIElement]
    ) -> Bool {
        guard raised else { return false }
        let isMain = main.map { CFEqual($0, target) } ?? false
        let isFocused = focused.map { CFEqual($0, target) } ?? false
        // A sheet or attached dialog on the target window can hold focus while
        // the target is main; only reject when focus stays on another top-level window.
        let focusedIsOtherWindow = focused.map { current in
            !CFEqual(current, target) && live.contains { CFEqual($0, current) }
        } ?? false
        if (isMain || isFocused) && (main == nil || isMain) && !focusedIsOtherWindow {
            return true
        }
        // Un-minimizing can update main/focused asynchronously after activation.
        return wasMinimized && main == nil && focused == nil
    }

    // Select the exact window *before* activating its owner. Activating first can
    // also raise the previous main window. Never activate on a stale selection.
    static func select(_ window: Window) -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        let target = window.element
        guard let live = liveWindows(for: window, in: root) else { return false }
        AXUIElementSetMessagingTimeout(target, 0.35)

        let wasMinimized = attribute(kAXMinimizedAttribute, of: target) as? Bool == true
        if wasMinimized {
            guard
                AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    == .success
            else { return false }
        }
        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raised = AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, kAXFocusedWindowAttribute as CFString, target)
        // Some apps expose read-only focus attributes. Check the actual selection in one call.
        let state = selectionState(of: root)
        return acceptSelection(
            target: target, raised: raised, wasMinimized: wasMinimized,
            main: state.main, focused: state.focused, live: live)
    }

    static func activate(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isHidden else { return false }
        return app.isActive || app.activate(options: [])
    }
}
