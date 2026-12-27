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
    private let minimizeWindow: (() -> Void)?
    private let newWindowAction: (() -> Void)?
    private let openApp: (() -> Void)?
    private let app: NSRunningApplication?

    init(
        name: String, running: NSRunningApplication?, close: (() -> Void)? = nil,
        minimize: (() -> Void)? = nil, newWindow: (() -> Void)? = nil,
        open: (() -> Void)? = nil, pin: PinAction? = nil
    ) {
        pinAction = pin
        closeWindow = close
        minimizeWindow = minimize
        newWindowAction = newWindow
        openApp = open
        app = running
        super.init(title: name)
        if open != nil {
            let label = (running?.isHidden == true) ? "Show \(name)" : "Open \(name)"
            addItem(withTitle: label, action: #selector(launch), keyEquivalent: "").target = self
        }
        if newWindow != nil {
            addItem(withTitle: "New Window", action: #selector(openNewWindow), keyEquivalent: "").target = self
        }
        if minimize != nil {
            addItem(withTitle: "Minimize", action: #selector(minimizeSelected), keyEquivalent: "").target = self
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
        if let running, !running.isTerminated, running.activationPolicy == .regular,
            running.processIdentifier != getpid()
        {
            let isFinder = running.bundleIdentifier == "com.apple.finder"
            let alreadyHasShow = open != nil && running.isHidden
            if (!alreadyHasShow || !isFinder), !items.isEmpty { addItem(.separator()) }
            if !alreadyHasShow {
                let title = running.isHidden ? "Show \(name)" : "Hide \(name)"
                addItem(withTitle: title, action: #selector(toggleHide), keyEquivalent: "").target = self
            }
            if !isFinder {
                let quitItem = addItem(withTitle: "Quit \(name)", action: #selector(quit), keyEquivalent: "")
                quitItem.target = self
                let forceQuitItem = addItem(
                    withTitle: "Force Quit \(name)", action: #selector(forceQuit), keyEquivalent: "")
                forceQuitItem.target = self
                forceQuitItem.isAlternate = true
                forceQuitItem.keyEquivalentModifierMask = .option
            }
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
    @objc private func openNewWindow() { newWindowAction?() }
    @objc private func minimizeSelected() { minimizeWindow?() }
    @objc private func closeSelected() { closeWindow?() }
    @objc private func toggleHide() {
        guard let app, !app.isTerminated else { return }
        if app.isHidden {
            if !app.unhide() { NSSound.beep() }
            app.activate(options: [])
        } else {
            if !app.hide() { NSSound.beep() }
        }
    }
    @objc private func quit() {
        guard let app, !app.isTerminated else { return }
        if !app.terminate() { NSSound.beep() }
    }
    @objc private func forceQuit() {
        guard let app, !app.isTerminated else { return }
        if !app.forceTerminate() { NSSound.beep() }
    }
}
