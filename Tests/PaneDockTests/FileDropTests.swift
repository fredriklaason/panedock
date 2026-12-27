import AppKit
import XCTest

@testable import PaneDock

final class FileDropTests: XCTestCase {
    @MainActor func testDropFollowsTheCurrentWindowAndLauncher() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        guard
            let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular && $0.bundleURL != nil
            })
        else { throw XCTSkip("No regular app is running in this session") }
        let bar = Bar()
        defer { bar.hide() }
        func window(_ pid: pid_t) -> Window {
            Window(
                pid: pid, element: AXUIElementCreateApplication(pid), appName: "Test", title: "Test",
                minimized: false, focused: false)
        }
        let drag = FileDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        bar.display([window(app.processIdentifier)], screen: screen, compact: true)
        let panel = try XCTUnwrap(
            NSApp.windows.first { $0.isVisible && $0 is NSPanel && $0.frame.height == 60 })
        func button() throws -> NSButton {
            try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        }
        let tile = try button()
        XCTAssertEqual(tile.draggingEntered(drag), [])
        XCTAssertTrue(drag.draggingPasteboard.writeObjects([Bundle.main.bundleURL as NSURL]))
        XCTAssertEqual(tile.draggingEntered(drag), .copy)
        tile.draggingExited(drag)
        bar.display([window(991234)], screen: screen, compact: true)
        XCTAssertTrue(try button() === tile)
        XCTAssertEqual(tile.draggingEntered(drag), [])
        let pin = PinnedApp(id: "example", name: "Example", url: Bundle.main.bundleURL)
        bar.display([], screen: screen, compact: true, pins: [pin])
        XCTAssertEqual(try button().draggingEntered(drag), .copy)
    }
}

private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
