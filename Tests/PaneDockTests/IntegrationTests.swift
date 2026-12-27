import AppKit
import XCTest

@testable import PaneDock

final class IntegrationTests: XCTestCase {
    func testRestoresDockDefaultsEvenAfterRelaunch() throws {
        let domain = "test.panedock.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        prefs.set(0.0, forKey: "autohide-delay")
        prefs.set(0.15, forKey: "autohide-time-modifier")
        prefs.synchronize()
        var reloadCount = 0
        let first = SystemDock(storage: prefs, domain: domain) { reloadCount += 1 }
        first.setHidden(true)
        first.setHidden(true)
        XCTAssertEqual(reloadCount, 1)
        XCTAssertTrue(prefs.bool(forKey: "autohide"))
        XCTAssertGreaterThan(prefs.double(forKey: "autohide-delay"), 100)
        let next = SystemDock(storage: prefs, domain: domain) { reloadCount += 1 }
        next.setHidden(true)
        next.setHidden(false)
        next.setHidden(false)
        XCTAssertEqual(reloadCount, 2)
        XCTAssertNil(prefs.object(forKey: "autohide"))
        XCTAssertEqual(prefs.object(forKey: "autohide-delay") as? Double, 0)
        XCTAssertEqual(prefs.double(forKey: "autohide-time-modifier"), 0.15)
    }

    func testPreservesManualDockChangesAndExistingAutoHide() throws {
        let domain = "test.panedock.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        prefs.set(true, forKey: "autohide")
        prefs.synchronize()
        let dock = SystemDock(storage: prefs, domain: domain) {}
        dock.setHidden(true)
        prefs.set(0.75, forKey: "autohide-delay")
        prefs.synchronize()
        dock.setHidden(false)
        XCTAssertEqual(prefs.double(forKey: "autohide-delay"), 0.75)
        XCTAssertTrue(prefs.bool(forKey: "autohide"))
    }

    func testWindowEventOnlyQueriesAffectedAppAndActivationUpdatesBoth() {
        var queries = [pid_t]()
        let monitor = WindowMonitor { app, finish in
            queries.append(app.pid)
            finish([])
        }
        defer { monitor.stop() }
        func scan(active: pid_t, change: Set<pid_t> = [], full: Bool = false) -> [pid_t] {
            queries.removeAll()
            let apps = (1...3).map { i in
                Application(pid: 900000 + pid_t(i), name: "Test", active: active == i)
            }
            monitor.scan(apps, full: full, changed: change)
            return queries
        }
        XCTAssertEqual(scan(active: 1), [900001, 900002, 900003])
        XCTAssertEqual(scan(active: 1), [])
        XCTAssertEqual(scan(active: 1, change: [900002]), [900002])
        XCTAssertEqual(scan(active: 3), [900001, 900003])
        XCTAssertEqual(scan(active: 3, full: true), [900001, 900002, 900003])
    }

    private final class StubRunningApplication: NSRunningApplication, @unchecked Sendable {
        private let fakePID: pid_t
        private var fakePolicy: NSApplication.ActivationPolicy
        private var fakeTerminated: Bool

        init(
            pid: pid_t, policy: NSApplication.ActivationPolicy = .regular, terminated: Bool = false
        ) {
            fakePID = pid
            fakePolicy = policy
            fakeTerminated = terminated
            super.init()
        }

        override var processIdentifier: pid_t { fakePID }
        @objc override dynamic var activationPolicy: NSApplication.ActivationPolicy { fakePolicy }
        @objc override dynamic var isTerminated: Bool { fakeTerminated }

        func setPolicy(_ next: NSApplication.ActivationPolicy) {
            willChangeValue(for: \.activationPolicy)
            fakePolicy = next
            didChangeValue(for: \.activationPolicy)
        }

        func setTerminated(_ next: Bool) {
            willChangeValue(for: \.isTerminated)
            fakeTerminated = next
            didChangeValue(for: \.isTerminated)
        }
    }

    @MainActor func testPolicyWatcherReportsCatalystBackgroundTransitionBeforeExit() async {
        let watcher = AppPolicyWatcher()
        defer { watcher.stop() }
        var unavailable: [pid_t] = []
        let prohibited = expectation(description: "prohibited policy fires before termination")
        let accessory = expectation(description: "accessory policy fires before termination")
        let terminated = expectation(description: "termination fires on main thread")
        watcher.onUnavailable = { pid in
            XCTAssertTrue(Thread.isMainThread)
            unavailable.append(pid)
            switch pid {
            case 9001: prohibited.fulfill()
            case 9002: accessory.fulfill()
            case 9003: terminated.fulfill()
            default: XCTFail("Unexpected pid \(pid)")
            }
        }

        let messages = StubRunningApplication(pid: 9001)
        let menuBarApp = StubRunningApplication(pid: 9002)
        let normalApp = StubRunningApplication(pid: 9003)
        watcher.track(messages)
        watcher.track(menuBarApp)
        watcher.track(normalApp)

        // Catalyst apps switch to BackgroundOnly (.prohibited) while still alive.
        messages.setPolicy(.prohibited)
        menuBarApp.setPolicy(.accessory)
        // Simulate off-main LaunchServices KVO delivery.
        DispatchQueue.global(qos: .userInitiated).async {
            normalApp.setTerminated(true)
        }

        await fulfillment(of: [prohibited, accessory, terminated], timeout: 1)
        XCTAssertEqual(Set(unavailable), [9001, 9002, 9003])
    }

    @MainActor func testPolicyWatcherUntracksAndReleasesObservedApplicationsCleanly() async {
        let watcher = AppPolicyWatcher()
        var unavailable: [pid_t] = []
        let alreadyBackground = expectation(description: "already backgrounded app notifies immediately")
        watcher.onUnavailable = { pid in
            unavailable.append(pid)
            if pid == 9012 { alreadyBackground.fulfill() }
        }

        weak var weakFirst: StubRunningApplication?
        weak var weakSecond: StubRunningApplication?
        autoreleasepool {
            let first = StubRunningApplication(pid: 9010)
            let second = StubRunningApplication(pid: 9011)
            let third = StubRunningApplication(pid: 9012, policy: .prohibited)
            weakFirst = first
            weakSecond = second
            watcher.track(first)
            watcher.track(second)
            watcher.track(third)
            XCTAssertNotNil(watcher.application(for: 9010))
            XCTAssertNil(watcher.application(for: 9012))
            watcher.retain(pids: [9010])
            XCTAssertNil(watcher.application(for: 9011))
            watcher.untrack(9010)
            XCTAssertNil(watcher.application(for: 9010))
        }
        XCTAssertNil(weakFirst)
        XCTAssertNil(weakSecond)
        await fulfillment(of: [alreadyBackground], timeout: 1)
        XCTAssertEqual(unavailable, [9012])
    }
}
