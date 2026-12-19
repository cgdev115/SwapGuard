import AppKit
import Foundation

if CommandLine.arguments.contains("--check") {
    // One-shot independent comparison. The monitor itself uses no shell tools
    // for VM, disk or process metrics.
    let s = Sample(time: Int64(Date().timeIntervalSince1970))
    print("Swap used \(gb(s.used)) · \(s.files) files · compressed \(gb(s.compressed)) · pressure \(s.pressure.rawValue) · disk free \(gb(s.diskFree))")
    if let raw = try? Shell.run("/usr/sbin/sysctl", ["vm.swapusage"]), let swap = TextMetrics.swap(raw) {
        print("sysctl swap used \(gb(swap.used))")
    }
    if let raw = try? Shell.run("/usr/bin/vm_stat", []), let vm = TextMetrics.vm(raw),
       let compressed = vm["Pages occupied by compressor"] {
        print("vm_stat compressed \(gb(compressed))")
    }
    let rows = Processes.scan()
    print("\(rows.count) readable tasks · name, PID, parent, RSS, footprint")
    for row in rows.prefix(8) {
        print(row.name, row.pid, row.parentName, sizeText(row.usage.rss), sizeText(row.usage.footprint))
    }
    print("Family, count, RSS, footprint")
    for family in Family.allCases {
        let group = Rollup(family: family, members: rows.filter { $0.family == family })
        print(family.rawValue, group.members.count, sizeText(group.rss), sizeText(group.footprint))
        if family == .simulator {
            var tracker = SimulatorTracker()
            tracker.observe(group.members, at: s.time)
            let state = tracker.status
            print("Simulator · \(state.activity) · \(sizeText(state.eligible)) toward limit" +
                  (state.eligibleEstimated ? " (RSS fallback)" : ""))
        }
    }
} else {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.setActivationPolicy(.accessory)
    application.delegate = delegate
    application.run()
}
