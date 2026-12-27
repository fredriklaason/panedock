import AppKit

struct HoverText: Equatable {
    let name: String
    let title: String?

    init(name: String, title: String? = nil, notification: String? = nil) {
        self.name = notification.map { "\(name) (\($0))" } ?? name
        self.title = title
    }

    init(window: Window, number: Int?, notification: String? = nil) {
        let base = window.appName + (number.map { " · \($0)" } ?? "")
        let withBadge = notification.map { "\(base) (\($0))" } ?? base
        name = withBadge + (window.minimized ? " · Minimized" : "")
        title = window.title == window.appName ? nil : window.title
    }

    var description: String { [name, title].compactMap { $0 }.joined(separator: " — ") }
}

// One non-interactive label per bar. Uses lightweight CATextLayers instead of
// NSTextField to avoid pulling in AppKit's text-field machinery.
final class HoverLabel {
    private weak var anchor: NSView?
    private var pending: DispatchWorkItem?
    private var panel: NSPanel?
    private var nameLayer: CATextLayer?
    private var titleLayer: CATextLayer?
    private var lastShown = -Double.infinity
    private var text: HoverText?

    private static let primaryFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let secondaryFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let primaryColor = NSColor.white.cgColor
    private static let secondaryColor = NSColor(white: 0.78, alpha: 1).cgColor
    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        return style
    }()
    private static let primaryAttrs: [NSAttributedString.Key: Any] = [
        .font: primaryFont, .paragraphStyle: paragraph,
    ]
    private static let secondaryAttrs: [NSAttributedString.Key: Any] = [
        .font: secondaryFont, .paragraphStyle: paragraph,
    ]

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

    private func makeTextLayer() -> CATextLayer {
        let layer = CATextLayer()
        layer.isWrapped = true
        layer.alignmentMode = .center
        return layer
    }

    private func measure(
        _ value: String, secondary: Bool, limit: CGFloat, maxHeight: CGFloat
    ) -> NSSize {
        let attrs = secondary ? Self.secondaryAttrs : Self.primaryAttrs
        let bounds = (value as NSString).boundingRect(
            with: NSSize(width: limit, height: maxHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
        return NSSize(width: ceil(min(limit, bounds.width)) + 2, height: ceil(bounds.height))
    }

    private func configure(
        _ layer: CATextLayer, value: String, secondary: Bool, scale: CGFloat
    ) {
        layer.contentsScale = scale
        layer.font = secondary ? Self.secondaryFont : Self.primaryFont
        layer.fontSize = secondary ? 11 : 13
        layer.foregroundColor = secondary ? Self.secondaryColor : Self.primaryColor
        if (layer.string as? String) != value { layer.string = value }
    }

    private func show() {
        guard let anchor, let bar = anchor.window, bar.isVisible, let screen = bar.screen, let text else {
            dismiss()
            return
        }
        let bubble = panel ?? makePanel()
        panel = bubble
        let rootLayer = bubble.contentView!.layer!
        let scale = max(1, screen.backingScaleFactor)

        let limit = min(480, screen.frame.width - 44)
        let maxHeight = screen.frame.height / 2
        let hasSubtitle = text.title != nil

        let name = nameLayer ?? makeTextLayer()
        nameLayer = name
        if name.superlayer == nil { rootLayer.addSublayer(name) }
        let nameSize = measure(text.name, secondary: hasSubtitle, limit: limit, maxHeight: maxHeight)

        var titleSize: NSSize?
        if let subtitle = text.title {
            let field = titleLayer ?? makeTextLayer()
            titleLayer = field
            if field.superlayer == nil { rootLayer.addSublayer(field) }
            titleSize = measure(subtitle, secondary: false, limit: limit, maxHeight: maxHeight)
        } else {
            titleLayer?.removeFromSuperlayer()
        }

        let width = max(nameSize.width, titleSize?.width ?? 0) + 24
        let lower = titleSize.map { $0.height + 3 } ?? 0
        let height = nameSize.height + lower + 16
        let center = bar.convertToScreen(anchor.convert(anchor.bounds, to: nil)).midX
        let x = min(max(floor(center - width / 2), screen.frame.minX + 8), screen.frame.maxX - width - 8)
        let wasVisible = bubble.isVisible
        bubble.setFrame(NSRect(x: x, y: bar.frame.maxY + 7, width: width, height: height), display: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        configure(name, value: text.name, secondary: hasSubtitle, scale: scale)
        name.frame = CGRect(x: 12, y: 8 + lower, width: width - 24, height: nameSize.height)
        if let subtitle = text.title, let titleSize, let field = titleLayer {
            configure(field, value: subtitle, secondary: false, scale: scale)
            field.frame = CGRect(x: 12, y: 8, width: width - 24, height: titleSize.height)
        }
        CATransaction.commit()
        if !wasVisible {
            bubble.alphaValue = 0
            bubble.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.09
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bubble.animator().alphaValue = 1
            }
        } else if bubble.alphaValue < 1 {
            bubble.alphaValue = 1
        }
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
