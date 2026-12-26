import Foundation

struct BarStyle: Equatable {
    static let sizes = [24, 30, 36, 44, 52, 60]
    static let gaps = [-4, 0, 6]
    let icon: CGFloat
    let gap: CGFloat
    init(size: Int = 36, spacing: Int = 0) {
        icon = CGFloat(Self.sizes.contains(size) ? size : 36)
        gap = CGFloat(Self.gaps.contains(spacing) ? spacing : 0)
    }
    var height: CGFloat { icon + 24 }
    var tileHeight: CGFloat { height - 14 }
    var slot: CGFloat { icon + 16 + gap }
    var edge: CGFloat { 6 }
    var reserved: CGFloat { height + edge * 2 }
}

struct BarLayout {
    let count: Int
    let width: CGFloat
    let overflow: Bool
    let start: Int
    let visiblePins: Int
    let morePins: Bool
    let pinWidth: CGFloat
    let launcherOrigins: [CGFloat]
    let windowOrigins: [CGFloat]
    let backOrigin: CGFloat

    init(
        total: Int, available: CGFloat, compact: Bool, offset: Int,
        pins: Int = 0, windowsBeforePins: [Int]? = nil, style: BarStyle = BarStyle()
    ) {
        let usable = max(1, available - 16)
        let mixed = windowsBeforePins != nil
        let minimum: CGFloat = compact ? style.slot - (mixed ? 0 : 4) : 128 + style.icon - 36 + style.gap
        let divider: CGFloat = total > 0 && !mixed ? 13 : 0
        // Use the entire strip when it fits. Under pressure keep at least one
        // window and both paging controls reachable alongside the ellipsis.
        let fits = CGFloat(total) * minimum + CGFloat(pins) * style.slot <= usable
        let budget =
            total == 0 || (mixed && fits) ? usable : max(0, min(usable * 0.42, usable - minimum - 56 - divider))
        let capacity = max(0, Int(budget / style.slot))
        morePins = pins > capacity
        visiblePins = morePins ? max(0, capacity - 1) : pins
        pinWidth = pins == 0 ? 0 : CGFloat(visiblePins + (morePins ? 1 : 0)) * style.slot + divider
        overflow = CGFloat(total) * minimum > usable - pinWidth
        let area = max(1, usable - pinWidth - (overflow ? 56 : 0))
        count = min(total, max(1, Int(area / minimum)))
        width = min(
            compact ? style.slot : 168 + style.icon - 36 + style.gap, floor(area / CGFloat(max(count, 1))))
        start = min(max(0, offset), total - count)
        backOrigin = 8 + (mixed ? 0 : pinWidth)
        let first = backOrigin + (overflow ? 28 : 0)
        var launchers: [CGFloat] = []
        var windows: [CGFloat] = []
        let slots = visiblePins + (morePins ? 1 : 0)
        if let windowsBeforePins {
            // Merge fixed-width launchers with the visible page of window buttons.
            var x = first
            for index in 0...count {
                while launchers.count < slots
                    && (index == count || windowsBeforePins[launchers.count] <= start + index)
                {
                    launchers.append(x)
                    x += style.slot
                }
                if index < count {
                    windows.append(x)
                    x += width
                }
            }
        } else {
            for index in 0..<slots { launchers.append(8 + CGFloat(index) * style.slot) }
            for index in 0..<count { windows.append(first + CGFloat(index) * width) }
        }
        launcherOrigins = launchers
        windowOrigins = windows
    }

    var range: Range<Int> { start..<(start + count) }
    var barWidth: CGFloat { CGFloat(count) * width + 16 + pinWidth + (overflow ? 56 : 0) }
}
