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
}
