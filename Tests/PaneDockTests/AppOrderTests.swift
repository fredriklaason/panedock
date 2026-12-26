import AppKit
import XCTest

@testable import PaneDock

final class AppOrderTests: XCTestCase {
    let pins = ["Finder", "Zoom", "Browser", "Calendar"].map {
        PinnedApp(id: $0, name: $0, url: URL(fileURLWithPath: "/\($0).app"))
    }
    let ids: [pid_t: String] = [1: "Browser", 2: "Zoom", 3: "Notes", 4: "Editor", 5: "Browser"]
    func windows(_ owners: [pid_t]) -> [Window] {
        owners.enumerated().map { index, pid in
            Window(
                pid: pid, element: AXUIElementCreateApplication(pid_t(index + 900000)),
                appName: ids[pid] ?? "Other", title: "Test \(index)", minimized: false, focused: false)
        }
    }

    func plan(_ order: AppOrder, _ list: [Window], excluding: Set<String> = []) -> AppArrangement {
        AppArrangement(
            order: order, windows: list, pins: pins, excluded: excluding, bundleIDs: ids,
            launchDates: [
                1: Date(timeIntervalSince1970: 1), 2: Date(timeIntervalSince1970: 2),
                4: Date(timeIntervalSince1970: 3), 3: Date(timeIntervalSince1970: 4),
            ])
    }

    func testDefaultAndRestoredModes() {
        XCTAssertEqual(AppOrder(preference: nil), .dock)
        XCTAssertEqual(AppOrder(preference: "unknown"), .dock)
        for option in AppOrder.allCases {
            XCTAssertEqual(AppOrder(preference: option.rawValue), option)
        }
    }

    func testDockOrderIgnoresResponseOrderAndKeepsSiblingWindowsTogether() {
        for pids: [pid_t] in [[3, 1, 4, 2, 1, 5], [2, 4, 1, 1, 3, 5]] {
            let list = windows(pids)
            let layout = plan(.dock, list)
            XCTAssertEqual(layout.pins.map(\.id), ["Finder", "Calendar"])
            XCTAssertEqual(layout.windowsBeforePins, [0, 4])
            XCTAssertEqual(layout.windowIndices.map { list[$0].pid }, [2, 1, 1, 5, 4, 3])
            XCTAssertEqual(
                layout.windowIndices.filter { list[$0].pid == 1 }, list.indices.filter { list[$0].pid == 1 })
        }
    }

    func testAlphabeticalAndLaunchersFirst() {
        let list = windows([3, 1, 4, 2, 1])
        let alphabetical = plan(.alphabetical, list)
        XCTAssertEqual(alphabetical.windowIndices.map { list[$0].pid }, [1, 1, 4, 3, 2])
        XCTAssertEqual(alphabetical.pins.map(\.id), ["Calendar", "Finder"])
        XCTAssertEqual(alphabetical.windowsBeforePins, [2, 3])
        let separate = plan(.launchersFirst, list)
        XCTAssertEqual(separate.pins.map(\.id), ["Finder", "Calendar"])
        XCTAssertNil(separate.windowsBeforePins)
        XCTAssertEqual(separate.windowIndices.map { list[$0].pid }, [1, 1, 2, 4, 3])
    }

    func testHiddenPinStillShowsItsOpenWindowsAlongsideUnpinnedAndUnbundledApps() {
        let list = windows([2, 1, 8, 9])
        let layout = plan(.dock, list, excluding: ["Finder", "Zoom"])
        XCTAssertEqual(layout.pins.map(\.id), ["Calendar"])
        XCTAssertEqual(layout.windowsBeforePins, [1])
        XCTAssertEqual(layout.windowIndices.map { list[$0].pid }, [1, 8, 9, 2])
        XCTAssertEqual(plan(.dock, [], excluding: ["Zoom"]).pins.map(\.id), ["Finder", "Browser", "Calendar"])
    }

    func testMixedPagingKeepsAllButtonsWithinBoundsWithoutOverlap() {
        for width: CGFloat in [360, 720, 1280, 2560] {
            for compact in [true, false] {
                for size in BarStyle.sizes {
                    for gap in BarStyle.gaps {
                        let style = BarStyle(size: size, spacing: gap)
                        var reached = Set<Int>()
                        var offset = 0
                        while offset < 30 {
                            let layout = BarLayout(
                                total: 30, available: width, compact: compact, offset: offset,
                                pins: 15, windowsBeforePins: Array(0..<15), style: style)
                            XCTAssertLessThanOrEqual(layout.barWidth, width)
                            XCTAssertEqual(
                                layout.launcherOrigins.count, layout.visiblePins + (layout.morePins ? 1 : 0))
                            XCTAssertEqual(layout.windowOrigins.count, layout.count)
                            var slots = layout.launcherOrigins.map { ($0, style.slot) }
                            slots += layout.windowOrigins.map { ($0, layout.width) }
                            var x: CGFloat = layout.overflow ? 36 : 8
                            for slot in slots.sorted(by: { $0.0 < $1.0 }) {
                                XCTAssertEqual(slot.0, x)
                                x += slot.1
                            }
                            XCTAssertEqual(x + (layout.overflow ? 36 : 8), layout.barWidth)
                            reached.formUnion(layout.range)
                            guard layout.count > 0 else { return XCTFail("No windows fit") }
                            offset += layout.count
                        }
                        XCTAssertEqual(reached, Set(0..<30))
                    }
                }
            }
        }
    }

    @MainActor func testOpeningAndClosingReplacesLauncherInPlaceAndDispatchesToExactWindow() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        var selected: [Window] = []
        bar.choose = { selected.append($0) }
        func buttons(_ list: [Window]) throws -> [NSButton] {
            let layout = plan(.dock, list)
            bar.display(
                layout.windowIndices.map { list[$0] }, screen: screen, compact: true, pins: layout.pins,
                windowsBeforePins: layout.windowsBeforePins)
            let panel = try XCTUnwrap(
                NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
            return try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }.sorted {
                $0.frame.minX < $1.frame.minX
            }
        }
        let closed = try buttons([])
        XCTAssertEqual(closed.map { $0.accessibilityLabel() }, pins.map(\.name))
        let positions = closed.map(\.frame)
        let opened = try buttons(windows([1]))
        XCTAssertEqual(opened.map(\.frame), positions)
        XCTAssertTrue(opened[3] === closed[3])
        let list = windows([1, 2, 1])
        let multiple = try buttons(list)
        XCTAssertEqual(multiple.count, 5)
        for button in multiple[1...3] { button.performClick(nil) }
        XCTAssertEqual(selected.map(\.title), ["Test 1", "Test 0", "Test 2"])
        let restored = try buttons([])
        XCTAssertEqual(restored.map(\.frame), positions)
        XCTAssertEqual(restored.map { $0.accessibilityLabel() }, pins.map(\.name))
    }
}
