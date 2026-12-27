import AppKit

// Two disposable AppKit processes. Each may operate on its own AX elements
// without giving a test runner permission to control other apps.
@main
struct Fixture {
    @MainActor static func main() {
        let args = CommandLine.arguments
        let group = args[1]
        let folder = args[2] + "/"
        func put(_ file: String, _ value: String) {
            try! value.write(toFile: folder + file, atomically: true, encoding: .utf8)
        }
        func get(_ file: String) -> String? {
            try? String(contentsOfFile: folder + file, encoding: .utf8)
        }
        if group == "check" {
            let ids = ["A1", "A2", "B"].compactMap { Int(get($0) ?? "") }
            let order = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as! [[String: Any]])
                .compactMap { $0[kCGWindowNumber as String] as? Int }.filter(ids.contains)
            let names = order.map { ["A1", "A2", "B"][ids.firstIndex(of: $0)!] }.joined(separator: ",")
            let key =
                get("activeA") == get("A1")
                ? "A1" : get("activeA") == get("A2") ? "A2" : get("activeB") == get("B") ? "B" : "none"
            print(names, key)
            exit(names == args[3] && key == args[4] ? 0 : 1)
        }
        let app = NSApplication.shared
        if group == "quit" {
            app.setActivationPolicy(.accessory)
            guard let process = NSRunningApplication(processIdentifier: Int32(args[3])!),
                process.executableURL == NSRunningApplication.current.executableURL
            else { exit(1) }
            let menu = TileMenu(name: "Fixture", running: process)
            let index = menu.indexOfItem(withTitle: "Quit Fixture")
            guard index >= 0 else { exit(1) }
            menu.performActionForItem(at: index)
            for _ in 0..<40 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if process.isTerminated { exit(0) }
            }
            exit(1)
        }
        if group == "activate" {
            app.setActivationPolicy(.accessory)
            guard Windows.activate(Int32(args[3])!) else { exit(1) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            exit(0)
        }

        app.setActivationPolicy(.regular)
        var windows: [NSWindow] = []
        for label in group == "A" ? ["A1", "A2"] : ["B"] {
            let frame = NSRect(x: 100 + 50 * windows.count, y: 180, width: 300, height: 190)
            let window = NSWindow(
                contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            window.title = "PaneDock test " + label
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
            put(label, String(window.windowNumber))
        }
        app.activate(ignoringOtherApps: true)
        let managed = windows
        Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
            MainActor.assumeIsolated {
                if let label = get("close" + group) {
                    try? FileManager.default.removeItem(atPath: folder + "close" + group)
                    let info = Application(pid: getpid(), name: "Fixture", active: app.isActive)
                    guard
                        let target = Windows.read(info)?.windows.first(where: {
                            $0.title == "PaneDock test " + label
                        })
                    else {
                        put("closed" + group, "missing window")
                        return
                    }
                    let menu = TileMenu(
                        name: "Fixture", running: NSRunningApplication.current,
                        close: {
                            let pressed = Windows.close(target)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                let staleRejected = !Windows.close(target)
                                put(
                                    "closed" + group,
                                    pressed && staleRejected ? "ok" : "close failed or accepted stale window")
                            }
                        })
                    menu.performActionForItem(at: menu.indexOfItem(withTitle: "Close Window"))
                }
                if let label = get("minimize" + group) {
                    managed.first { $0.title == "PaneDock test " + label }?.miniaturize(nil)
                    try? FileManager.default.removeItem(atPath: folder + "minimize" + group)
                }
                if let label = get("select" + group) {
                    let info = Application(pid: getpid(), name: "Fixture", active: app.isActive)
                    let list = Windows.read(info)?.windows ?? []
                    let target = list.first { $0.title == "PaneDock test " + label }
                    let ok = target.map(Windows.select) ?? false
                    put("result" + group, ok ? "ok" : "failed (\(list.count) windows)")
                    try? FileManager.default.removeItem(atPath: folder + "select" + group)
                }
                let key = String(app.isActive ? app.keyWindow?.windowNumber ?? 0 : 0)
                if get("active" + group) != key { put("active" + group, key) }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { _ in exit(0) }
        withExtendedLifetime(windows) { app.run() }
    }
}
