import Foundation
import Probe

struct Identity: Hashable, Codable {
    let pid: Int32
    let started: UInt64
}

enum Family: String, CaseIterable, Codable {
    case bun, node, simulator = "CoreSimulator", codex = "Codex", claude = "Claude"
    case chat = "ChatGPT", drive = "Google Drive"

    static func classify(name: String, path: String) -> Family? {
        let n = name.lowercased()
        if n == "bun" || n == "bunx" { return .bun }
        if n == "node" || n == "nodejs" { return .node }
        if n.contains("coresimulator") || n == "simulator" || n == "launchd_sim" ||
            n == "simdiskimaged" || n == "simulatortrampoline" || path.contains("/CoreSimulator") ||
            path.contains(".simruntime/") || path.contains("/Simulator.app/") { return .simulator }
        if n.hasPrefix("codex") || path.contains("/Codex.app/") { return .codex }
        if n.hasPrefix("claude") || path.contains("/Claude.app/") { return .claude }
        if n.hasPrefix("chatgpt") || path.contains("/ChatGPT.app/") { return .chat }
        if n.hasPrefix("google drive") || path.contains("/Google Drive.app/") { return .drive }
        return nil
    }
}

struct Usage: Codable, Equatable {
    let rss: Int64
    let footprint: Int64?
    var size: Int64 { footprint ?? rss }
}

struct Growth: Codable {
    let delta: Int64
    let perHour: Double
    let rssDelta: Int64
    let physical: Bool

    static func measure(current: Usage, previous: Usage, elapsed: Int64, hours: Int) -> Growth? {
        guard elapsed > 0, abs(elapsed - Int64(hours) * 3600) <= 310 else { return nil }
        let physical = current.footprint != nil && previous.footprint != nil
        let rssDelta = current.rss - previous.rss
        let delta = physical ? current.size - previous.size : rssDelta
        return Growth(delta: delta, perHour: Double(delta) / Double(MiB) * 3600 / Double(elapsed),
                      rssDelta: rssDelta, physical: physical)
    }
}

struct TaskRow: Identifiable, Codable {
    let id: Identity
    let uid: UInt32
    let name: String
    let parent: Int32
    var parentName = "?"
    let usage: Usage
    let family: Family?
    var simulatorApp = false
    var growth = [Int: Growth]()
    var pid: Int32 { id.pid }
}

struct Rollup {
    let family: Family
    let members: [TaskRow]
    var measuredSize: Int64 { members.reduce(0) { $0 + $1.usage.size } }
    var largest: TaskRow? { members.max { $0.usage.rss < $1.usage.rss } }
    var rss: Int64 { members.reduce(0) { $0 + $1.usage.rss } }
    var footprint: Int64? {
        guard members.allSatisfy({ $0.usage.footprint != nil }) else { return nil }
        return members.reduce(0) { $0 + $1.usage.size }
    }
}

enum Processes {
    static func scan() -> [TaskRow] {
        var ids = [Int32](repeating: 0, count: max(1024, Int(sg_pids(nil, 0)) + 256))
        var count = Int(sg_pids(&ids, Int32(ids.count)))
        if count == ids.count {
            ids += Array(repeating: 0, count: ids.count)
            count = Int(sg_pids(&ids, Int32(ids.count)))
        }
        var rows = [TaskRow]()
        var names: [Int32: String] = [1: "launchd"]
        var path = [CChar](repeating: 0, count: 4096)
        for pid in ids.prefix(max(0, count)) where pid > 0 {
            var info = SGProcess()
            guard sg_process(pid, &info) else { continue }
            let executable = sg_path(pid, &path, Int32(path.count)) > 0 ? String(cString: path) : ""
            let name = executable.split(separator: "/").last.map(String.init) ??
                withUnsafePointer(to: &info.name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            names[pid] = name
            let usage = Usage(rss: Int64(clamping: info.resident),
                              footprint: info.footprint == UInt64.max ? nil : Int64(clamping: info.footprint))
            let family = Family.classify(name: name, path: executable)
            rows.append(TaskRow(id: Identity(pid: pid, started: info.started), uid: info.uid, name: name,
                                parent: info.parent, usage: usage, family: family,
                                simulatorApp: family == .simulator && executable.contains("/Containers/Bundle/Application/")))
        }
        for i in rows.indices { rows[i].parentName = names[rows[i].parent] ?? "?" }
        return rows.sorted { $0.usage.size > $1.usage.size }
    }

    // Read argv only on inspection. Never include environment strings or save argv to disk.
    static func arguments(_ data: [UInt8]) -> [String]? {
        guard data.count > 4 else { return nil }
        let argc = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, let end = data[4...].firstIndex(of: 0) else { return nil }
        var index = end
        while index < data.count, data[index] == 0 { index += 1 }
        var result = [String]()
        for _ in 0..<argc {
            guard index < data.count, let next = data[index...].firstIndex(of: 0) else { return nil }
            result.append(String(decoding: data[index..<next], as: UTF8.self))
            index = next + 1
        }
        return result
    }

    static func command(_ row: TaskRow) -> String? {
        // Leave unused pages untouched, including on hosts with a large ARG_MAX.
        let data = [UInt8](unsafeUninitializedCapacity: max(1 << 20, Int(sysconf(_SC_ARG_MAX)))) { bytes, count in
            count = Int(sg_args(row.pid, bytes.baseAddress, Int32(bytes.count)))
        }
        var now = SGProcess()
        guard !data.isEmpty, sg_process(row.pid, &now), now.started == row.id.started else { return nil }
        return arguments(data)?.map {
            $0.isEmpty || $0.contains(where: { !$0.isLetter && !$0.isNumber && !"-_./:=,@%+".contains($0) }) ?
                "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" : $0
        }.joined(separator: " ")
    }

    static func eligible(_ row: TaskRow) -> Bool {
        row.pid > 1 && row.pid != getpid() && row.uid == getuid() && row.id.started > 0
    }

    static func terminate(_ row: TaskRow, confirmedCommand: String) throws {
        var info = SGProcess()
        guard eligible(row), command(row) == confirmedCommand,
              sg_process(row.pid, &info), info.started == row.id.started, info.uid == getuid()
        else { throw Failure("The process exited, changed or is protected. Refresh before trying again.") }
        guard kill(row.pid, SIGTERM) == 0 else { throw Failure(String(cString: strerror(errno))) }
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
