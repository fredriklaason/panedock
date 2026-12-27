import AppKit
import XCTest

@testable import PaneDock

final class ActionsTests: XCTestCase {
    @MainActor private func visibleBar() throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.level == .floating && $0.frame.height == 60
            })
    }

    @MainActor func testRunningPinUpdatesWithoutWindowsOrReplacingButton() throws {
        _ = NSApplication.shared
        let bar = Bar()
        defer { bar.hide() }
        let pin = PinnedApp(id: "example", name: "Example", url: Bundle.main.bundleURL)
        bar.display([], screen: try XCTUnwrap(NSScreen.screens.first), compact: true, pins: [pin])
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        let frame = button.frame
        XCTAssertEqual(button.accessibilityLabel(), "Example")
        bar.updateActivity(AppActivity(running: [pin.id]))
        XCTAssertEqual(button.accessibilityLabel(), "Example — Running")
        bar.updateActivity(AppActivity(running: [pin.id], active: pin.id))
        XCTAssertEqual(button.accessibilityLabel(), "Example — Active")
        bar.updateActivity(AppActivity(running: [pin.id, "other"], active: "other"))
        XCTAssertEqual(button.accessibilityLabel(), "Example — Running")
        bar.updateActivity(AppActivity())
        XCTAssertEqual(button.accessibilityLabel(), "Example")
        XCTAssertTrue(button.superview === panel.contentView)
        XCTAssertEqual(button.frame, frame)
    }

    @MainActor func testIndividualWindowIndicatorsAndLastWindowClosing() throws {
        _ = NSApplication.shared
        let bar = Bar()
        defer { bar.hide() }
        let pin = PinnedApp(id: "example", name: "Example", url: Bundle.main.bundleURL)
        let screen = try XCTUnwrap(NSScreen.screens.first)
        bar.updateActivity(AppActivity(running: [pin.id], active: pin.id))
        let windows = [
            AXUIElementCreateApplication(getpid()), AXUIElementCreateSystemWide(),
            AXUIElementCreateApplication(1),
        ].enumerated().map { index, element in
            Window(
                pid: getpid(), element: element, appName: pin.name, title: "Test",
                minimized: index == 2, focused: index == 1)
        }
        for compact in [true, false] {
            bar.display(windows, screen: screen, compact: compact)
            let panel = try visibleBar()
            let buttons = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }
                .sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(buttons.map { $0.accessibilityHelp() }, ["Open", "Active", "Minimized"])
            bar.display([], screen: screen, compact: compact, pins: [pin])
            let launcher = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(launcher.accessibilityLabel(), "Example — Active")
        }
    }

    @MainActor func testMenuUsesOriginalWindowEvenWhenTileIsReused() throws {
        _ = NSApplication.shared
        let first = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Example", title: "Untitled", minimized: false, focused: true)
        let second = Window(
            pid: getpid(), element: AXUIElementCreateSystemWide(),
            appName: "Example", title: "Untitled", minimized: false, focused: false)
        let bar = Bar()
        defer { bar.hide() }
        var closed: [Window] = []
        bar.close = { closed.append($0) }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        bar.display([first, second], screen: screen, compact: true)
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.last)
        let click = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: 1))
        let menu = try XCTUnwrap(button.menu(for: click))
        XCTAssertTrue(closed.isEmpty)
        bar.display([second, first], screen: screen, compact: true)
        let index = menu.indexOfItem(withTitle: "Close Window")
        XCTAssertGreaterThanOrEqual(index, 0)
        XCTAssertNotNil(menu.item(withTitle: "Minimize"))
        XCTAssertNotNil(menu.item(withTitle: "New Window"))
        if index >= 0 { menu.performActionForItem(at: index) }
        XCTAssertEqual(closed.count, 1)
        XCTAssertTrue(closed.first?.matches(second) == true)
    }

    @MainActor func testMiddleClickClosesWindow() throws {
        _ = NSApplication.shared
        let item = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Example", title: "Closable", minimized: false, focused: true)
        let bar = Bar()
        defer { bar.hide() }
        var closed: [Window] = []
        bar.close = { closed.append($0) }
        bar.display([item], screen: try XCTUnwrap(NSScreen.screens.first), compact: true)
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func middleEvent(_ type: CGEventType, _ point: NSPoint) throws -> NSEvent {
            let cg = try XCTUnwrap(
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(panel.windowNumber))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            // Build an event with buttonNumber == 2 at the exact window point.
            if event.buttonNumber == 2, event.locationInWindow == point { return event }
            let moved = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type == .otherMouseDown ? .otherMouseDown : .otherMouseUp,
                    location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if let movedCG = moved.cgEvent {
                movedCG.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                if let patched = NSEvent(cgEvent: movedCG) { return patched }
            }
            return event
        }
        let down = try middleEvent(.otherMouseDown, center)
        let up = try middleEvent(.otherMouseUp, center)
        XCTAssertEqual(down.buttonNumber, 2)
        button.otherMouseDown(with: down)
        button.otherMouseUp(with: up)
        XCTAssertEqual(closed.count, 1)
        XCTAssertTrue(closed.first?.matches(item) == true)
    }

    @MainActor func testRecycledButtonSelectsOnlyTheReplacementWindow() throws {
        _ = NSApplication.shared
        let first = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Example", title: "First", minimized: false, focused: true)
        let second = Window(
            pid: getpid(), element: AXUIElementCreateSystemWide(),
            appName: "Example", title: "Second", minimized: false, focused: false)
        let bar = Bar()
        defer { bar.hide() }
        var selected: [Window] = []
        bar.choose = { selected.append($0) }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        bar.display([first, second], screen: screen, compact: true)
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.last)
        bar.display([second], screen: screen, compact: true)
        XCTAssertNil(button.superview)
        bar.display([second, first], screen: screen, compact: true)
        XCTAssertTrue(button.superview === panel.contentView)
        button.performClick(nil)
        XCTAssertEqual(selected.count, 1)
        XCTAssertTrue(selected.first?.matches(first) == true)
        let layer = try XCTUnwrap(button.layer)
        XCTAssertNotNil(layer.animation(forKey: "click"))
        bar.display([first, second], screen: screen, compact: true)
        XCTAssertNil(layer.animation(forKey: "click"), "Click feedback followed the slot to another window")
    }

    @MainActor func testCompactTitleUpdatesAccessibilityWithoutRedrawingTheIcon() throws {
        _ = NSApplication.shared
        let bar = Bar()
        defer { bar.hide() }
        var item = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Example", title: "First", minimized: false, focused: true)
        let screen = try XCTUnwrap(NSScreen.screens.first)
        bar.display([item], screen: screen, compact: true)
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        panel.displayIfNeeded()
        CATransaction.flush()
        XCTAssertFalse(try XCTUnwrap(button.layer).needsDisplay())
        item.title = "Renamed"
        bar.display([item], screen: screen, compact: true)
        XCTAssertEqual(button.accessibilityLabel(), "Example — Renamed")
        XCTAssertFalse(try XCTUnwrap(button.layer).needsDisplay())
        bar.display([item], screen: screen, compact: false)
        panel.displayIfNeeded()
        CATransaction.flush()
        XCTAssertFalse(try XCTUnwrap(button.layer).needsDisplay())
        item.title = "Renamed again"
        bar.display([item], screen: screen, compact: false)
        XCTAssertTrue(try XCTUnwrap(button.layer).needsDisplay())
    }

    @MainActor func testHoverShowsFullTitleAndDismissesWhenBarCloses() async throws {
        _ = NSApplication.shared
        let bar = Bar()
        defer { bar.hide() }
        let item = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()), appName: "Example",
            title: String(repeating: "A long document title ", count: 6), minimized: true, focused: false)
        bar.display([item], screen: try XCTUnwrap(NSScreen.screens.first), compact: true)
        let panel = try visibleBar()
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        let event = try XCTUnwrap(
            NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0,
                userData: nil))
        button.mouseEntered(with: event)
        // Let the delayed hover callback run on the main queue, even on a busy CI runner.
        func visibleBubble() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && $0.level == .popUpMenu }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while visibleBubble() == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let bubble = try XCTUnwrap(visibleBubble())
        XCTAssertTrue(bubble.ignoresMouseEvents)
        XCTAssertFalse(bubble.isKeyWindow)
        XCTAssertGreaterThan(bubble.frame.minY, panel.frame.maxY)
        let lines = bubble.contentView?.layer?.sublayers?.compactMap { ($0 as? CATextLayer)?.string as? String }
        XCTAssertEqual(lines, ["Example · Minimized", item.title])
        bar.hide()
        XCTAssertFalse(bubble.isVisible)
    }

    @MainActor func testIconCacheDeduplicatesBundleAndRasterizesRightSideUp() throws {
        _ = NSApplication.shared
        let cache = IconCache()
        let finder = PinnedApp(
            id: "com.apple.finder", name: "Finder",
            url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        let launcherEntry = try XCTUnwrap(cache.launcherIcon(for: finder, size: 36, scale: 2))
        let running = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: finder.id).first)
        let windowEntry = try XCTUnwrap(
            cache.windowIcon(for: running.processIdentifier, bundleID: finder.id, size: 36, scale: 2))
        XCTAssertTrue(launcherEntry.cgImage === windowEntry.cgImage)
        XCTAssertEqual(launcherEntry.cgImage.width, 72)
        XCTAssertEqual(launcherEntry.cgImage.height, 72)

        // Verify rasterized CGImage keeps top half distinct from bottom half (not inverted).
        let synthetic = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { bounds in
            NSColor.red.setFill()
            NSRect(x: 0, y: 10, width: 20, height: 10).fill()
            NSColor.blue.setFill()
            NSRect(x: 0, y: 0, width: 20, height: 10).fill()
            return true
        }
        let raster = try XCTUnwrap(IconCache.rasterize(synthetic, size: 20, scale: 1))
        let data = try XCTUnwrap(raster.cgImage.dataProvider?.data) as Data
        let bytesPerRow = raster.cgImage.bytesPerRow
        // In BGRA8888 top-down CGImage buffer: row 2 (top) should be red (R > B), row 17 (bottom) blue (B > R).
        let topOffset = 2 * bytesPerRow + 10 * 4
        let botOffset = 17 * bytesPerRow + 10 * 4
        XCTAssertGreaterThan(data[topOffset + 2], data[topOffset])
        XCTAssertGreaterThan(data[botOffset], data[botOffset + 2])
    }
}
