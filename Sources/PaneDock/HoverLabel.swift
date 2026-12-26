import AppKit

struct HoverText: Equatable {
    let name: String
    let title: String?

    init(name: String, title: String? = nil) {
        self.name = name
        self.title = title
    }

    init(window: Window, number: Int?) {
        name = window.appName + (number.map { " · \($0)" } ?? "") + (window.minimized ? " · Minimized" : "")
        title = window.title == window.appName ? nil : window.title
    }

    var description: String { [name, title].compactMap { $0 }.joined(separator: " — ") }
}

// One non-interactive label per bar. There is no polling or global mouse monitor.
final class HoverLabel {
    private weak var anchor: NSView?
    private var pending: DispatchWorkItem?
    private var panel: NSPanel?
    private var lastShown = -Double.infinity
    private var text: HoverText?

    func enter(_ view: NSView, text: HoverText) {
        pending?.cancel()
        anchor = view
        self.text = text
        if panel?.isVisible == true || ProcessInfo.processInfo.systemUptime - lastShown < 0.18 {
            show()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.show() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    func update(_ view: NSView, text: HoverText) {
        guard anchor === view, self.text != text else { return }
        self.text = text
        if panel?.isVisible == true { show() }
    }

    func dismiss(_ view: NSView? = nil) {
        guard view == nil || view === anchor else { return }
        pending?.cancel()
        pending = nil
        anchor = nil
        text = nil
        if panel?.isVisible == true {
            lastShown = ProcessInfo.processInfo.systemUptime
            panel?.orderOut(nil)
        }
    }

    private func show() {
        guard let anchor, let bar = anchor.window, bar.isVisible, let screen = bar.screen, let text else {
            dismiss()
            return
        }
        let bubble = panel ?? makePanel()
        panel = bubble
        let box = bubble.contentView!
        box.subviews.forEach { $0.removeFromSuperview() }

        let limit = min(480, screen.frame.width - 44)
        func line(_ value: String, secondary: Bool) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: value)
            field.font = .systemFont(ofSize: secondary ? 11 : 13, weight: secondary ? .medium : .semibold)
            field.textColor = secondary ? NSColor(white: 0.78, alpha: 1) : .white
            field.alignment = .center
            field.lineBreakMode = .byWordWrapping
            field.preferredMaxLayoutWidth = limit
            let size = field.cell!.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: limit, height: screen.frame.height / 2))
            field.frame.size = NSSize(width: ceil(min(limit, size.width)), height: ceil(size.height))
            box.addSubview(field)
            return field
        }
        let name = line(text.name, secondary: text.title != nil)
        let title = text.title.map { line($0, secondary: false) }
        let width = max(name.frame.width, title?.frame.width ?? 0) + 24
        let lower = title.map { $0.frame.height + 3 } ?? 0
        let height = name.frame.height + lower + 16
        let center = bar.convertToScreen(anchor.convert(anchor.bounds, to: nil)).midX
        let x = min(max(floor(center - width / 2), screen.frame.minX + 8), screen.frame.maxX - width - 8)
        bubble.setFrame(NSRect(x: x, y: bar.frame.maxY + 7, width: width, height: height), display: false)
        name.frame = NSRect(x: 12, y: 8 + lower, width: width - 24, height: name.frame.height)
        if let title { title.frame = NSRect(x: 12, y: 8, width: width - 24, height: title.frame.height) }
        if !bubble.isVisible { bubble.orderFrontRegardless() }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 0.99).cgColor
        view.layer?.cornerRadius = 11
        view.layer?.cornerCurve = .continuous
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        panel.contentView = view
        return panel
    }
}
