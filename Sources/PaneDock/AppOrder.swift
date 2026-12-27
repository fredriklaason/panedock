import Foundation

enum AppOrder: String, CaseIterable {
    case dock, alphabetical, launchersFirst, custom

    var title: String {
        switch self {
        case .dock: "macOS Dock Order"
        case .alphabetical: "Alphabetical"
        case .launchersFirst: "Launchers First"
        case .custom: "Custom"
        }
    }

    init(preference: String?) {
        self = preference.flatMap(Self.init(rawValue:)) ?? .dock
    }
}

// Store positions without window titles. Focus, title and minimize changes
// reuse this plan with the latest window snapshots.
struct AppArrangement {
    private enum Owner: Hashable {
        case bundle(String)
        case process(pid_t)
    }

    private struct Group {
        let name: String
        let pin: PinnedApp?
        var indices: [Int] = []
        var launchDate: Date? = nil
        var pid: pid_t = 0
    }

    struct RunningApp {
        let app: PinnedApp
        let pid: pid_t
        let launchDate: Date
    }

    let icons: [IconSlot]
    let windowIndices: [Int]
    let pins: [PinnedApp]
    // nil selects the separate launcher section with a divider.
    let windowsBeforePins: [Int]?

    init(
        order: AppOrder, windows: [Window], pins: [PinnedApp], excluded: Set<String>,
        bundleIDs: [pid_t: String], launchDates: [pid_t: Date], custom: CustomOrder = CustomOrder(),
        screens: [CGRect] = [], runningApps: [RunningApp] = []
    ) {
        var groups: [Group] = []
        var positions: [Owner: Int] = [:]
        for pin in pins where !excluded.contains(pin.id) {
            positions[.bundle(pin.id)] = groups.count
            groups.append(Group(name: pin.name, pin: pin))
        }
        let pinnedCount = groups.count
        for (index, window) in windows.enumerated() {
            let key = bundleIDs[window.pid].map(Owner.bundle) ?? .process(window.pid)
            if let position = positions[key] {
                groups[position].indices.append(index)
            } else {
                positions[key] = groups.count
                groups.append(
                    Group(
                        name: window.appName, pin: nil, indices: [index],
                        launchDate: launchDates[window.pid] ?? .distantPast, pid: window.pid))
            }
        }
        // Keep unpinned running apps with 0 visible windows (closed last window,
        // hidden via Cmd+H, or windows on another Space) in their launch-order slot.
        for running in runningApps {
            let key = Owner.bundle(running.app.id)
            guard positions[key] == nil else { continue }
            positions[key] = groups.count
            groups.append(
                Group(
                    name: running.app.name, pin: running.app, indices: [],
                    launchDate: running.launchDate, pid: running.pid))
        }

        // Resolve startup ties independently of the order AX responses arrive in.
        func launchedFirst(_ a: Group, _ b: Group) -> Bool {
            let left = a.indices.first.map { windows[$0].pid } ?? a.pid
            let right = b.indices.first.map { windows[$0].pid } ?? b.pid
            let lhs = a.indices.first.map { launchDates[windows[$0].pid] ?? .distantPast }
                ?? a.launchDate ?? .distantPast
            let rhs = b.indices.first.map { launchDates[windows[$0].pid] ?? .distantPast }
                ?? b.launchDate ?? .distantPast
            return lhs == rhs ? left < right : lhs < rhs
        }
        switch order {
        case .dock, .custom:
            groups[pinnedCount...].sort(by: launchedFirst)
        case .alphabetical:
            groups.sort { a, b in
                let comparison = a.name.localizedStandardCompare(b.name)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                if let pin = a.pin { return b.pin.map { pin.id < $0.id } ?? true }
                return b.pin == nil && launchedFirst(a, b)
            }
        case .launchersFirst:
            let closed = groups.filter { $0.indices.isEmpty }
            groups = closed + groups.filter { !$0.indices.isEmpty }.sorted(by: launchedFirst)
        }
        var items: [IconSlot] = []
        var byWindow: [IconSlot: Int] = [:]
        var byPin: [String: PinnedApp] = [:]
        for group in groups {
            if group.indices.isEmpty, let pin = group.pin {
                items.append(IconSlot(pin: pin.id))
                byPin[pin.id] = pin
            } else {
                for index in group.indices {
                    let item = IconSlot(window: windows[index], bundleIDs: bundleIDs)
                    items.append(item)
                    byWindow[item] = index
                }
            }
        }
        if order == .custom { items = custom.arranged(items) }
        if !screens.isEmpty, groups.contains(where: { $0.indices.count > 1 }) {
            Self.orderByPosition(&items, windows: windows, byWindow: byWindow, screens: screens)
        }
        icons = items
        var indices: [Int] = []
        var launchers: [PinnedApp] = []
        var preceding: [Int] = []
        for item in icons {
            if let index = byWindow[item] {
                indices.append(index)
            } else if let pin = byPin[item.app] {
                launchers.append(pin)
                preceding.append(indices.count)
            }
        }
        windowIndices = indices
        self.pins = launchers
        windowsBeforePins = order == .launchersFirst ? nil : preceding
    }

    // Refill each app's existing slots, even when other apps sit between them.
    // Unknown positions (e.g. early launch buttons) stay in their own slots.
    private static func orderByPosition(
        _ items: inout [IconSlot], windows: [Window], byWindow: [IconSlot: Int], screens: [CGRect]
    ) {
        // AppKit screens start at the bottom left. AX starts at the primary display's top left.
        let top = screens[0].maxY
        let displays = screens.map {
            CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height)
        }.sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }

        func displayIndex(for frame: CGRect) -> Int {
            var best = 0
            var largest: CGFloat = 0
            for (index, display) in displays.enumerated() {
                let overlap = display.intersection(frame)
                let area = overlap.width * overlap.height
                if area > largest {
                    largest = area
                    best = index
                }
            }
            return best
        }

        typealias Placement = (slot: Int, icon: IconSlot, key: (Int, CGFloat, CGFloat))
        let slots = Dictionary(grouping: items.indices, by: { items[$0].app })
        for indices in slots.values where indices.count > 1 {
            let placed = indices.compactMap { slot -> Placement? in
                let icon = items[slot]
                guard let index = byWindow[icon], let frame = windows[index].frame else { return nil }
                return (slot, icon, (displayIndex(for: frame), frame.midX, frame.midY))
            }
            for (destination, source) in zip(placed, placed.sorted(by: { $0.key < $1.key })) {
                items[destination.slot] = source.icon
            }
        }
    }
}
