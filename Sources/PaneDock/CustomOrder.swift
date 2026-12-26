import ApplicationServices
import Foundation

// Window identity is local to this session. Only bundle identifiers go to disk.
struct IconSlot: Hashable {
    let app: String
    let element: AXUIElement?

    init(pin: String) {
        app = pin
        element = nil
    }

    init(window: Window, bundleIDs: [pid_t: String]) {
        app = bundleIDs[window.pid] ?? "pid:\(window.pid)"
        element = window.element
    }
}

struct CustomOrder {
    private var slots: [IconSlot]

    init(saved: [String] = []) {
        slots = saved.map(IconSlot.init(pin:))
    }

    var saved: [String] {
        slots.map(\.app).filter { !$0.hasPrefix("pid:") }
    }

    // Match surviving windows first. After a relaunch, fill the saved slots for
    // each app from left to right. Additional windows follow the last sibling.
    func arranged(_ items: [IconSlot]) -> [IconSlot] {
        guard !slots.isEmpty else { return items }
        let live = Set(items)
        var placed: [IconSlot: Int] = [:]
        var vacant: [String: [Int]] = [:]
        var last: [String: Int] = [:]
        for index in slots.indices.reversed() {
            let slot = slots[index]
            if last[slot.app] == nil { last[slot.app] = index }
            if slot.element != nil && live.contains(slot) {
                placed[slot] = index
            } else {
                vacant[slot.app, default: []].append(index)
            }
        }
        for item in items where placed[item] == nil {
            placed[item] = vacant[item.app]?.popLast() ?? last[item.app] ?? slots.count
        }
        return items.sorted { placed[$0]! < placed[$1]! }
    }

    // The target is the last neighbor crossed. Use the complete order here so
    // paging or an overflow menu never discards the positions of hidden items.
    mutating func move(_ source: IconSlot, to target: IconSlot, in current: [IconSlot], continuing: Bool)
        -> Bool
    {
        guard source != target, let from = current.firstIndex(of: source),
            let to = current.firstIndex(of: target)
        else { return false }
        var result = current
        result.insert(result.remove(at: from), at: to)
        if continuing {
            let visible = Set(current.map(\.app))
            for (index, slot) in slots.enumerated() where !visible.contains(slot.app) {
                result.insert(IconSlot(pin: slot.app), at: min(index, result.count))
            }
        }
        slots = result
        return true
    }
}
