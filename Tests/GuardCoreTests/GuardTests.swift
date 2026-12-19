import XCTest
import Probe
@testable import SwapGuard

final class GuardTests: XCTestCase {
    private func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testSwapUsage() throws {
        let s = try XCTUnwrap(TextMetrics.swap("vm.swapusage: total = 4096.00M  used = 2047.50M  free = 2048.50M  (encrypted)"))
        XCTAssertEqual(s.total, 4 * GiB)
        XCTAssertEqual(s.used, 2047 * MiB + MiB/2)
        XCTAssertEqual(s.free, 2048 * MiB + MiB/2)
        XCTAssertEqual(TextMetrics.swap("total=1G used=0K free=1024M")?.free, GiB)
        XCTAssertNil(TextMetrics.swap("total=0M used=0M"))
        XCTAssertNil(TextMetrics.swap("total=1G used=nanG free=0K"))
    }

    func testVMPageSizeAndCompressor() throws {
        for size in [4096,16384] {
            let parsed = try XCTUnwrap(TextMetrics.vm("""
            Mach Virtual Memory Statistics: (page size of \(size) bytes)
            Pages free:                 100.
            Pages active:               200.
            Pages wired down:           300.
            Pages purgeable:            400.
            Pages stored in compressor: 1500.
            Pages occupied by compressor: 750.
            """))
            XCTAssertEqual(parsed["Pages occupied by compressor"], 750 * Int64(size))
            XCTAssertEqual(parsed["Pages stored in compressor"], 1500 * Int64(size))
            XCTAssertEqual(parsed["Pages free"], 100 * Int64(size))
            XCTAssertEqual(parsed.count, 6)
        }
        XCTAssertNil(TextMetrics.vm("Pages free: 345."))
    }

    func testPhysicalGrowthAndMissingReadings() throws {
        let old = Usage(rss: 500*MiB, footprint: GiB)
        let now = Usage(rss: 100*MiB, footprint: GiB + 600*MiB)
        for h in [1, 6, 24] {
            let rate = try XCTUnwrap(Growth.measure(current: now, previous: old, elapsed: Int64(h*3600), hours: h))
            XCTAssertEqual(rate.perHour, 600/Double(h), accuracy: 0.0001)
            XCTAssertEqual(rate.rssDelta, -400*MiB)
        }
        let rss = Usage(rss: 100*MiB, footprint: nil)
        XCTAssertEqual(Growth.measure(current: rss, previous: old, elapsed: 3600, hours: 1)?.perHour, -400)
        XCTAssertNil(Growth.measure(current: now, previous: old, elapsed: 100, hours: 1))
        XCTAssertNil(Growth.measure(current: now, previous: old, elapsed: 0, hours: 1))
    }

    private func row(_ mb: Int64, start: UInt64 = 10) -> TaskRow {
        TaskRow(id: Identity(pid: 17, started: start), uid: 1, name: "bun", parent: 1,
                usage: Usage(rss: mb*MiB, footprint: nil), family: .bun)
    }

    func testRestartPruningIdentityAndExport() throws {
        let dir = try temporary()
        let t: Int64 = 2000000
        var db: History? = try History(directory: dir)
        for offset: Int64 in [700000, 500000, 86400, 21600, 3600, 0] {
            try db?.record(Sample(time: t-offset, raw: SGSystem()), rows: [row(100)])
        }
        db = nil
        let reopened = try History(directory: dir)
        var tasks = [row(700), row(1000, start: 11)]
        try reopened.rates(&tasks, at: t)
        XCTAssertEqual(tasks[0].growth[6]?.perHour, 100)
        XCTAssertEqual(tasks[0].growth[24]?.perHour, 25)
        XCTAssertTrue(tasks[1].growth.isEmpty)
        XCTAssertEqual(try reopened.points(at: t, days: 9).count, 5)
        let export = try reopened.export(at: t, rows: tasks, to: dir)
        let lines = try String(contentsOf: export.appendingPathComponent("metrics.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 4)
        for line in lines { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(line.utf8))) }
        let top = try Data(contentsOf: export.appendingPathComponent("processes.json"))
        XCTAssertEqual(try JSONDecoder().decode([TaskRow].self, from: top).count, 2)
    }

