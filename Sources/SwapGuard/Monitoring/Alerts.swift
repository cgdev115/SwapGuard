import Foundation

enum Severity: Int, Comparable {
    case good, warning, critical
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    var label: String { ["Normal", "Warning", "Critical"][rawValue] }
}

struct Limits: Codable, Equatable {
    var swap = 8, swapCritical = 20, files = 15, filesCritical = 40
    var disk = 50, diskCritical = 25, runtime = 2, simulator = 4
    var cooldown = 30
    var valid: Bool {
        swap < swapCritical && files < filesCritical && disk > diskCritical &&
        [swap, swapCritical, files, filesCritical, disk, diskCritical, runtime, simulator, cooldown]
            .allSatisfy { (1...9999).contains($0) }
    }

    static func load() -> Limits {
        guard let data = UserDefaults.standard.data(forKey: "limits"),
              let saved = try? JSONDecoder().decode(Limits.self, from: data), saved.valid else { return Limits() }
        return saved
    }
}

struct Issue {
    let key: String
    let level: Severity
    let message: String
    init(_ key: String, _ level: Severity, _ message: String) {
        self.key = key; self.level = level; self.message = message
    }

    static func evaluate(_ s: Sample, groups: [Rollup], limits l: Limits) -> [Issue] {
        var issues = [Issue]()
        if s.used > Int64(l.swap)*GiB {
            issues.append(Issue("swap", s.used > Int64(l.swapCritical)*GiB ? .critical : .warning,
                                "\(gb(s.used)) swap used"))
        }
        if s.files > l.files {
            issues.append(Issue("files", s.files > l.filesCritical ? .critical : .warning,
                                "\(s.files) swapfiles"))
        }
        if s.diskFree >= 0 && s.diskFree < Int64(l.disk)*GiB {
            issues.append(Issue("disk", s.diskFree < Int64(l.diskCritical)*GiB ? .critical : .warning,
                                "\(gb(s.diskFree)) disk free"))
        }
        if s.pressure == .critical || s.pressure == .warn {
            issues.append(Issue("pressure", s.pressure == .critical ? .critical : .warning,
                                "Memory pressure \(s.pressure.rawValue)"))
        }
        if s.used < 0 || s.files < 0 || s.diskFree < 0 || s.compressed < 0 || s.pressure == .unknown {
            issues.append(Issue("read", .warning, "Some system readings unavailable"))
        }
        for group in groups {
            switch group.family {
            case .bun, .node:
                for row in group.members where max(row.usage.size, row.usage.rss) > Int64(l.runtime)*GiB {
                    issues.append(Issue("runtime-\(row.pid)-\(row.id.started)", .warning,
                                        "\(row.name) #\(row.pid) uses \(gb(max(row.usage.size, row.usage.rss)))"))
                }
            case .simulator:
                let state = s.simulator
                if let growth = state?.suspect {
                    let id = growth.id
                    issues.append(Issue("sim-growth-\(id.pid)-\(id.started)", .warning,
                                        "Idle growth · \(growth.name) #\(id.pid) +\(growth.bytes / MiB) MB footprint"))
                }
                let size = state?.eligible ?? group.measuredSize
                if size > Int64(l.simulator)*GiB {
                    let estimated = state?.eligibleEstimated ?? (group.footprint == nil)
                    let basis = estimated ? "estimate (RSS fallback)" : "footprint"
                    let context = (state?.excluded ?? 0) > 0 ? "outside tests and startup" : state?.activity
                    let suffix = context.map { " · " + $0 } ?? ""
                    issues.append(Issue("sim", .warning, "CoreSimulator \(gb(size)) \(basis)" + suffix))
                }
            default: break
            }
        }
        return issues
    }
}

