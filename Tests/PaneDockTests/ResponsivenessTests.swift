import AppKit
import XCTest

@testable import PaneDock

final class ResponsivenessTests: XCTestCase {
    let slow = Application(pid: 901000, name: "Slow", active: false)
    let fast = Application(pid: 902000, name: "Fast", active: true)

    func testTimeoutRetainsOnlyListedWindowsAndDoesNotReuseGeometryForFitting() throws {
        let elements = (1...6).map { AXUIElementCreateApplication(pid_t(910000 + $0)) }
        let frame = CGRect(x: -1600, y: 0, width: 1600, height: 900)
        let previous = elements.prefix(5).map {
            Window(
                pid: fast.pid, element: $0, appName: fast.name, title: "Previous", minimized: false,
                focused: true, frame: frame, canFit: true)
        }
        // The first window closed. One listed window stalled, a second changed
        // normally, and the rest are invalid, a panel, or unverified.
        let result = Windows.snapshot(
            fast, elements: Array(elements.dropFirst()), focused: elements[2], previous: previous
        ) { element in
            switch element {
            case elements[2]: return (.success, [kAXStandardWindowSubrole, "Fresh", false, 0, 0, false])
            case elements[3]: return (.invalidUIElement, nil)
            case elements[4]: return (.success, [kAXFloatingWindowSubrole, "Panel", false, 0, 0, false])
            default: return (.cannotComplete, nil)
            }
        }
        XCTAssertTrue(result.incomplete)
        XCTAssertEqual(result.windows.map(\.element), [elements[1], elements[2]])
        XCTAssertEqual(result.windows.map(\.focused), [false, true])
        XCTAssertEqual(result.windows.map(\.title), ["Previous", "Fresh"])
        let retained = try XCTUnwrap(result.windows.first)
        XCTAssertEqual(retained.frame, frame)
        XCTAssertFalse(retained.canFit)
        var error = AXError.cannotComplete
        let timeout = try XCTUnwrap(AXValueCreate(.axError, &error))
        let partial = Windows.snapshot(
            fast, elements: [retained.element], focused: retained.element, previous: result.windows
        ) { _ in
            (.success, [timeout, "Unknown", false, 0, 0, false])
        }
        XCTAssertTrue(partial.incomplete)
        XCTAssertEqual(partial.windows.map(\.title), ["Previous"])
        XCTAssertEqual(partial.windows.map(\.focused), [true])
        let closed = Windows.snapshot(fast, elements: [], focused: nil, previous: result.windows) { _ in
            XCTFail("No windows left to read")
            return (.cannotComplete, nil)
        }
        XCTAssertFalse(closed.incomplete)
        XCTAssertTrue(closed.windows.isEmpty)
    }

    @MainActor func testOpeningAndClosingPublishWhileAnotherAppIsStalled() async {
        var requests: [pid_t: ([Window]?) -> Void] = [:]
        let monitor = WindowMonitor { app, finish in requests[app.pid] = finish }
        defer { monitor.stop() }
        let item = Window(
            pid: fast.pid, element: AXUIElementCreateApplication(fast.pid), appName: fast.name,
            title: "Test", minimized: false, focused: true)
        let opened = expectation(description: "window appeared without waiting on Slow")
        let closed = expectation(description: "window disappeared before delayed read returned")
        let drained = expectation(description: "delayed read ignored")
        var frames: [[pid_t]] = []
        monitor.onChange = { windows, _ in
            frames.append(windows.map(\.pid))
            switch frames.count {
            case 1: opened.fulfill()
            case 2: closed.fulfill()
            case 3: drained.fulfill()
            default: break
            }
        }
        monitor.scan([slow, fast], full: true, changed: [])
        requests[fast.pid]?([item])
        await fulfillment(of: [opened], timeout: 1)
        monitor.scan([slow, fast], full: false, changed: [fast.pid])
        monitor.destroyed(item.element, pid: fast.pid)
        await fulfillment(of: [closed], timeout: 1)
        requests[fast.pid]?([item])
        requests[fast.pid]?([])
        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(frames, [[fast.pid], [], []])
        XCTAssertNotNil(requests[slow.pid])
    }

