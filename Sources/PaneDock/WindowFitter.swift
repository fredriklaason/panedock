import AppKit

// Accessibility positions have a top-left origin on the primary display.
struct WorkArea: Equatable {
    let frame: CGRect
    let reserved: CGFloat

    init(screen: CGRect, visible: CGRect, primaryTop: CGFloat, atScreenEdge: Bool, style: BarStyle) {
        let bottom = atScreenEdge ? screen.minY : visible.minY
        frame = CGRect(
            x: visible.minX, y: primaryTop - visible.maxY,
            width: visible.width, height: visible.maxY - bottom)
        reserved = style.reserved
    }

    func fit(_ window: CGRect) -> CGRect? {
        // Fit maximized and full-height tiled windows (halves, thirds) while
        // allowing macOS tiling margins and character-cell rounding.
        let tolerance: CGFloat = 16
        guard window.minX >= frame.minX - tolerance,
            window.maxX <= frame.maxX + tolerance,
            window.width >= frame.width * 0.25,
            abs(window.minY - frame.minY) <= tolerance,
            abs(window.maxY - frame.maxY) <= tolerance
        else { return nil }
        var result = window
        result.size.height = floor(frame.maxY - reserved - window.minY)
        return result.height > 0 && result.height < window.height ? result : nil
    }
}

// Access only from the fitting queue. A user's own move or resize takes
// precedence over the stored frame when changing the size of PaneDock.
final class WindowFitter {
    private struct Adjustment {
        let original: CGRect
        let adjusted: CGRect
    }
    private var applied: [AXUIElement: Adjustment] = [:]

    // Apps such as Terminal snap heights downward to whole character cells.
    private static func matchesAdjusted(_ expected: CGRect, _ actual: CGRect) -> Bool {
        abs(expected.minX - actual.minX) <= 2
            && abs(expected.minY - actual.minY) <= 2
            && abs(expected.width - actual.width) <= 2
            && actual.height <= expected.height + 2
            && actual.height >= expected.height - 24
    }

    func update(
        _ windows: [Window], areas: [WorkArea], fresh: Set<pid_t>,
        resize: (AXUIElement, CGSize) -> Bool = WindowFitter.resize
    ) {
        let live = Set(windows.map(\.element))
        applied = applied.filter { live.contains($0.key) }
        for window in windows where fresh.contains(window.pid) && !window.minimized {
            guard window.canFit, let frame = window.frame else { continue }
            let element = window.element
            let last = applied[element]
            let managed = last.map { Self.matchesAdjusted($0.adjusted, frame) } ?? false
            let original = managed ? last!.original : frame
            if !managed { applied[element] = nil }
            let target = areas.lazy.compactMap { $0.fit(original) }.first
            guard let desired = target ?? (managed ? original : nil) else { continue }
            if target != nil && managed && Self.matchesAdjusted(desired, frame) { continue }
            if target == nil && abs(desired.height - frame.height) <= 2 {
                applied[element] = nil
                continue
            }
            if resize(element, desired.size) {
                applied[element] = target.map { Adjustment(original: original, adjusted: $0) }
            }
        }
    }

    func prune(keeping live: Set<AXUIElement>) {
        applied = applied.filter { live.contains($0.key) }
    }

    func restoreAll(resize: (AXUIElement, CGSize) -> Bool = WindowFitter.resize) {
        let current = applied
        applied.removeAll()
        for (element, record) in current {
            _ = resize(element, record.original.size)
        }
    }

    private static func resize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var writable: DarwinBoolean = false
        let key = kAXSizeAttribute as CFString
        guard AXUIElementIsAttributeSettable(element, key, &writable) == .success, writable.boolValue else {
            return false
        }
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, key, value) == .success
    }
}
