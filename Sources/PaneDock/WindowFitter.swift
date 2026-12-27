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
        // Allow macOS tiling margins and apps that round to whole character cells.
        let tolerance: CGFloat = 16
        guard abs(window.minX - frame.minX) <= tolerance,
            abs(window.maxX - frame.maxX) <= tolerance,
            abs(window.minY - frame.minY) <= tolerance,
            abs(window.maxY - frame.maxY) <= tolerance
        else { return nil }
        var result = window
        result.size.height = frame.maxY - reserved - window.minY
        return result.height > 0 && result.height < window.height ? result : nil
    }
}

// Access only from the discovery queue. A user's own move or resize takes
// precedence over the stored frame when changing the size of PaneDock.
final class WindowFitter {
    private struct Adjustment {
        let original: CGRect
        let adjusted: CGRect
    }
    private var applied: [AXUIElement: Adjustment] = [:]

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
            let managed = last?.adjusted == frame
            let original = managed ? last!.original : frame
            if !managed { applied[element] = nil }
            let target = areas.lazy.compactMap { $0.fit(original) }.first
            guard let desired = target ?? (managed ? original : nil), desired != frame else { continue }
            if resize(element, desired.size) {
                applied[element] = target.map { Adjustment(original: original, adjusted: $0) }
            }
        }
    }

    private static func resize(_ element: AXUIElement, _ size: CGSize) -> Bool {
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
