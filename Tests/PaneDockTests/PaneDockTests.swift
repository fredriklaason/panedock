import AppKit
import XCTest

@testable import PaneDock

final class PaneDockTests: XCTestCase {
    func testBarFitsDisplayAndEveryWindowIsReachable() {
        for width: CGFloat in [320, 740, 1280, 2560] {
            for compact in [true, false] {
                for total in [1, 3, 10, 64, 250] {
                    var reached = Set<Int>()
                    var offset = 0
                    repeat {
                        let bar = BarLayout(total: total, available: width, compact: compact, offset: offset)
                        XCTAssertLessThanOrEqual(bar.barWidth, width)
                        XCTAssertGreaterThanOrEqual(bar.width, compact ? 48 : 128)
                        reached.formUnion(bar.range)
                        offset += bar.count
                    } while offset < total
                    XCTAssertEqual(reached, Set(0..<total))
                }
            }
        }
    }

    func testClosedWindowsClampLastPage() {
        XCTAssertEqual(BarLayout(total: 0, available: 500, compact: false, offset: 11).range, 0..<0)
        XCTAssertEqual(BarLayout(total: 2, available: 500, compact: false, offset: 11).range, 0..<2)
    }

    func testReorderingAndRenamingDoesNotMoveButtons() {
        let a = AXUIElementCreateApplication(getpid())
        let b = AXUIElementCreateSystemWide()
        let c = AXUIElementCreateApplication(1)
        func item(_ element: AXUIElement, _ title: String, _ pid: pid_t = 1) -> Window {
            Window(
                pid: pid, element: element, appName: "Example", title: title, minimized: false, focused: false)
        }
        let old = [item(a, "Untitled"), item(b, "Untitled"), item(c, "Cover", 2)]
        let fresh = [item(c, "Cover", 2), item(b, "Second"), item(a, "First")]
        let ordered = Windows.ordered(fresh, after: old)
        XCTAssertEqual(ordered.map(\.title), ["First", "Second", "Cover"])
        XCTAssertEqual(
            Windows.ordered([fresh[0], fresh[1]], after: ordered).map(\.title), ["Second", "Cover"])
    }

    @MainActor func testPanelDoesNotTakeFocusAndButtonsSelectDistinctWindows() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        var clicks: [Window] = []
        bar.choose = { clicks.append($0) }
        let items = [AXUIElementCreateApplication(getpid()), AXUIElementCreateSystemWide()].enumerated().map {
            Window(
                pid: getpid(), element: $1, appName: "Test", title: "Untitled",
                minimized: $0 == 1, focused: $0 == 0)
        }
        for compact in [false, true] {
            clicks.removeAll()
            bar.display(items, screen: screen, compact: compact, atScreenEdge: true)
            let panel = try XCTUnwrap(
                NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 66 })
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertEqual(panel.frame.minY, screen.frame.minY)
            XCTAssertEqual(panel.frame.maxY, screen.frame.minY + 66)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            let content = try XCTUnwrap(panel.contentView)
            let buttons = content.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, 2)
            bar.display(items.reversed(), screen: screen, compact: compact)
            XCTAssertEqual(content.subviews.compactMap { $0 as? NSButton }, buttons)
            bar.display(items, screen: screen, compact: compact, atScreenEdge: true)
            for button in buttons {
                XCTAssertTrue(content.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)) === button)
                // Fitts's Law: clicking at the very bottom pixel of the screen hits the button above.
                XCTAssertTrue(content.hitTest(NSPoint(x: button.frame.midX, y: 0)) === button)
                button.performClick(nil)
            }
            XCTAssertTrue(clicks.elementsEqual(items, by: { $0.matches($1) }))
        }
    }
}
