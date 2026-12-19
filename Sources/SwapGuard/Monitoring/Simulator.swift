import Foundation

struct SimulatorStatus: Codable {
    struct Growth: Codable {
        let id: Identity
        let name: String
        let bytes: Int64
    }

    var activity = "Idle"
    var rss: Int64 = 0
    var measured: Int64 = 0
    var estimated = false
    var excluded: Int64 = 0
    var eligibleEstimated = false
    var suspect: Growth?
    var eligible: Int64 { measured - excluded }
}

// All state belongs to the monitor queue. No simctl calls or process arguments.
struct SimulatorTracker {
    private struct Trend {
        var checkpoint: Int64
        var values: [Int64]
        var growth: Int64?

        mutating func observe(_ bytes: Int64, at time: Int64) {
            guard time - checkpoint >= 300 else {
                if bytes < values.last! { growth = nil }
                return
            }
            checkpoint = time
            if values.count == 4 { values.removeFirst() }
            values.append(bytes)
            growth = nil
            if values.count == 4, zip(values, values.dropFirst()).allSatisfy({ $0 < $1 }),
               bytes - values[0] >= 256 * MiB {
                growth = bytes - values[0]
            }
        }
    }

    private var trends = [Identity: Trend]()
    private var lastTest = [Identity: Int64]()
    private var previous: Int64?
    private(set) var status = SimulatorStatus()

    mutating func observe(_ members: [TaskRow], at time: Int64) {
        if let previous, time < previous || time - previous > 90 {
            trends.removeAll()
            lastTest.removeAll()
        }
        previous = time
        var snapshot = SimulatorStatus()
        let byPID = Dictionary(members.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        // Walk only simulator ancestors. An unrelated xcodebuild or test on
        // another simulated device must not mask this device's usage.
        func session(_ row: TaskRow) -> Identity? {
            var current = row
            for _ in 0..<16 {
                if current.name == "launchd_sim" { return current.id }
                guard let parent = byPID[current.parent], parent.id.started <= current.id.started else { break }
                current = parent
            }
            return nil
        }
        let roots = members.filter { $0.name == "launchd_sim" }
        let runners = members.filter { $0.simulatorApp && $0.name.hasSuffix("-Runner") }
        let testing = Set(runners.compactMap(session))
        let apps = Set(members.filter(\.simulatorApp).compactMap(session))
        for id in testing { lastTest[id] = time }
        lastTest = lastTest.filter { id, t in byPID[id.pid]?.id == id && time - t < 120 }
        var settling = Set(lastTest.keys)
        for root in roots where time - Int64(root.id.started / 1_000_000) < 120 {
            settling.insert(root.id)
        }
        if !runners.isEmpty { snapshot.activity = "UI tests active" }
        else if !settling.isEmpty { snapshot.activity = "Settling" }
        else if !apps.isEmpty { snapshot.activity = "App running" }
        else if roots.isEmpty { snapshot.activity = "No device" }

        var idle = Set<Identity>()
        for row in members {
            let bytes = row.usage.size
            snapshot.rss += row.usage.rss
            snapshot.measured += bytes
            if row.usage.footprint == nil { snapshot.estimated = true }
            let root = session(row)
            if let root, settling.contains(root) {
                snapshot.excluded += bytes
                continue
            }
            if row.usage.footprint == nil { snapshot.eligibleEstimated = true }
            // Unattributed host services still count toward the size limit.
            // Don't call their growth idle while any device is busy.
            let busy = root.map { apps.contains($0) } ?? (!apps.isEmpty || !settling.isEmpty || !runners.isEmpty)
            guard !busy, !row.simulatorApp, row.usage.footprint != nil, row.id.started > 0 else { continue }
            idle.insert(row.id)
            if trends[row.id] == nil { trends[row.id] = Trend(checkpoint: time, values: [bytes]) }
            else { trends[row.id]?.observe(bytes, at: time) }
            if let growth = trends[row.id]?.growth, growth > (snapshot.suspect?.bytes ?? 0) {
                snapshot.suspect = .init(id: row.id, name: row.name, bytes: growth)
            }
        }
        trends = trends.filter { idle.contains($0.key) }
        if snapshot.suspect != nil && snapshot.activity == "Idle" { snapshot.activity = "Idle growth" }
        status = snapshot
    }
}
