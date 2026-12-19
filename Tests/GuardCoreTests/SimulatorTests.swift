import XCTest
import Probe
@testable import SwapGuard

final class SimulatorTests: XCTestCase {
    private let now: Int64 = 10_000

    private func process(_ pid: Int32, _ name: String, parent: Int32 = 1,
                         rss: Int64 = 0, footprint: Int64? = 0, start: UInt64 = 1,
                         app: Bool = false) -> TaskRow {
        TaskRow(id: Identity(pid: pid, started: start), uid: 1, name: name, parent: parent,
                usage: Usage(rss: rss, footprint: footprint), family: .simulator, simulatorApp: app)
    }

    private func alerts(_ members: [TaskRow], _ tracker: SimulatorTracker,
                        pressure: Pressure = .normal) -> [Issue] {
        var s = Sample(time: now, raw: SGSystem())
        s.pressure = pressure
        s.diskFree = 100 * GiB
        s.simulator = tracker.status
        return Issue.evaluate(s, groups: [Rollup(family: .simulator, members: members)], limits: Limits())
    }

    func testSimulatorUsesFootprintAndOnlyFallsBackForMissingMembers() {
        var tracker = SimulatorTracker()
        let shared = process(10, "SpringBoard", rss: 22 * GiB, footprint: 3 * GiB)
        var members = [shared, process(11, "Helper", rss: GiB, footprint: nil)]
        tracker.observe(members, at: now)
        XCTAssertEqual(tracker.status.rss, 23 * GiB)
        XCTAssertEqual(tracker.status.measured, 4 * GiB)
        XCTAssertTrue(tracker.status.estimated)
        XCTAssertTrue(alerts(members, tracker).isEmpty)
        members.append(process(12, "SimMetalHost", footprint: 1))
        tracker.observe(members, at: now+20)
        XCTAssertTrue(alerts(members, tracker).first?.message.contains("RSS fallback") == true)
        members = [process(13, "SimMetalHost", rss: MiB, footprint: 5 * GiB)]
        tracker.observe(members, at: now+40)
        XCTAssertFalse(tracker.status.estimated)
        XCTAssertEqual(alerts(members, tracker).first?.key, "sim")
    }

    func testRunningTestsOnlyExcludeTheirOwnDevice() {
        var tracker = SimulatorTracker()
        let root = process(10, "launchd_sim")
        let runner = process(11, "DemoUITests-Runner", parent: 10, app: true)
        let phone = [root, runner, process(12, "SpringBoard", parent: 10, rss: 22 * GiB, footprint: 11 * GiB)]
        tracker.observe(phone, at: now)
        XCTAssertEqual(tracker.status.activity, "UI tests active")
        XCTAssertEqual(tracker.status.measured, 11 * GiB)
        XCTAssertEqual(tracker.status.eligible, 0)
        XCTAssertTrue(alerts(phone, tracker).isEmpty)
        XCTAssertEqual(alerts(phone, tracker, pressure: .critical).map(\.level), [.critical])
        let mixed = phone + [process(20, "launchd_sim"),
                             process(21, "SpringBoard", parent: 20, footprint: 5 * GiB),
                             process(22, "SimMetalHost", footprint: GiB)]
        tracker.observe(mixed, at: now+20)
        XCTAssertEqual(tracker.status.eligible, 6 * GiB)
        XCTAssertEqual(alerts(mixed, tracker).first?.key, "sim")
        XCTAssertTrue(alerts(mixed, tracker).first?.message.contains("6.0 GB") == true)
    }

    func testBootAndTestGraceExpireAndOrdinaryAppsKeepSizeAlerts() {
        var tracker = SimulatorTracker()
        let start = UInt64(now) * 1_000_000
        let device = [process(10, "launchd_sim", start: start),
                      process(11, "SpringBoard", parent: 10, footprint: 6 * GiB, start: start+1)]
        tracker.observe(device, at: now+10)
        XCTAssertEqual(tracker.status.activity, "Settling")
        XCTAssertTrue(alerts(device, tracker).isEmpty)
        tracker.observe(device, at: now+120)
        XCTAssertEqual(tracker.status.activity, "Idle")
        XCTAssertEqual(alerts(device, tracker).first?.key, "sim")
        let app = process(12, "Example", parent: 10, start: start+2, app: true)
        tracker.observe(device + [app], at: now+140)
        XCTAssertEqual(tracker.status.activity, "App running")
        XCTAssertEqual(alerts(device + [app], tracker).count, 1)
        let runner = process(13, "UITests-Runner", parent: 10, start: start+3, app: true)
        tracker.observe(device + [runner], at: now+160)
        for offset: Int64 in [180,240,279] {
            tracker.observe(device, at: now+offset)
            XCTAssertEqual(tracker.status.activity, "Settling")
            XCTAssertTrue(alerts(device, tracker).isEmpty)
        }
        tracker.observe(device, at: now+280)
        XCTAssertEqual(tracker.status.activity, "Idle")
        XCTAssertEqual(alerts(device, tracker).count, 1)
    }

    func testIdleGrowthNeedsContinuousSameProcessAndPhysicalFootprint() {
        let root = process(10, "launchd_sim")
        for scenario in ["growth","flat","burst","reuse","gap","missing","test","exit","app"] {
            var tracker = SimulatorTracker()
            var members = [TaskRow]()
            for tick in 0...45 {
                if scenario == "gap" && (16...21).contains(tick) { continue }
                let base = Int64(500 + tick*8) * MiB
                let fp = scenario == "flat" ? MiB : scenario == "burst" && tick >= 15 ? GiB : base
                let row = process(11, "Widget", parent: 10, rss: base*3,
                                  footprint: scenario == "missing" && tick == 22 ? nil : fp,
                                  start: scenario == "reuse" && tick >= 25 ? 9 : 2)
                members = [root, row]
                if scenario == "exit" && tick == 21 { members = [root] }
                if scenario == "test" && tick == 22 {
                    members.append(process(12, "UITests-Runner", parent: 10, app: true))
                }
                if scenario == "app" { members.append(process(13, "Example", parent: 10, app: true)) }
                tracker.observe(members, at: now + Int64(tick*20))
                if tick < 45 { XCTAssertNil(tracker.status.suspect) }
            }
            if scenario == "growth" {
                XCTAssertEqual(tracker.status.activity, "Idle growth")
                XCTAssertEqual(tracker.status.suspect?.bytes, 360 * MiB)
                XCTAssertTrue(alerts(members, tracker).first?.message.contains("Widget #11") == true)
            } else {
                XCTAssertNil(tracker.status.suspect, scenario)
                XCTAssertTrue(alerts(members, tracker).isEmpty, scenario)
            }
        }
    }
}
