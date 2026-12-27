import AppKit

struct Window {
    let pid: pid_t
    let element: AXUIElement
    let appName: String
    var title: String
    let minimized: Bool
    let focused: Bool
    var frame: CGRect? = nil
    var canFit = false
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

    private static func frame(_ fields: [Any]) -> CGRect? {
        guard CFGetTypeID(fields[3] as CFTypeRef) == AXValueGetTypeID(),
            CFGetTypeID(fields[4] as CFTypeRef) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(fields[3] as! AXValue, .cgPoint, &position),
            AXValueGetValue(fields[4] as! AXValue, .cgSize, &size)
        else { return nil }
        guard position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite,
            size.width > 0, size.height > 0
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    static func supportsRole(_ role: String?) -> Bool {
        role == kAXStandardWindowSubrole || role == kAXDialogSubrole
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
                kAXSizeAttribute, "AXFullScreen",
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
                    minimized: old.minimized, focused: selected, frame: old.frame)
            }
            guard status == .success, let fields, fields.count == 6, supportsRole(role)
            else { return nil }
            return Window(
                pid: app.pid, element: element, appName: app.name,
                title: title(fields[1] as? String ?? "", fallback: app.name),
                minimized: fields[2] as? Bool ?? false,
                focused: selected,
                frame: frame(fields), canFit: role == kAXStandardWindowSubrole && fields[5] as? Bool != true)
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

    private static func isLive(_ window: Window, in root: AXUIElement) -> Bool {
        guard let live = attribute(kAXWindowsAttribute, of: root) as? [AXUIElement],
            live.contains(where: { CFEqual($0, window.element) })
        else { return false }
        // A click can beat discovery. Apply the same role check before acting on
        // a provisional button, including one whose menu was left open.
        guard window.isOpening else { return true }
        AXUIElementSetMessagingTimeout(window.element, 0.18)
        let role = attribute(kAXSubroleAttribute, of: window.element) as? String
        return supportsRole(role)
    }

    // Use the window's own close button so the owning app can ask to save.
    // Never fall back to a keystroke or quitting when a window has gone away.
    static func close(_ window: Window) -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        guard isLive(window, in: root),
            let value = attribute(kAXCloseButtonAttribute, of: window.element),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }
        let button = value as! AXUIElement
        AXUIElementSetMessagingTimeout(button, 0.5)
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    // Select the exact window *before* activating its owner. Activating first can
    // also raise the previous main window. Never activate on a stale selection.
    static func select(_ window: Window) -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        let target = window.element
        guard isLive(window, in: root) else { return false }

        if attribute(kAXMinimizedAttribute, of: target) as? Bool == true {
            guard
                AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    == .success
            else { return false }
        }
        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raised = AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, kAXFocusedWindowAttribute as CFString, target)
        // Some apps expose read-only focus attributes. Check the actual selection.
        let main = attribute(kAXMainWindowAttribute, of: root)
        let focused = attribute(kAXFocusedWindowAttribute, of: root)
        let isMain = main.map { CFEqual($0, target) } ?? false
        let isFocused = focused.map { CFEqual($0, target) } ?? false
        // Default activation may front both a main window and a distinct key
        // window. Skip activation if the app still reports a different one.
        return raised && (isMain || isFocused) && (main == nil || isMain) && (focused == nil || isFocused)
    }

    static func activate(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isHidden else { return false }
        return app.isActive || app.activate(options: [])
    }
}