struct Debounce {
    private var sent = [String: (time: Int64, level: Severity)]()
    mutating func due(_ issues: [Issue], at time: Int64, minutes: Int) -> [Issue] {
        let cutoff = time - Int64(minutes * 60)
        sent = sent.filter { $0.value.time > cutoff && $0.value.time <= time }
        return issues.filter { issue in
            if let last = sent[issue.key], issue.level <= last.level { return false }
            sent[issue.key] = (time, issue.level)
            return true
        }
    }
}

func gb(_ bytes: Int64) -> String {
    bytes < 0 ? "—" : String(format: "%.1f GB", Double(bytes)/Double(GiB))
}

// Directory polling also handles reports written by the system while the app
// was down. Remember a successful scan per directory, including across boots.
final class Reports {
    private let folders: [URL]
    private let defaults: UserDefaults
    private var seen = [URL: Set<String>]()
    private var recent = [String: [Int64]]()
    private var pending = [URL: Int]()
    private(set) var unavailable = [String]()

    init(folders: [URL] = [URL(fileURLWithPath: "/Library/Logs/DiagnosticReports"),
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")],
         defaults: UserDefaults = .standard) {
        self.folders = folders; self.defaults = defaults
    }

    static func issue(filename: String, text: String) -> Issue? {
        let lower = filename.lowercased()
        if lower.hasPrefix("jetsamevent"), lower.hasSuffix(".ips") {
            let name = capture(#""largestProcess"\s*:\s*"([^"]+)""#, in: text)
            return Issue("jetsam", .critical, name.map { "Jetsam · largest process \($0)" } ?? "Jetsam · \(filename)")
        }
        if lower.hasPrefix("panic"), lower.hasSuffix(".panic") {
            let name = capture(#"(?i)(?:process corresponding to current thread:|panicked task:.*?pid \d+:|no successful checkins from)\s*([\w.-]+)"#, in: text)
            return Issue("panic", .critical, "Kernel panic · " + (name ?? filename))
        }
        return nil
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range].prefix(100))
    }

    func scan(at time: Int64) -> [Issue] {
        var issues = [Issue]()
        unavailable.removeAll()
        for folder in folders {
            let key = "reports-" + folder.path
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
                unavailable.append(folder.path); continue
            }
            let files = Set(entries.filter {
                let f = $0.lowercased()
                return (f.hasSuffix(".ips") && ["jetsamevent","node-","bun-"].contains(where: f.hasPrefix)) ||
                    (f.hasPrefix("panic") && f.hasSuffix(".panic"))
            })
            let last = Int64(defaults.double(forKey: key))
            let new = files.subtracting(seen[folder] ?? [])
            var recorded = files
            for name in new.sorted() {
                let url = folder.appendingPathComponent(name)
                if seen[folder] == nil {
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    guard last > 0, (modified?.timeIntervalSince1970 ?? 0) > Double(last) else { continue }
                }
                let runtime = name.lowercased().split(separator: "-").first.map(String.init) ?? ""
                if runtime == "bun" || runtime == "node" {
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    let when = modified.map { Int64($0.timeIntervalSince1970) } ?? time
                    recent[runtime, default: []].append(when)
                    recent[runtime] = recent[runtime]?.filter { $0 >= time-900 }
                    if (recent[runtime]?.count ?? 0) >= 2 {
                        issues.append(Issue("crash-"+runtime, .warning, "\(runtime) crashed repeatedly within 15 min"))
                    }
                    continue
                }
                var text = ""
                if let file = try? FileHandle(forReadingFrom: url) {
                    defer { try? file.close() }
                    if let data = try? file.read(upToCount: 262144) { text = String(decoding: data, as: UTF8.self) }
                }
                if text.isEmpty && pending[url, default: 0] < 1 {
                    pending[url] = 1; recorded.remove(name); continue
                }
                pending[url] = nil
                if let issue = Self.issue(filename: name, text: text) { issues.append(issue) }
            }
            seen[folder] = recorded
            defaults.set(Double(time), forKey: key)
        }
        return issues
    }
}
