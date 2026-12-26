import AppKit

// Run alongside PaneDock on a quiet desktop with room for an additional tile.
// The probe samples only window metadata. No Accessibility permission required.
func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
let many = CommandLine.arguments.dropFirst().first == "--many"
class Sibling: NSWindow {
    override func accessibilityTitle() -> String? {
        // Simulate older windows whose Accessibility providers take 4 ms each.
        Thread.sleep(forTimeInterval: 0.004)
        return super.accessibilityTitle()
    }
}
func snapshot() -> (width: Int, visible: Bool) {
    var width = 0
    var visible = 0
    let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as! [[String: Any]]
    for w in list {
        if w["kCGWindowOwnerPID"] as? Int32 == getpid(), w["kCGWindowLayer"] as? Int == 0 {
            visible += 1
        }
        if w["kCGWindowOwnerName"] as? String == "PaneDock", w["kCGWindowLayer"] as? Int == 3,
            let box = w["kCGWindowBounds"] as? [String: NSNumber], let size = box["Width"]
        {
            width = max(width, size.intValue)
        }
    }
    return (width, visible > (many ? 4 : 0))
}
func report(_ label: String, _ times: [Double]) {
    let v = times.sorted()
    func percentile(_ p: Double) -> Double { v[Int(ceil(p * Double(v.count))) - 1] }
    print(
        label, String(format: "median %.2f p95 %.2f max %.2f ms", percentile(0.5), percentile(0.95), v.last!),
        "under16", v.filter { $0 < 16 }.count, "/", v.count)
}

let app = NSApplication.shared
var base = 0
let trials = 30
var opened = [Double]()
var closed = [Double]()
var showLag = [Double]()
var hideLag = [Double]()
var intervals = [Double]()

let probe = DispatchQueue(label: "PaneDock.measure", qos: .userInitiated)
var window: NSWindow?
@MainActor func step() {
    let opening = window == nil
    if opening {
        guard snapshot().width == base else { fatalError("Desktop changed") }
        let w = NSWindow(
            contentRect: NSRect(x: 120, y: 200, width: 420, height: 240),
            styleMask: [.closable, .titled, .resizable], backing: .buffered, defer: false)
        w.title = "PaneDock timing fixture"
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        window = w
    }
    let start = now()
    probe.async {
        var bar: Double?
        var visibility: Double?
        var last = start
        while true {
            let state = autoreleasepool { snapshot() }
            let t = now()
            intervals.append(t - last)
            last = t
            if visibility == nil && state.visible == opening { visibility = t - start }
            if bar == nil && (opening ? state.width > base : state.width == base) { bar = t - start }
            guard t - start < 3000 else {
                fatalError(
                    "Timed out. Check bar capacity and Accessibility access. Width \(state.width), baseline \(base), visible \(state.visible)"
                )
            }
            if let b = bar, let v = visibility {
                print(
                    opening ? "open" : "close", closed.count + 1,
                    String(format: "request-to-bar %.2f visibility-to-bar %.2f ms", b, b - v))
                if opening {
                    opened.append(b)
                    showLag.append(b - v)
                } else {
                    closed.append(b)
                    hideLag.append(b - v)
                }
                if closed.count == trials {
                    report("Open request", opened)
                    report("Close request", closed)
                    report("Visible to growth", showLag)
                    report("Hidden to shrink", hideLag)
                    report("Sample interval", intervals)
                    DispatchQueue.main.async { app.terminate(nil) }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { step() }
                }
                return
            }
            usleep(1000)
        }
    }
    if opening {
        window!.makeKeyAndOrderFront(nil)
        if !app.isActive { app.activate(ignoringOtherApps: true) }
    } else {
        window?.close()
        window = nil
    }
}
app.setActivationPolicy(.regular)
var siblings: [NSWindow] = []
if many {
    for index in 1...4 {
        let w = Sibling(
            contentRect: NSRect(x: 120, y: 200, width: 280, height: 140),
            styleMask: [.closable, .titled, .resizable], backing: .buffered, defer: false)
        w.title = "Existing window \(index)"
        w.animationBehavior = .none
        w.orderBack(nil)
        siblings.append(w)
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
    base = snapshot().width
    guard base > 0 else { fatalError("Run PaneDock first") }
    step()
}
app.run()