    @MainActor func testSystemPanelCreationWaitsForVerificationWithoutHidingRealWindows() async {
        for id in ["com.apple.finder", "com.apple.campo", "com.apple.Spotlight"] {
            let app = Application(pid: fast.pid, name: "Localized app", active: true, bundleID: id)
            let element = AXUIElementCreateSystemWide()
            var requests: [([Window]?) -> Void] = []
            let monitor = WindowMonitor { _, finish in requests.append(finish) }
            defer { monitor.stop() }
            let initial = expectation(description: "initial scan")
            let panel = expectation(description: "panel filtered by regular window scan")
            let opened = expectation(description: "real window shown")
            monitor.onChange = { windows, fresh in
                XCTAssertFalse(fresh.isEmpty, "A transient panel changed the bar before verification")
                XCTAssertFalse(windows.contains(where: \.isOpening))
                switch requests.count {
                case 1: initial.fulfill()
                case 2:
                    XCTAssertTrue(windows.isEmpty)
                    if !fresh.isEmpty { panel.fulfill() }
                case 3:
                    XCTAssertEqual(windows.map(\.title), ["Folder"])
                    opened.fulfill()
                default: XCTFail("Unexpected scan")
                }
            }
            monitor.scan([app], full: true, changed: [])
            requests[0]([])
            await fulfillment(of: [initial], timeout: 1)
            monitor.refresh(app.pid, created: element)
            // Allow any optimistic publication to run before returning the AX result.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            requests[1]([])
            await fulfillment(of: [panel], timeout: 1)
            monitor.refresh(app.pid, created: element)
            requests[2]([
                Window(
                    pid: app.pid, element: element, appName: app.name, title: "Folder",
                    minimized: false, focused: true)
            ])
            await fulfillment(of: [opened], timeout: 1)
        }
    }

    @MainActor func testPinnedBrowserKeepsOneSlotWhilePanelAppearsAndLastWindowCloses() async {
        let pin = PinnedApp(
            id: "com.brave.Browser", name: "Brave", url: URL(fileURLWithPath: "/Brave.app"))
        let app = Application(pid: fast.pid, name: pin.name, active: true, bundleID: pin.id)
        let browser = Window(
            pid: app.pid, element: AXUIElementCreateSystemWide(), appName: app.name, title: "Tab",
            minimized: false, focused: true)
        let panel = AXUIElementCreateApplication(1)
        var requests: [([Window]?) -> Void] = []
        let monitor = WindowMonitor(
            checkRole: { _, finish in finish(Windows.supportsRole(kAXFloatingWindowSubrole)) },
            fetch: { _, finish in requests.append(finish) })
        defer { monitor.stop() }
        var counts: [Int] = []
        monitor.onChange = { windows, _ in
            let plan = AppArrangement(
                order: .custom, windows: windows, pins: [pin], excluded: [], bundleIDs: [app.pid: pin.id],
                launchDates: [:], custom: CustomOrder(saved: [pin.id]))
            counts.append(plan.icons.count)
        }
        func flush() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        monitor.scan([app], full: true, changed: [])
        requests[0]([browser])
        await flush()
        monitor.refresh(app.pid, created: panel)
        await flush()
        requests[1]([browser])
        await flush()
        monitor.destroyed(browser.element, pid: app.pid)
        await flush()
        XCTAssertGreaterThanOrEqual(counts.count, 3)
        XCTAssertEqual(counts, Array(repeating: 1, count: counts.count))
    }

