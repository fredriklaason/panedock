import AppKit
import XCTest

@testable import PaneDock

final class SpaceAndPinsTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let maximized = CGRect(x: 0, y: 31, width: 2560, height: 1409)
    func area(_ size: Int) -> WorkArea {
        WorkArea(
            screen: screen, visible: CGRect(x: 0, y: 0, width: 2560, height: 1409),
            primaryTop: 1440, atScreenEdge: true, style: BarStyle(size: size))
    }

    func testOnlyMaximizedAndFullHeightTiledWindowsOnTargetDisplayAreAdjusted() {
        let target = area(36)
        XCTAssertEqual(target.fit(maximized)?.maxY, 1368)
        XCTAssertEqual(target.fit(maximized.insetBy(dx: 8, dy: 8))?.maxY, 1368)
        XCTAssertEqual(target.fit(CGRect(x: 0, y: 31, width: 1280, height: 1409))?.maxY, 1368)
        XCTAssertEqual(target.fit(CGRect(x: 1280, y: 31, width: 1280, height: 1409))?.maxY, 1368)
        XCTAssertNil(target.fit(CGRect(x: 0, y: 31, width: 400, height: 1409)))
        XCTAssertNil(target.fit(maximized.offsetBy(dx: 2560, dy: 0)))
        XCTAssertNil(target.fit(screen))
        XCTAssertNil(target.fit(CGRect(x: 200, y: 220, width: 1720, height: 1220)))
        let above = WorkArea(
            screen: screen.offsetBy(dx: 0, dy: 1440),
            visible: CGRect(x: 0, y: 1440, width: 2560, height: 1409), primaryTop: 1440,
            atScreenEdge: true, style: BarStyle())
        XCTAssertEqual(above.fit(maximized.offsetBy(dx: 0, dy: -1440))?.maxY, -72)
    }

    func testCharacterCellRoundingAndRestoreAll() {
        let fitter = WindowFitter()
        var window = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Terminal", title: "zsh", minimized: false, focused: true, frame: maximized, canFit: true)
        var writes: [CGSize] = []
        func update(_ targets: [WorkArea]) {
            fitter.update([window], areas: targets, fresh: [getpid()]) { _, size in
                writes.append(size)
                // Simulate a terminal rounding downward to a 14pt character cell.
                window.frame?.size = CGSize(width: size.width, height: floor(size.height / 14) * 14)
                return true
            }
        }
        update([area(36)])
        update([area(36)])
        XCTAssertEqual(writes.count, 1)
        fitter.restoreAll { _, size in
            writes.append(size)
            window.frame?.size = size
            return true
        }
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.last?.height, maximized.height)
    }

    func testFollowsIconSizeWithoutRepeatedWritesAndRespectsManualChanges() {
        let fitter = WindowFitter()
        var window = Window(
            pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            appName: "Example", title: "Test", minimized: false, focused: true, frame: maximized, canFit: true)
        var writes: [CGSize] = []
        func update(_ targets: [WorkArea]) {
            fitter.update([window], areas: targets, fresh: [getpid()]) { _, size in
                writes.append(size)
                window.frame?.size = size
                return true
            }
        }
        update([area(36)])
        update([area(36)])
        update([area(60)])
        update([area(24)])
        update([])
        XCTAssertEqual(writes.map(\.height), [1337, 1313, 1349, 1409])
        update([area(36)])
        window.frame = CGRect(x: 120, y: 32, width: 1300, height: 1120)
        update([area(60)])
        update([])
        XCTAssertEqual(writes.count, 5)
    }

    func testPinnedOverflowAndSizesKeepWindowsReachable() {
        for size in BarStyle.sizes {
            for gap in BarStyle.gaps {
                for width: CGFloat in [360, 720, 1280, 2560] {
                    for compact in [true, false] {
                        for total in [0, 1, 25] {
                            let style = BarStyle(size: size, spacing: gap)
                            let bar = BarLayout(
                                total: total, available: width, compact: compact,
                                offset: 0, pins: 15, style: style)
                            XCTAssertLessThanOrEqual(bar.barWidth, width)
                            XCTAssertEqual(bar.morePins, bar.visiblePins < 15)
                            XCTAssertEqual(bar.count > 0, total > 0)
                            if total > 0 { XCTAssertGreaterThanOrEqual(bar.width, style.icon + 6) }
                        }
                    }
                }
            }
        }
    }

    @MainActor func testPinsRemainVisibleWithNoWindowsAndResizeInPlace() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        let pin = PinnedApp(
            id: "com.apple.finder", name: "Finder",
            url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        for size in [24, 36, 60] {
            let style = BarStyle(size: size)
            bar.display([], screen: screen, compact: true, atScreenEdge: true, pins: [pin], style: style)
            let panel = try XCTUnwrap(
                NSApp.windows.first {
                    $0.isVisible && $0 is NSPanel && $0.frame.height == style.height + style.edge
                })
            let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(button.accessibilityLabel(), "Finder")
            XCTAssertEqual(button.image?.size.width, style.icon)
            XCTAssertEqual(panel.frame.minY, screen.frame.minY)
            XCTAssertEqual(panel.frame.maxY + style.edge, screen.frame.minY + style.reserved)
        }
    }
}
