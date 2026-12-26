import AppKit

guard CommandLine.arguments.count == 2, let pid = pid_t(CommandLine.arguments[1]), pid > 0 else {
    fatalError("Pass the installed PaneDock PID as the only argument")
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let w = NSWindow(
    contentRect: NSRect(x: 120, y: 200, width: 420, height: 240), styleMask: [.closable, .titled, .resizable],
    backing: .buffered, defer: false)
w.title = "PaneDock title timing fixture"
w.isReleasedWhenClosed = false
w.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
func printCPUTime() {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-p", String(pid), "-o", "time="]
    try! proc.run()
    proc.waitUntilExit()
}
DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    var count = 0
    printCPUTime()
    Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
        count += 1
        w.title = "PaneDock title timing fixture \(count)"
        if count == 200 {
            timer.invalidate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                printCPUTime()
                app.terminate(nil)
            }
        }
    }
}
app.run()
