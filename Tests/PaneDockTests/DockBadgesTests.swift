import AppKit
import XCTest

@testable import PaneDock

final class DockBadgesTests: XCTestCase {
    func testNormalizeBadges() {
        XCTAssertNil(DockBadges.normalize(nil))
        XCTAssertNil(DockBadges.normalize(""))
        XCTAssertNil(DockBadges.normalize("   "))
        XCTAssertNil(DockBadges.normalize("0"))
        XCTAssertEqual(DockBadges.normalize(" 3 \n"), "3")
        XCTAssertEqual(DockBadges.normalize("999"), "999")
        XCTAssertEqual(DockBadges.normalize("1200"), "999+")
        XCTAssertEqual(DockBadges.normalize("•"), "•")
        XCTAssertEqual(DockBadges.normalize("NEW!!"), "NEW!")
    }

    func testResolveBundleIDUsesCachesWithoutTouchingDisk() {
        let fakeURL = URL(fileURLWithPath: "/Nonexistent/Slack.app").standardizedFileURL
        var cache: [URL: String] = [fakeURL: "com.tinyspeck.slackmacgap"]
        let names = ["Mail": "com.apple.mail"]
        XCTAssertEqual(
            DockBadges.resolveBundleID(url: fakeURL, title: nil, urlCache: &cache, nameMap: names),
            "com.tinyspeck.slackmacgap")
        XCTAssertEqual(
            DockBadges.resolveBundleID(url: nil, title: "Mail", urlCache: &cache, nameMap: names),
            "com.apple.mail")
        XCTAssertNil(
            DockBadges.resolveBundleID(url: nil, title: "Unknown", urlCache: &cache, nameMap: names))
    }

    @MainActor func testCoalescingDiffSuppressionAndPauseLifecycle() async {
        var reads = 0
        var nextResult: [String: String] = ["com.apple.mail": "2"]
        let first = expectation(description: "initial badge delivered")
        let changed = expectation(description: "changed badge delivered")
        let cleared = expectation(description: "cleared on deactivate")
        var published: [[String: String]] = []

        let badges = DockBadges(interval: 0) { urls, _ in
            reads += 1
            return (nextResult, urls)
        }
        badges.onChange = { values in
            published.append(values)
            switch published.count {
            case 1: first.fulfill()
            case 2: changed.fulfill()
            case 3: cleared.fulfill()
            default: XCTFail("Unexpected badge update: \(values)")
            }
        }

        badges.setActive(true)
        await fulfillment(of: [first], timeout: 1)
        XCTAssertEqual(reads, 1)

        // Same badge value should NOT notify again.
        badges.refreshNow()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(published.count, 1)

        // While paused, scheduled refreshes are ignored.
        badges.setPaused(true)
        nextResult = ["com.apple.mail": "5"]
        badges.refreshNow()
        badges.scheduleRefresh(after: 0.02)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads, 2)

        // Burst of coalesced triggers after resume executes one read.
        badges.setPaused(false)
        for _ in 0..<5 { badges.scheduleRefresh(after: 0.03) }
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(published.last, ["com.apple.mail": "5"])

        badges.setActive(false)
        await fulfillment(of: [cleared], timeout: 1)
        XCTAssertEqual(published.last, [:])
    }

    @MainActor func testBarUpdatesOnlyAffectedTilesAndBadgesFirstWindowPerApp() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bar = Bar()
        defer { bar.hide() }
        let slack = PinnedApp(id: "com.slack", name: "Slack", url: Bundle.main.bundleURL)
        let notes = PinnedApp(id: "com.notes", name: "Notes", url: Bundle.main.bundleURL)
        let w1 = Window(
            pid: 901, element: AXUIElementCreateApplication(901), appName: "Mail", title: "Inbox",
            minimized: false, focused: true)
        let w2 = Window(
            pid: 901, element: AXUIElementCreateSystemWide(), appName: "Mail", title: "Compose",
            minimized: false, focused: false)
        let ids: [pid_t: String] = [901: "com.apple.mail"]
        bar.display(
            [w1, w2], screen: screen, compact: true, pins: [slack, notes], bundleIDs: ids)
        let panel = try XCTUnwrap(
            NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
        panel.displayIfNeeded()
        CATransaction.flush()

        let buttons = try XCTUnwrap(panel.contentView).subviews.compactMap { $0 as? NSButton }
            .sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(buttons.count, 4)
        for button in buttons { XCTAssertFalse(try XCTUnwrap(button.layer).needsDisplay()) }

        bar.updateBadges(["com.slack": "3", "com.apple.mail": "5"])
        XCTAssertEqual(buttons[0].accessibilityLabel(), "Slack (3)")
        XCTAssertEqual(buttons[1].accessibilityLabel(), "Notes")
        XCTAssertEqual(buttons[2].accessibilityLabel(), "Mail · 1 (5) — Inbox")
        XCTAssertEqual(buttons[3].accessibilityLabel(), "Mail · 2 — Compose")
        XCTAssertTrue(try XCTUnwrap(buttons[0].layer).needsDisplay())
        XCTAssertFalse(try XCTUnwrap(buttons[1].layer).needsDisplay())
        XCTAssertTrue(try XCTUnwrap(buttons[2].layer).needsDisplay())
        XCTAssertFalse(try XCTUnwrap(buttons[3].layer).needsDisplay())
    }
}
