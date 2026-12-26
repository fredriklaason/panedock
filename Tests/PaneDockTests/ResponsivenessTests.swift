import AppKit
import XCTest

@testable import PaneDock

final class ResponsivenessTests: XCTestCase {
    let slow = Application(pid: 901000, name: "Slow", active: false)
    let fast = Application(pid: 902000, name: "Fast", active: true)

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

    @MainActor func testTitleBurstsWaitButWindowEventsBypassTheDelay() async throws {
        let item = Window(
            pid: fast.pid, element: AXUIElementCreateApplication(fast.pid), appName: fast.name,
            title: "Test", minimized: false, focused: true)
        var requests: [pid_t] = []
        let monitor = WindowMonitor { app, finish in
            requests.append(app.pid)
            finish(app.active ? [item] : [])
        }
        defer { monitor.stop() }
        monitor.scan([slow, fast], full: true, changed: [])
        requests.removeAll()
        for _ in 0..<200 { monitor.titleChanged(item.element, pid: fast.pid) }
        XCTAssertTrue(requests.isEmpty)
        monitor.refresh(fast.pid)
        XCTAssertEqual(requests, [fast.pid])
        for _ in 0..<200 { monitor.titleChanged(item.element, pid: fast.pid) }
        monitor.titleChanged(item.element, pid: slow.pid)
        XCTAssertEqual(requests, [fast.pid])
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(requests, [fast.pid, fast.pid])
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
