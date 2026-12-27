import AppKit
import XCTest

@testable import PaneDock

final class PositionOrderTests: XCTestCase {
    // Primary display on the right, with an offset secondary on the left.
    private let screens = [
        CGRect(x: 0, y: 0, width: 1440, height: 900),
        CGRect(x: -1920, y: 0, width: 1920, height: 1080),
    ]
    private let ids: [pid_t: String] = [41: "Browser", 42: "Editor", 43: "Browser"]

    private func window(_ id: Int, x: CGFloat, y: CGFloat = 40, pid: pid_t = 41) -> Window {
        Window(
            pid: pid, element: AXUIElementCreateApplication(pid_t(910000 + id)), appName: ids[pid]!,
            title: "Tab \(id)", minimized: false, focused: false,
            frame: CGRect(x: x, y: y, width: 400, height: 300))
    }

    private func plan(
        _ windows: [Window], order: AppOrder = .dock, custom: CustomOrder = CustomOrder(),
        displays: [CGRect]? = nil
    ) -> AppArrangement {
        AppArrangement(
            order: order, windows: windows, pins: [], excluded: [], bundleIDs: ids,
            launchDates: [:], custom: custom, screens: displays ?? screens)
    }

    func testOrderWithinAppSurvivesFocusTitleAndMinimizeChanges() {
        let right = window(1, x: 300)
        let left = window(2, x: -1100)
        let previous = [right, left]
        for mode in AppOrder.allCases {
            XCTAssertEqual(plan(previous, order: mode).windowIndices, [1, 0])
        }
        let focused = Window(
            pid: left.pid, element: left.element, appName: left.appName, title: "Another tab",
            minimized: false, focused: true, frame: left.frame)
        let switched = Windows.ordered([focused, right], after: previous)
        XCTAssertEqual(plan(switched).windowIndices, [1, 0])
        let minimized = Window(
            pid: left.pid, element: left.element, appName: left.appName, title: "Changed",
            minimized: true, focused: false, frame: right.frame)
        let next = Windows.ordered([minimized, right], after: previous)
        XCTAssertEqual(plan(next).windowIndices, [1, 0])
        var unknown = focused
        unknown.frame = nil
        let restored = Windows.ordered([right, unknown], after: next)
        XCTAssertEqual(plan(restored).windowIndices, [1, 0])
        XCTAssertFalse(restored[1].canFit)
    }

    func testScreenThenHorizontalCenterThenVerticalCenter() {
        let lower = window(1, x: 60, y: 450)
        let top = window(2, x: 60, y: 10)
        let right = window(3, x: 590, y: 10)
        let left = window(4, x: -300, y: 300)
        XCTAssertEqual(plan([right, lower, top, left]).windowIndices, [3, 2, 1, 0])
        // On stacked displays, the top display wins even when its window is farther right.
        let stacked = [screens[0], screens[0].offsetBy(dx: 0, dy: 900)]
        XCTAssertEqual(plan([lower, window(5, x: 800, y: -800)], displays: stacked).windowIndices, [1, 0])
    }

    func testSpanningWindowUsesLargestIntersectionAndEarlyButtonKeepsItsSlot() {
        let stacked = [screens[0], screens[0].offsetBy(dx: 0, dy: 900)]
        let top = window(1, x: 800, y: -200)
        let bottom = window(2, x: 10, y: -100)
        var pending = window(3, x: 0)
        pending.frame = nil
        pending.isOpening = true
        XCTAssertEqual(plan([bottom, pending, top], displays: stacked).windowIndices, [2, 1, 0])
        XCTAssertEqual(plan([top, pending, bottom], displays: []).windowIndices, [0, 1, 2])
    }

    func testOrderingFramesDoNotMakeDialogsOrFullScreenWindowsResizable() {
        var dialog = window(1, x: 0)
        dialog.frame = CGRect(x: 0, y: 30, width: 1440, height: 870)
        let area = WorkArea(
            screen: screens[0], visible: CGRect(x: 0, y: 0, width: 1440, height: 870), primaryTop: 900,
            atScreenEdge: true,
            style: BarStyle())
        WindowFitter().update([dialog], areas: [area], fresh: [dialog.pid]) { _, _ in
            XCTFail("Position-only frame used for resizing")
            return false
        }
    }

    func testSpatialOrderOverridesSiblingDragOnlyInsideCustomSlots() {
        let items = [window(1, x: -500), window(2, x: 300), window(3, x: 90, pid: 42)]
        var custom = CustomOrder()
        let icons = plan(items).icons
        XCTAssertTrue(custom.move(icons[0], to: icons[2], in: icons, continuing: false))
        XCTAssertEqual(plan(items, order: .custom, custom: custom, displays: []).windowIndices, [1, 2, 0])
        for saved in [custom, CustomOrder(saved: custom.saved)] {
            let layout = plan(items, order: .custom, custom: saved)
            XCTAssertEqual(layout.windowIndices, [0, 2, 1])
            XCTAssertEqual(layout.icons, [icons[0], icons[2], icons[1]])
        }
    }

    @MainActor func testNumberedButtonsFollowTheExactWindowWhenItMoves() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        var selected: [Window] = []
        bar.choose = { selected.append($0) }
        var items = [window(1, x: 450), window(2, x: -700, pid: 43)]
        for expected in [[1, 0], [0, 1]] {
            let layout = plan(items)
            bar.display(
                layout.windowIndices.map { items[$0] }, screen: screen, compact: true, bundleIDs: ids)
            let panel = try XCTUnwrap(
                NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
            let buttons = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }
                .sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(buttons.count, 2)
            selected.removeAll()
            for (index, button) in buttons.enumerated() {
                XCTAssertTrue(button.accessibilityLabel()?.hasPrefix("Browser · \(index + 1) — ") == true)
                button.performClick(nil)
            }
            XCTAssertTrue(selected.elementsEqual(expected.map { items[$0] }, by: { $0.matches($1) }))
            items[0].frame?.origin.x = -1400
        }
    }
}
