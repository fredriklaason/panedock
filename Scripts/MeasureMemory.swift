import Foundation

// Sample from outside PaneDock so measuring memory adds no work to its event loop.
let args = CommandLine.arguments
guard args.count == 3, let pid = pid_t(args[1]), pid > 0,
    let duration = Double(args[2]), duration.isFinite, duration > 0
else {
    FileHandle.standardError.write(Data("Usage: MeasureMemory <PaneDock PID> <seconds>\n".utf8))
    exit(1)
}

let start = ProcessInfo.processInfo.systemUptime
var launched: UInt64?
var lastPeak: UInt64 = 0
var lastPrint = -Double.infinity
print("seconds  footprint_MiB  lifetime_peak_MiB  resident_MiB")
while true {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0, launched == nil || launched == info.ri_proc_start_abstime else {
        FileHandle.standardError.write(Data("Process exited or unavailable.\n".utf8))
        exit(1)
    }
    launched = info.ri_proc_start_abstime
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    let peak = info.ri_lifetime_max_phys_footprint
    if elapsed - lastPrint >= 1 || peak > lastPeak || elapsed >= duration {
        let mib = 1024.0 * 1024.0
        print(
            String(
                format: "%7.3f  %13.2f  %17.2f  %12.2f", elapsed, Double(info.ri_phys_footprint) / mib,
                Double(peak) / mib, Double(info.ri_resident_size) / mib))
        fflush(stdout)
        lastPrint = elapsed
        lastPeak = peak
    }
    if elapsed >= duration { break }
    Thread.sleep(forTimeInterval: min(0.05, duration - elapsed))
}
