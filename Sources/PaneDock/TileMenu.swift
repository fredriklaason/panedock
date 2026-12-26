import AppKit

// Take a snapshot when the menu opens. A window can disappear and its tile can
// be reused before the user chooses the command.
final class TileMenu: NSMenu {
    struct PinAction {
        let pinned: Bool
        let perform: () -> Void
    }

    private let pinAction: PinAction?
    private let closeWindow: (() -> Void)?
    private let openApp: (() -> Void)?
    private let app: NSRunningApplication?

    init(
        name: String, running: NSRunningApplication?, close: (() -> Void)? = nil, open: (() -> Void)? = nil,
        pin: PinAction? = nil
    ) {
        pinAction = pin
        closeWindow = close
        openApp = open
        app = running
        super.init(title: name)
        if open != nil {
            addItem(withTitle: "Open \(name)", action: #selector(launch), keyEquivalent: "").target = self
        }
        if close != nil {
            addItem(withTitle: "Close Window", action: #selector(closeSelected), keyEquivalent: "").target =
                self
        }
        if let pin {
            addItem(
                withTitle: pin.pinned ? "Unpin from PaneDock" : "Pin to PaneDock",
                action: #selector(changePin), keyEquivalent: ""
            ).target = self
        }
        if let running, !running.isTerminated, running.bundleIdentifier != "com.apple.finder",
            running.processIdentifier != getpid()
        {
            if !items.isEmpty { addItem(.separator()) }
            addItem(withTitle: "Quit \(name)", action: #selector(quit), keyEquivalent: "").target = self
        }
    }

    // With no positioning item AppKit anchors the menu by its upper leading corner.
    static func anchor(center: CGFloat, barTop: CGFloat, size: CGSize, screen: CGRect, rtl: Bool) -> CGPoint {
        let left = max(screen.minX + 8, min(floor(center - size.width / 2), screen.maxX - size.width - 8))
        return CGPoint(x: rtl ? left + size.width : left, y: min(screen.maxY - 8, barTop + 8 + size.height))
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func changePin() { pinAction?.perform() }
    @objc private func launch() { openApp?() }
    @objc private func closeSelected() { closeWindow?() }
    @objc private func quit() {
        guard let app, !app.isTerminated else { return }
        if !app.terminate() { NSSound.beep() }
    }
}