    func testThresholdsAndEscalation() {
        var s = Sample(time: 1, raw: SGSystem())
        s.pressure = .normal; s.used = 8*GiB; s.files = 15; s.diskFree = 50*GiB
        let groups = [Rollup(family: .bun, members: [row(2048)])]
        XCTAssertTrue(Issue.evaluate(s, groups: groups, limits: Limits()).isEmpty)
        s.used += 1; s.files += 1; s.diskFree -= 1
        let warnings = Issue.evaluate(s, groups: [Rollup(family: .bun, members: [row(2049)])], limits: Limits())
        XCTAssertEqual(warnings.count, 4)
        XCTAssertTrue(warnings.allSatisfy { $0.level == .warning })
        var debounce = Debounce()
        XCTAssertEqual(debounce.due(warnings, at: 1, minutes: 30).count, 4)
        XCTAssertTrue(debounce.due(warnings, at: 2, minutes: 30).isEmpty)
        s.used = 20*GiB+1; s.files = 41; s.diskFree = 25*GiB-1; s.pressure = .critical
        let critical = Issue.evaluate(s, groups: [], limits: Limits())
        XCTAssertEqual(debounce.due(critical, at: 3, minutes: 30).count, 4)
        XCTAssertTrue(critical.allSatisfy { $0.level == .critical })
        XCTAssertEqual(debounce.due(critical, at: 1803, minutes: 30).count, 4)
    }

    func testReports() throws {
        let dir = try temporary()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reports = Reports(folders: [dir], defaults: defaults)
        let now = Int64(Date().timeIntervalSince1970)
        func add(_ name: String, _ body: String = "crash") throws {
            try Data(body.utf8).write(to: dir.appendingPathComponent(name))
        }
        try add("JetsamEvent-old.ips")
        XCTAssertTrue(reports.scan(at: now).isEmpty)
        try add("node-1.ips")
        XCTAssertTrue(reports.scan(at: now).isEmpty)
        try add("node-2.ips")
        try add("JetsamEvent-1.ips", #"{ "largestProcess": "bun" }"#)
        try add("panic-1.panic", "no successful checkins from watchdogd")
        let events = reports.scan(at: now)
        XCTAssertEqual(events.count, 3)
        XCTAssertTrue(events.contains { $0.level == .critical && $0.message.contains("bun") })
        XCTAssertTrue(events.contains { $0.message.contains("watchdogd") })
        XCTAssertTrue(reports.scan(at: now).isEmpty)
    }

    func testArgumentsExcludeEnvironment() {
        let data: [UInt8] = [3,0,0,0] + Array("/bin/node\0\0node\0file name\0\0SECRET=x\0".utf8)
        XCTAssertEqual(Processes.arguments(data), ["node","file name",""])
        XCTAssertNil(Processes.arguments([0,0,0]))
    }

    func testFamiliesAndSnapshots() {
        XCTAssertEqual(Family.classify(name: "SpringBoard", path: "/Library/Developer/CoreSimulator/Devices/x"), .simulator)
        XCTAssertEqual(Family.classify(name: "node", path: "/node"), .node)
        XCTAssertEqual(Family.classify(name: "Codex Helper", path: "/Applications/ChatGPT.app/x"), .codex)
        XCTAssertNil(Family.classify(name: "bundle", path: "/bin/bundle"))
        XCTAssertEqual(TextMetrics.snapshots("Snapshots for disk /:\ncom.apple.TimeMachine.2026.local\ncom.apple.os.update-x"), 1)
    }
}

extension GuardTests {
    func testRuntimeAndSimulatorUseBothMemoryReadings() {
        var s = Sample(time: 1, raw: SGSystem())
        s.pressure = .normal; s.diskFree = 65 * GiB
        let node = TaskRow(id: Identity(pid: 123, started: 10), uid: 1, name: "node", parent: 1,
                           usage: Usage(rss: 100*MiB, footprint: 3*GiB), family: .node)
        let groups = [Rollup(family: .node, members: [node]), Rollup(family: .simulator, members: [row(2200), row(2100)])]
        let alerts = Issue.evaluate(s, groups: groups, limits: Limits())
        XCTAssertEqual(alerts.count, 2)
        XCTAssertTrue(alerts[0].message.contains("123"))
        XCTAssertEqual(alerts[1].key, "sim")
    }

