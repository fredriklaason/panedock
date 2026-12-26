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
    }

    let icons: [IconSlot]
    let windowIndices: [Int]
    let pins: [PinnedApp]
    // nil selects the separate launcher section with a divider.
    let windowsBeforePins: [Int]?

    init(
        order: AppOrder, windows: [Window], pins: [PinnedApp], excluded: Set<String>,
        bundleIDs: [pid_t: String], launchDates: [pid_t: Date], custom: CustomOrder = CustomOrder()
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
                groups.append(Group(name: window.appName, pin: nil, indices: [index]))
            }
        }

        // Resolve startup ties independently of the order AX responses arrive in.
        func launchedFirst(_ a: Group, _ b: Group) -> Bool {
            let left = windows[a.indices[0]].pid
            let right = windows[b.indices[0]].pid
            let lhs = launchDates[left] ?? .distantPast
            let rhs = launchDates[right] ?? .distantPast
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
        icons = order == .custom ? custom.arranged(items) : items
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
}