    @MainActor func testCreationAppearsDuringFocusReadAndReusesItsResult() async {
        let element = AXUIElementCreateSystemWide()
        let item = Window(
            pid: fast.pid, element: element, appName: fast.name,
            title: "Document", minimized: false, focused: true)
        var requests: [([Window]?) -> Void] = []
        let monitor = WindowMonitor(
            checkRole: { _, finish in finish(true) },
            fetch: { _, finish in requests.append(finish) })
        defer { monitor.stop() }
        let visible = expectation(description: "app icon appears before the full scan completes")
        let updated = expectation(description: "confirmed window replaces placeholder")
        monitor.onChange = { windows, fresh in
            XCTAssertEqual(windows.count, 1)
            XCTAssertTrue(windows.first?.matches(item) == true)
            if fresh.isEmpty {
                XCTAssertEqual(windows.first?.title, self.fast.name)
                XCTAssertNil(windows.first?.frame)
                XCTAssertEqual(windows.first?.isOpening, true)
                visible.fulfill()
            } else {
                XCTAssertEqual(windows.first?.title, "Document")
                XCTAssertEqual(windows.first?.isOpening, false)
                XCTAssertEqual(windows.first?.focused, true)
                updated.fulfill()
            }
        }
        monitor.scan([fast], full: true, changed: [])
        monitor.refresh(fast.pid, created: element)
        await fulfillment(of: [visible], timeout: 1)
        requests.first?([item])
        await fulfillment(of: [updated], timeout: 1)
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor func testUnconfirmedCreationGetsOneVerificationAndRollsBackOnFailure() async {
        let element = AXUIElementCreateSystemWide()
        var requests: [([Window]?) -> Void] = []
        let monitor = WindowMonitor(
            checkRole: { _, finish in finish(true) },
            fetch: { _, finish in requests.append(finish) })
        defer { monitor.stop() }
        let visible = expectation(description: "older snapshot does not hide the opening window")
        let removed = expectation(description: "failed verification drops placeholder")
        monitor.onChange = { windows, _ in
            if windows.isEmpty {
                removed.fulfill()
            } else {
                XCTAssertEqual(windows.count, 1)
                visible.fulfill()
            }
        }
        monitor.scan([fast], full: true, changed: [])
        monitor.refresh(fast.pid, created: element)
        monitor.refresh(fast.pid, created: element)
        requests.first?([])
        await fulfillment(of: [visible], timeout: 1)
        XCTAssertEqual(requests.count, 2)
        requests.last?(nil)
        await fulfillment(of: [removed], timeout: 1)
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor func testClosingPendingWindowIgnoresLateConfirmation() async {
        let item = Window(
            pid: fast.pid, element: AXUIElementCreateSystemWide(), appName: fast.name,
            title: "Short lived", minimized: false, focused: false)
        var requests: [([Window]?) -> Void] = []
        var roleResult: ((Bool) -> Void)?
        let monitor = WindowMonitor(
            checkRole: { _, finish in roleResult = finish },
            fetch: { _, finish in requests.append(finish) })
        defer { monitor.stop() }
        let drained = expectation(description: "closed before first frame")
        monitor.onChange = { windows, fresh in
            XCTAssertTrue(windows.isEmpty)
            if !fresh.isEmpty { drained.fulfill() }
        }
        monitor.scan([fast], full: true, changed: [])
        monitor.refresh(fast.pid, created: item.element)
        monitor.destroyed(item.element, pid: fast.pid)
        XCTAssertNotNil(roleResult)
        roleResult?(true)
        requests.first?([item])
        requests.last?([])
        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor func testEventBurstQueuesOnlyOneFollowupForSameApp() {
        var requests: [([Window]?) -> Void] = []
        let monitor = WindowMonitor { _, finish in requests.append(finish) }
        defer { monitor.stop() }
        for _ in 0..<20 { monitor.scan([fast], full: false, changed: [fast.pid]) }
        XCTAssertEqual(requests.count, 1)
        requests.first?([])
        XCTAssertEqual(requests.count, 2)
        monitor.remove(fast.pid)
        requests.last?([])
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor func testTitleBurstsOnlyReadChangedWindowsAndPreserveFocus() async {
        let elements = [
            AXUIElementCreateApplication(fast.pid), AXUIElementCreateSystemWide(),
            AXUIElementCreateApplication(1),
        ]
        let items = elements.map {
            Window(
                pid: fast.pid, element: $0, appName: fast.name, title: "Test", minimized: false,
                focused: CFEqual($0, elements[0]))
        }
        let updated = expectation(description: "only changed titles published")
        var requests: [pid_t] = []
        var batches = 0
        let monitor = WindowMonitor(
            fetchTitles: { targets, finish in
                batches += 1
                XCTAssertEqual(Set(targets), Set(elements.prefix(2)))
                XCTAssertEqual(targets.count, 2)
                finish([elements[0]: " First  ", elements[1]: "  "])
            },
            fetch: { app, finish in
                requests.append(app.pid)
                finish(app.active ? items : [])
            })
        defer { monitor.stop() }
        monitor.onChange = { windows, fresh in
            guard fresh.isEmpty else { return }
            XCTAssertEqual(windows.map(\.title), ["First", self.fast.name, "Test"])
            XCTAssertEqual(windows.map(\.focused), [true, false, false])
            updated.fulfill()
        }
        monitor.scan([slow, fast], full: true, changed: [])
        requests.removeAll()
        monitor.titleChanged(elements[2], pid: fast.pid)
        monitor.refresh(fast.pid)
        XCTAssertEqual(requests, [fast.pid])
        let start = ContinuousClock.now
        for _ in 0..<200 {
            monitor.titleChanged(elements[0], pid: fast.pid)
            monitor.titleChanged(elements[1], pid: fast.pid)
            monitor.titleChanged(elements[2], pid: slow.pid)
        }
        XCTAssertEqual(batches, 0)
        await fulfillment(of: [updated], timeout: 5)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(2900))
        XCTAssertEqual(batches, 1)
        XCTAssertEqual(requests, [fast.pid])
    }

    @MainActor func testDelayedTitlesCannotUndoRefreshOrResurrectClosedWindow() async {
        let a = AXUIElementCreateApplication(fast.pid)
        let b = AXUIElementCreateSystemWide()
        var items = [a, b].map {
            Window(
                pid: fast.pid, element: $0, appName: fast.name, title: "Old", minimized: false, focused: false)
        }
        let reading = expectation(description: "title read started")
        let updated = expectation(description: "newer snapshot published")
        var respond: (([AXUIElement: String]) -> Void)?
        let monitor = WindowMonitor(
            fetchTitles: { _, finish in
                respond = finish
                reading.fulfill()
            }, fetch: { _, finish in finish(items) })
        defer { monitor.stop() }
        monitor.scan([fast], full: true, changed: [])
        monitor.titleChanged(a, pid: fast.pid)
        monitor.titleChanged(b, pid: fast.pid)
        await fulfillment(of: [reading], timeout: 5)
        monitor.onChange = { windows, _ in
            XCTAssertEqual(windows.map(\.title), ["New"])
            updated.fulfill()
        }
        items[0].title = "New"
        monitor.refresh(fast.pid)
        monitor.destroyed(b, pid: fast.pid)
        respond?([a: "Stale", b: "Closed"])
        await fulfillment(of: [updated], timeout: 1)
    }

    @MainActor func testSingleTitleChangeUpdatesQuicklyWhileBurstsThrottle() async {
        let element = AXUIElementCreateApplication(fast.pid)
        let item = Window(
            pid: fast.pid, element: element, appName: fast.name, title: "Initial", minimized: false,
            focused: true)
        let updated = expectation(description: "single title change published quickly")
        let monitor = WindowMonitor(
            fetchTitles: { _, finish in finish([element: "New Tab"]) },
            fetch: { _, finish in finish([item]) })
        defer { monitor.stop() }
        monitor.scan([fast], full: true, changed: [])
        monitor.onChange = { windows, fresh in
            guard fresh.isEmpty else { return }
            XCTAssertEqual(windows.first?.title, "New Tab")
            updated.fulfill()
        }
        let start = ContinuousClock.now
        monitor.titleChanged(element, pid: fast.pid)
        await fulfillment(of: [updated], timeout: 1)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(600))
    }

    func testAcceptSelectionAllowsSheetsAndAsyncUnminimizeWhileRejectingOtherWindow() {
        let target = AXUIElementCreateApplication(fast.pid)
        let other = AXUIElementCreateSystemWide()
        let sheet = AXUIElementCreateApplication(1)
        XCTAssertTrue(
            Windows.acceptSelection(
                target: target, raised: true, wasMinimized: false, main: target, focused: sheet,
                live: [target, other]))
        XCTAssertFalse(
            Windows.acceptSelection(
                target: target, raised: true, wasMinimized: false, main: target, focused: other,
                live: [target, other]))
        XCTAssertTrue(
            Windows.acceptSelection(
                target: target, raised: true, wasMinimized: true, main: nil, focused: nil,
                live: [target, other]))
        XCTAssertFalse(
            Windows.acceptSelection(
                target: target, raised: false, wasMinimized: true, main: nil, focused: nil,
                live: [target, other]))
    }

    @MainActor func testWithinAppFocusSwitchPublishesWithoutRequeryingAllWindows() async {
        let a = AXUIElementCreateApplication(fast.pid)
        let b = AXUIElementCreateSystemWide()
        let items = [
            Window(pid: fast.pid, element: a, appName: fast.name, title: "First", minimized: false, focused: true),
            Window(pid: fast.pid, element: b, appName: fast.name, title: "Second", minimized: false, focused: false),
        ]
        var fetches = 0
        let switched = expectation(description: "focus updated without AX fetch")
        let monitor = WindowMonitor { _, finish in
            fetches += 1
            finish(items)
        }
        defer { monitor.stop() }
        monitor.scan([fast], full: true, changed: [])
        XCTAssertEqual(fetches, 1)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        monitor.onChange = { windows, fresh in
            guard fresh.isEmpty else { return }
            XCTAssertEqual(windows.map(\.focused), [false, true])
            switched.fulfill()
        }
        monitor.focusedChanged(b, pid: fast.pid)
        await fulfillment(of: [switched], timeout: 1)
        XCTAssertEqual(fetches, 1)
    }

    func testCursorInputOverlayPillsAreFilteredWithoutDroppingRealOrMinimizedWindows() throws {
        let elements = (1...4).map { AXUIElementCreateApplication(pid_t(920000 + $0)) }
        let closeButton = AXUIElementCreateSystemWide()
        func axPoint(_ x: CGFloat, _ y: CGFloat) throws -> AXValue {
            var p = CGPoint(x: x, y: y)
            return try XCTUnwrap(AXValueCreate(.cgPoint, &p))
        }
        func axSize(_ w: CGFloat, _ h: CGFloat) throws -> AXValue {
            var s = CGSize(width: w, height: h)
            return try XCTUnwrap(AXValueCreate(.cgSize, &s))
        }
        let pillSize = try axSize(44, 28)
        let zeroSize = try axSize(0, 0)
        let realSize = try axSize(1200, 800)
        let origin = try axPoint(100, 200)
        let result = Windows.snapshot(fast, elements: elements, focused: elements[2], previous: []) { element in
            switch element {
            case elements[0]:
                // Tiny borderless cursor/input-source pill ("SE") with no close button.
                return (.success, [kAXStandardWindowSubrole, "", false, origin, pillSize, false, 0])
            case elements[1]:
                // Zero-size borderless helper window.
                return (.success, [kAXStandardWindowSubrole, "", false, origin, zeroSize, false, 0])
            case elements[2]:
                // Real borderless app window (large enough even without a close button).
                return (.success, [kAXStandardWindowSubrole, "T3 Code", false, origin, realSize, false, 0])
            default:
                // Minimized real window whose reported AX size happens to be tiny.
                return (.success, [kAXStandardWindowSubrole, "Minimized", true, origin, pillSize, false, closeButton])
            }
        }
        XCTAssertEqual(result.windows.map(\.element), [elements[2], elements[3]])
        XCTAssertTrue(Windows.isOverlay(size: CGSize(width: 44, height: 28), minimized: false, hasCloseButton: false))
        XCTAssertFalse(Windows.isOverlay(size: CGSize(width: 44, height: 28), minimized: true, hasCloseButton: false))
        XCTAssertFalse(Windows.isOverlay(size: CGSize(width: 120, height: 50), minimized: false, hasCloseButton: true))
        XCTAssertFalse(Windows.isOverlay(size: CGSize(width: 320, height: 180), minimized: false, hasCloseButton: false))
    }

    func testMenusStayAboveTheBarAndClampToTheirOwnDisplay() {
        let size = CGSize(width: 156, height: 69)
        for screenX: CGFloat in [-2560, 0, 2560] {
            let frame = CGRect(x: screenX, y: 0, width: 2560, height: 1440)
            for x in [frame.minX + 20, frame.midX, frame.maxX - 20] {
                for rtl in [true, false] {
                    let p = TileMenu.anchor(center: x, barTop: 74, size: size, screen: frame, rtl: rtl)
                    let origin = CGPoint(x: rtl ? p.x - size.width : p.x, y: p.y - size.height)
                    let menu = CGRect(origin: origin, size: size)
                    XCTAssertTrue(frame.contains(menu))
                    XCTAssertEqual(menu.minY, 82)
                    if x == frame.midX { XCTAssertEqual(menu.midX, x) }
                }
            }
        }
    }
}