    func testRefusesSelfAndLaunchd() {
        for pid in [getpid(), 1, 0, -1] {
            let task = TaskRow(id: Identity(pid: pid, started: 100), uid: getuid(), name: "test", parent: 1,
                               usage: Usage(rss: 1, footprint: nil), family: nil)
            XCTAssertFalse(Processes.eligible(task))
        }
    }

    func testReportCreatedWhileOffline() throws {
        let dir = try temporary()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Int64(Date().timeIntervalSince1970)
        let previous = Reports(folders: [dir], defaults: defaults)
        XCTAssertTrue(previous.scan(at: now-100).isEmpty)
        try Data("Panicked task: pid 987: watchdogd".utf8).write(to: dir.appendingPathComponent("panic-new.panic"))
        let reopened = Reports(folders: [dir], defaults: defaults)
        XCTAssertTrue(reopened.scan(at: now).first?.message.contains("watchdogd") == true)
    }
}

extension GuardTests {
    func testDraftNavigationAndBounds() {
        let draft = SettingsDraft(Limits())
        XCTAssertEqual(Set(SettingsDraft.fields).count, 9)
        draft.advance(backwards: true)
        XCTAssertEqual(draft.editing, \.cooldown)
        draft.advance(backwards: false)
        XCTAssertEqual(draft.editing, \.swap)
        draft.type("3")
        draft.type("5")
        draft.type("x")
        XCTAssertEqual(draft.values.swap, 35)
        XCTAssertFalse(draft.values.valid)
        draft.backspace()
        XCTAssertEqual(draft.values.swap, 3)
        draft.step(\.swap, by: -5)
        XCTAssertEqual(draft.values.swap, 1)
        draft.step(\.cooldown, by: 10000)
        XCTAssertEqual(draft.values.cooldown, 9999)
        XCTAssertTrue(draft.values.valid)
    }

    func testDraftPersistsOnlyValidExplicitSaves() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let draft = SettingsDraft(Limits())
        draft.step(\.diskCritical, by: 30)
        XCTAssertThrowsError(try draft.save(to: defaults))
        XCTAssertNil(defaults.data(forKey: "limits"))
        draft.step(\.diskCritical, by: -20)
        XCTAssertNil(defaults.data(forKey: "limits"))
        try draft.save(to: defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "limits"))
        let saved = try JSONDecoder().decode(Limits.self, from: data)
        XCTAssertEqual(saved.diskCritical, 35)
        XCTAssertEqual(saved, draft.values)
        draft.step(\.diskCritical, by: 1)
        XCTAssertEqual(defaults.data(forKey: "limits"), data)
    }

    func testHistoryKeepsExtremaAndIgnoresUnknownDisk() throws {
        let history = try History(directory: temporary())
        let times: [Int64] = [3000, 3020, 3040, 3060, 3300]
        for (i,t) in times.enumerated() {
            var s = Sample(time: t, raw: SGSystem())
            s.diskFree = [-1, 40, 55, -1, -1][i]
            s.used = [10, 20, 15, 12, 11][i]
            s.compressed = [12, 10, 11, 10, 9][i]
            try history.record(s, rows: [])
        }
        let points = try history.points(at: 3300, days: 1)
        XCTAssertEqual(points.map(\.time), [3060, 3300])
        XCTAssertEqual(points.map(\.disk), [40, -1])
        XCTAssertEqual(points.map(\.swap), [20, 11])
        XCTAssertEqual(points.map(\.compressed), [12, 9])
    }
}
