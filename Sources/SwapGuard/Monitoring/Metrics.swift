import Foundation
import Probe

let MiB: Int64 = 1 << 20
let GiB: Int64 = 1 << 30

enum Pressure: String, Codable {
    case normal = "Normal", warn = "Warn", critical = "Critical", unknown = "Unknown"
    init(_ level: Int32) {
        switch level {
        case 1: self = .normal
        case 2: self = .warn
        case 4: self = .critical
        default: self = .unknown
        }
    }
}

struct Sample: Codable {
    var time: Int64
    var total, used, available, active, wired, compressed, stored, free, purgeable: Int64
    var diskFree, diskTotal, boot, files, fileSize: Int64
    var pressure: Pressure
    var loads: [Double]
    var snapshots: Int?
    var simulator: SimulatorStatus?
    init(time: Int64, snapshots: Int? = nil, raw s: SGSystem = sg_system()) {
        self.time = time
        self.snapshots = snapshots
        total = s.total; used = s.used; available = s.available
        active = s.active; wired = s.wired; compressed = s.compressed; stored = s.stored
        free = s.free; purgeable = s.purgeable
        diskFree = s.diskFree; diskTotal = s.diskTotal; boot = s.boot
        files = s.files; fileSize = s.fileSize
        pressure = Pressure(s.pressure)
        loads = [s.loads.0, s.loads.1, s.loads.2]
    }
}

// Text equivalents of the binary sysctl and Mach readings, also used by the
// command-line cross-check so changes in tool output are easy to diagnose.
enum TextMetrics {
    static func swap(_ text: String) -> (total: Int64, used: Int64, free: Int64)? {
        let tokens = text.replacingOccurrences(of: "=", with: " = ").split(whereSeparator: \.isWhitespace)
        func bytes(_ key: Substring) -> Int64? {
            guard let i = tokens.firstIndex(of: key), i+2 < tokens.count, tokens[i+1] == "=" else { return nil }
            let value = tokens[i+2].uppercased()
            let units: [Character: Double] = ["B":1, "K":1024, "M":Double(MiB), "G":Double(GiB), "T":1099511627776]
            guard let suffix = value.last, let unit = units[suffix], let number = Double(value.dropLast()),
                  number >= 0, number * unit < Double(Int64.max) else { return nil }
            return Int64(number * unit)
        }
        guard let t = bytes("total"), let u = bytes("used"), let f = bytes("free") else { return nil }
        return (t, u, f)
    }

    static func vm(_ text: String) -> [String: Int64]? {
        let lines = text.split(separator: "\n")
        guard let header = lines.first, let range = header.range(of: "page size of "),
              let page = Int64(header[range.upperBound...].prefix(while: \.isNumber)), page > 0 else { return nil }
        var result = [String: Int64]()
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].hasPrefix("Pages "),
                  let n = Int64(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " .\t\r"))),
                  n >= 0, n <= Int64.max / page else { continue }
            result[String(parts[0])] = n * page
        }
        return result["Pages free"] == nil ? nil : result
    }

    static func snapshots(_ text: String) -> Int {
        text.split(separator: "\n").filter { $0.hasPrefix("com.apple.TimeMachine.") }.count
    }
}
