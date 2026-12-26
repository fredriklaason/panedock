import AppKit

class ProbeWindow: NSWindow {
    var titleReads = 0

    override func accessibilityTitle() -> String? {
        titleReads += 1
        return super.accessibilityTitle()
    }
}

let args = CommandLine.arguments
let many = args.count == 3 && args[2] == "--many"
guard args.count == 2 || many, let pid = pid_t(args[1]), pid > 0 else {
    fatalError("Usage: MeasureTitles <PaneDock PID> [--many]")
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let windows = (0..<(many ? 12 : 1)).map { index in
    let window = ProbeWindow(
        contentRect: NSRect(x: 120, y: 200, width: 420, height: 240),
        styleMask: [.closable, .titled, .resizable],
        backing: .buffered, defer: false)
    window.title = "Title fixture \(index)"
    window.isReleasedWhenClosed = false
    window.animationBehavior = .none
    if many { window.orderBack(nil) } else { window.makeKeyAndOrderFront(nil) }
    return window
}
if !many { app.activate(ignoringOtherApps: true) }

// ps rounds to hundredths of a second, which can hide the cost of a whole batch.
func cpuMilliseconds() -> Double {
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else {
        fatalError("Cannot read CPU time for process \(pid)")
    }
    var scale = mach_timebase_info_data_t()
    mach_timebase_info(&scale)
    return Double(info.pti_total_user + info.pti_total_system) * Double(scale.numer) / Double(scale.denom) / 1e6
}

DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    var count = 0
    let start = cpuMilliseconds()
    var previous = start
    for window in windows { window.titleReads = 0 }
    Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
        count += 1
        windows[0].title = "PaneDock title timing fixture \(count)"
        if count % 100 == 0 {
            let time = cpuMilliseconds()
            print(count, "changes,", String(format: "%.2f ms CPU in last 100", time - previous))
            previous = time
        }
        if count == (many ? 600 : 200) {
            timer.invalidate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.3) {
                let elapsed = cpuMilliseconds() - start
                print(windows.count, "windows,", count, "changes,", String(format: "%.2f ms CPU", elapsed))
                print("Title reads per window", windows.map(\.titleReads))
                app.terminate(nil)
            }
        }
    }
}
app.run()
