import AppKit
import XCTest

@testable import PaneDock

final class DragTests: XCTestCase {
    let ids: [pid_t: String] = [91: "Browser", 92: "Editor"]
    func window(_ pid: pid_t, _ number: pid_t) -> Window {
        Window(
            pid: pid, element: AXUIElementCreateApplication(900000 + number),
            appName: ids[pid]!, title: "Test \(number)", minimized: false, focused: false)
    }

    func testIndependentWindowsAndPinnedAppsAcrossLaunches() {
        let list = [window(91, 1), window(91, 2), window(92, 3)]
        let pins = ["Finder", "Browser", "Editor", "Music"].map {
            PinnedApp(id: $0, name: $0, url: Bundle.main.bundleURL)
        }
        var order = CustomOrder()
        func plan(_ items: [Window]) -> AppArrangement {
            AppArrangement(
                order: .custom, windows: items, pins: pins, excluded: [],
                bundleIDs: ids, launchDates: [:], custom: order)
        }
        let initial = plan(list).icons
        XCTAssertTrue(order.move(initial[2], to: initial[4], in: initial, continuing: false))
        XCTAssertEqual(plan(list).icons, [initial[0], initial[1], initial[3], initial[4], initial[2]])
        XCTAssertEqual(plan([list[1], list[2]]).icons, [initial[0], initial[3], initial[4], initial[2]])
        XCTAssertEqual(plan([]).pins.map(\.id), ["Finder", "Browser", "Editor", "Music"])
        XCTAssertTrue(order.move(initial[4], to: initial[0], in: plan(list).icons, continuing: true))
        XCTAssertEqual(order.saved, ["Music", "Finder", "Browser", "Editor", "Browser"])
        order = CustomOrder(saved: order.saved)
        let reopened = plan([window(91, 4), window(92, 5), window(91, 6)])
        XCTAssertEqual(reopened.icons.map(\.app), order.saved)
        XCTAssertEqual(reopened.windowIndices, [0, 1, 2])
        XCTAssertEqual(reopened.windowsBeforePins, [0, 0])
    }

    func testCustomOrderRetainsAbsentAppsAndIgnoresInvalidDrops() {
        let pins = ["a", "b", "c", "d"].map(IconSlot.init(pin:))
        var order = CustomOrder(saved: pins.map(\.app))
        let visible = [pins[0], pins[2], pins[3]]
        XCTAssertFalse(order.move(pins[0], to: pins[0], in: visible, continuing: true))
        XCTAssertFalse(order.move(pins[1], to: pins[2], in: visible, continuing: true))
        XCTAssertEqual(order.saved, ["a", "b", "c", "d"])
        XCTAssertTrue(order.move(pins[3], to: pins[0], in: visible, continuing: true))
        XCTAssertEqual(order.arranged(pins).map(\.app), ["d", "b", "a", "c"])
        XCTAssertEqual(order.arranged(visible).map(\.app), ["d", "a", "c"])
    }

    @MainActor func testMouseTrackingClickDragAndCancellation() throws {
        let app = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        var moves: [[IconSlot]] = []
        var clicks: [String] = []
        bar.moveIcon = { moves.append([$0, $1]) }
        bar.choose = { clicks.append($0.title) }
        let pin = PinnedApp(id: "Finder", name: "Finder", url: Bundle.main.bundleURL)
        let list = [window(91, 1), window(91, 2)]
        let one = IconSlot(window: list[0], bundleIDs: ids)
        let two = IconSlot(window: list[1], bundleIDs: ids)
        let launcher = IconSlot(pin: pin.id)
        for compact in [true, false] {
            moves.removeAll()
            clicks.removeAll()
            bar.display(
                list, screen: screen, compact: compact, pins: [pin], windowsBeforePins: [1], bundleIDs: ids)
            let panel = try XCTUnwrap(
                app.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
            let view = try XCTUnwrap(panel.contentView)
            let buttons = view.subviews.compactMap { $0 as? NSButton }.sorted { $0.frame.minX < $1.frame.minX }
            let frames = buttons.map(\.frame)
            let points = frames.map { view.convert(NSPoint(x: $0.midX, y: $0.midY), to: nil) }
            func event(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: at, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            }
            func gesture(_ from: Int, _ over: NSPoint, _ up: NSPoint) {
                app.postEvent(event(.leftMouseUp, up), atStart: true)
                app.postEvent(event(.leftMouseDragged, over), atStart: true)
                buttons[from].mouseDown(with: event(.leftMouseDown, points[from]))
            }
            let jitter = NSPoint(x: points[0].x + 1, y: points[0].y)
            gesture(0, jitter, jitter)
            XCTAssertEqual(clicks, ["Test 1"])
            let drift = NSPoint(x: points[0].x + 4, y: points[0].y + 6)
            app.postEvent(event(.leftMouseUp, drift), atStart: true)
            buttons[0].mouseDown(with: event(.leftMouseDown, points[0]))
            gesture(0, drift, drift)
            XCTAssertEqual(clicks, ["Test 1", "Test 1", "Test 1"])
            XCTAssertEqual(buttons[0].accessibilityHelp(), "Open")
            clicks.removeAll()
            gesture(0, jitter, points[2])
            gesture(0, points[2], points[0])
            gesture(2, points[0], NSPoint(x: points[0].x, y: 200))
            XCTAssertTrue(moves.isEmpty)
            gesture(0, points[2], points[2])
            gesture(1, points[0], points[0])
            gesture(2, points[1], points[1])
            XCTAssertEqual(moves, [[one, two], [launcher, one], [two, launcher]])
            XCTAssertTrue(clicks.isEmpty)
            XCTAssertEqual(buttons.map(\.frame), frames)
            XCTAssertFalse(buttons.contains(where: \.isHighlighted))
            XCTAssertFalse(panel.isKeyWindow)
        }
    }
}
