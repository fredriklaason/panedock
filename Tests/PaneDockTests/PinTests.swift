import AppKit
import XCTest

@testable import PaneDock

final class PinTests: XCTestCase {
    private func isolatedPreferences() throws -> UserDefaults {
        let suite = "test.panedock.pins.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { prefs.removePersistentDomain(forName: suite) }
        return prefs
    }

    private let finder = PinnedApp(
        id: "com.apple.finder", name: "Finder",
        url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))

    @MainActor func testLaunchEnvironmentClearsInheritedElectronNodeMode() {
        let key = "ELECTRON_RUN_AS_NODE"
        let original = getenv(key).map { String(cString: $0) }
        defer {
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }
        XCTAssertEqual(setenv(key, "1", 1), 0)
        App.prepareLaunchEnvironment()
        XCTAssertNil(getenv(key), "Pinned Electron apps must launch in GUI mode")
    }

    func testAppsHostURLPrefersRunningSpotlightHostAndFallsBackToInstalled() {
        let campo = URL(fileURLWithPath: "/System/Applications/Siri AI.app")
        let spotlight = URL(fileURLWithPath: "/System/Library/CoreServices/Spotlight.app")

        XCTAssertEqual(
            PinnedApp.appsHostURL(
                running: { $0 == "com.apple.Spotlight" ? spotlight : nil },
                installed: { $0 == "com.apple.campo" ? campo : spotlight }),
            spotlight)
        XCTAssertEqual(
            PinnedApp.appsHostURL(
                running: { $0 == "com.apple.campo" ? campo : nil },
                installed: { _ in spotlight }),
            campo)
        XCTAssertEqual(
            PinnedApp.appsHostURL(
                running: { _ in nil },
                installed: { $0 == "com.apple.campo" ? campo : spotlight }),
            campo)
        XCTAssertEqual(
            PinnedApp.appsHostURL(
                running: { _ in nil },
                installed: { $0 == "com.apple.Spotlight" ? spotlight : nil }),
            spotlight)
        XCTAssertNil(PinnedApp.appsHostURL(running: { _ in nil }, installed: { _ in nil }))
    }

    func testBackgroundAgentsAreExcludedFromWindowlessRunningApps() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("panedock-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func makeBundle(_ name: String, plist: [String: Any]) throws -> URL {
            let app = root.appendingPathComponent("\(name).app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return app
        }

        let uiElement = try makeBundle(
            "Agent", plist: ["CFBundleIdentifier": "test.agent.ui", "LSUIElement": true])
        let uiElementString = try makeBundle(
            "AgentString", plist: ["CFBundleIdentifier": "test.agent.str", "LSUIElement": "1"])
        let backgroundOnly = try makeBundle(
            "Daemon", plist: ["CFBundleIdentifier": "test.agent.bg", "LSBackgroundOnly": true])
        let normal = try makeBundle("Normal", plist: ["CFBundleIdentifier": "test.normal.app"])

        XCTAssertTrue(PinnedApp.isBackgroundAgent(bundleID: "test.agent.ui", bundleURL: uiElement))
        XCTAssertTrue(PinnedApp.isBackgroundAgent(bundleID: "test.agent.str", bundleURL: uiElementString))
        XCTAssertTrue(PinnedApp.isBackgroundAgent(bundleID: "test.agent.bg", bundleURL: backgroundOnly))
        XCTAssertTrue(PinnedApp.isBackgroundAgent(bundleID: "com.apple.campo", bundleURL: normal))
        XCTAssertTrue(PinnedApp.isBackgroundAgent(bundleID: "com.apple.Spotlight", bundleURL: normal))
        XCTAssertFalse(PinnedApp.isBackgroundAgent(bundleID: "test.normal.app", bundleURL: normal))
        XCTAssertFalse(PinnedApp.isBackgroundAgent(bundleID: finder.id, bundleURL: finder.url))
    }

    func testImportedPinsRespectExistingExclusionsAndReenableWithoutDuplication() throws {
        let prefs = try isolatedPreferences()
        prefs.set([finder.id], forKey: "excludedPins")
        let store = PinStore(preferences: prefs, imported: [finder])
        XCTAssertFalse(store.isPinned(finder.id))
        store.setPinned(true, app: finder)
        let next = PinStore(preferences: prefs, imported: [finder])
        XCTAssertTrue(next.isPinned(finder.id))
        XCTAssertEqual(next.apps.map(\.id), [finder.id])
        next.setPinned(false, app: finder)
        let restored = PinStore(preferences: prefs, imported: [finder])
        XCTAssertFalse(restored.isPinned(finder.id))
        XCTAssertEqual(restored.apps.map(\.id), [finder.id])
    }

    func testLocalPinCanBecomeImportedAndUnpinCleanly() throws {
        let prefs = try isolatedPreferences()
        PinStore(preferences: prefs, imported: []).setPinned(true, app: finder)
        let both = PinStore(preferences: prefs, imported: [finder])
        XCTAssertEqual(both.apps.map(\.id), [finder.id])
        both.setPinned(false, app: finder)
        XCTAssertTrue(PinStore(preferences: prefs, imported: []).apps.isEmpty)
    }

    @MainActor func testRightClickPinsAllWindowsAndUnpinsLauncherAfterRestart() throws {
        _ = NSApplication.shared
        let prefs = try isolatedPreferences()
        let store = PinStore(preferences: prefs, imported: [])
        let bar = Bar()
        defer { bar.hide() }
        bar.pinStore = store
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let running = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: finder.id).first)
        let pid = running.processIdentifier
        let list = [AXUIElementCreateApplication(pid), AXUIElementCreateSystemWide()].map {
            Window(pid: pid, element: $0, appName: "Finder", title: "Test", minimized: false, focused: false)
        }
        let ids = [pid: finder.id]
        func display(_ windows: [Window], using pins: PinStore) {
            let layout = AppArrangement(
                order: .dock, windows: windows, pins: pins.apps,
                excluded: pins.excluded, bundleIDs: ids, launchDates: [:])
            bar.display(
                layout.windowIndices.map { windows[$0] }, screen: screen, compact: true,
                pins: layout.pins, windowsBeforePins: layout.windowsBeforePins, bundleIDs: ids)
        }
        display(list, using: store)
        let panel = try XCTUnwrap(
            NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
        let view = try XCTUnwrap(panel.contentView)
        let click = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: 1))
        func menu(_ index: Int) throws -> NSMenu {
            let buttons = view.subviews.compactMap { $0 as? NSButton }
            return try XCTUnwrap(buttons.dropFirst(index).first?.menu(for: click))
        }
        func choose(_ title: String, from menu: NSMenu) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            menu.performActionForItem(at: menu.index(of: item))
        }
        var changes = 0
        store.onChange = { changes += 1 }
        bar.close = { _ in XCTFail("Pinning must never close a window") }
        let first = try menu(0)
        let stale = try menu(1)
        XCTAssertNotNil(first.item(withTitle: "Close Window"))
        XCTAssertNil(first.item(withTitle: "Quit Finder"))
        try choose("Pin to PaneDock", from: first)
        try choose("Pin to PaneDock", from: stale)
        XCTAssertEqual(changes, 1)
        display(list, using: store)
        XCTAssertEqual(view.subviews.compactMap { $0 as? NSButton }.count, 2)
        try choose("Unpin from PaneDock", from: menu(1))
        XCTAssertFalse(store.isPinned(finder.id))
        display(list, using: store)
        try choose("Pin to PaneDock", from: menu(0))
        let restored = PinStore(preferences: prefs, imported: [])
        XCTAssertEqual(restored.apps.map(\.id), [finder.id])
        bar.pinStore = restored
        display([], using: restored)
        let launcher = try menu(0)
        XCTAssertNil(launcher.item(withTitle: "Close Window"))
        let restoredApp = try XCTUnwrap(restored.apps.first)
        XCTAssertNotNil(launcher.item(withTitle: "Open \(restoredApp.name)"))
        try choose("Unpin from PaneDock", from: launcher)
        display([], using: restored)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(PinStore(preferences: prefs, imported: []).apps.isEmpty)
    }
}
