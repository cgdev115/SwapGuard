import AppKit
import UserNotifications
import ServiceManagement

enum Shell {
    static func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure(output.isEmpty ? "Command failed (\(process.terminationStatus))" : String(output.prefix(500)))
        }
        return output
    }
}

struct Reading {
    let sample: Sample
    let groups: [Rollup]
    let rows: [TaskRow]
    let issues: [Issue]
    let points: [Point]
    let days: Int
    var status: Severity { issues.map(\.level).max() ?? .good }
}

enum Action {
    case shutdown, thin, export, terminate(TaskRow, String)
    var title: String {
        switch self {
        case .shutdown: return "Shut Down All Simulators"
        case .thin: return "Thin Local Snapshots"
        case .export: return "Export Diagnostics"
        case .terminate(let row, _): return "Terminate \(row.name) (PID \(row.pid))"
        }
    }
    var detail: String {
        switch self {
        case .shutdown: return "This will stop all running Simulator devices, including any active test sessions."
        case .thin: return "Request up to 50 GB of space by removing local Time Machine snapshots. These local restore points cannot be recovered."
        case .export: return ""
        case .terminate(_, let command): return "Sends SIGTERM. Unsaved work may be lost.\n\n" + command
        }
    }
}

final class Monitor {
    private let queue = DispatchQueue(label: "SwapGuard.monitor", qos: .utility)
    private let reports: Reports
    private var timer: DispatchSourceTimer?
    private var history: History?
    private var rows = [TaskRow]()
    private var simulator = SimulatorTracker()
    private var events = [(Int64, Issue)]()
    private var sleeping = false
    private var days = 1
    private var open = false
    private var snapshots: Int?
    private var lastSnapshot: Int64 = 0
    private var checkingSnapshots = false
    private let directory: URL
    private let publish: (Reading) -> Void

    init(directory: URL, reports: Reports = Reports(), publish: @escaping (Reading) -> Void) {
        self.directory = directory; self.reports = reports; self.publish = publish
    }

    func start() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: 20, leeway: .seconds(1))
        source.setEventHandler { [weak self] in self?.poll() }
        timer = source
        source.resume()
    }

    func display(asleep: Bool) {
        queue.async {
            self.sleeping = asleep
            if asleep { self.simulator = SimulatorTracker() }
            if !asleep { self.poll() }
        }
    }

    func charts(visible: Bool, days: Int) {
        queue.async {
            self.open = visible; self.days = days
            if visible { self.poll(refresh: true) }
        }
    }

    func refresh() { queue.async { self.poll() } }

    private func poll(refresh: Bool = false) {
        autoreleasepool {
            let now = Int64(Date().timeIntervalSince1970)
            if !checkingSnapshots && (now - lastSnapshot >= 900 || now < lastSnapshot) {
                checkingSnapshots = true; lastSnapshot = now
                DispatchQueue.global(qos: .background).async {
                    let count = try? TextMetrics.snapshots(Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"]))
                    self.queue.async {
                        self.snapshots = count; self.checkingSnapshots = false
                        if self.open { self.poll(refresh: true) }
                    }
                }
            }
            var s = Sample(time: now, snapshots: snapshots)
            let scan = !sleeping && (!refresh || rows.isEmpty)
            if scan { rows = Processes.scan() }
            let groups = Family.allCases.map { family in Rollup(family: family, members: rows.filter { $0.family == family }) }
            if !sleeping, let group = groups.first(where: { $0.family == .simulator }) {
                if scan { simulator.observe(group.members, at: now) }
                s.simulator = simulator.status
            }
            var issues = [Issue]()
            if rows.isEmpty && !sleeping { issues.append(Issue("tasks", .warning, "Process list unavailable")) }
            var points = [Point]()
            do {
                if history == nil { history = try History(directory: directory) }
                if scan { try history?.rates(&rows, at: now) }
                if !refresh { try history?.record(s, rows: sleeping ? [] : rows) }
                if open { points = try history?.points(at: now, days: days) ?? [] }
            } catch { issues.append(Issue("history", .warning, error.localizedDescription)) }
            events.removeAll { now - $0.0 > 900 }
            events += reports.scan(at: now).map { (now, $0) }
            issues += events.reversed().map(\.1)
            if !reports.unavailable.isEmpty {
                issues.append(Issue("reports", .warning, "Cannot watch " + reports.unavailable.joined(separator: ", ")))
            }
            issues += Issue.evaluate(s, groups: sleeping ? [] : groups, limits: .load())
            let result = Reading(sample: s, groups: groups, rows: rows, issues: issues.sorted { $0.level > $1.level },
                                 points: points, days: days)
            DispatchQueue.main.async { self.publish(result) }
        }
    }

    func perform(_ action: Action, completion: @escaping (String) -> Void) {
        let worker = DispatchQueue.global(qos: .userInitiated)
        let finish: (String) -> Void = { message in
            DispatchQueue.main.async { completion(message) }
            self.refresh()
        }
        switch action {
        case .export:
            queue.async {
                do {
                    guard let db = self.history else { throw Failure("History unavailable") }
                    let url = try db.export(at: Int64(Date().timeIntervalSince1970), rows: self.rows,
                                            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
                    finish("Saved \(url.lastPathComponent) on Desktop")
                } catch { finish(error.localizedDescription) }
            }
        default:
            worker.async {
                do {
                    switch action {
                    case .shutdown:
                        _ = try Shell.run("/usr/bin/xcrun", ["simctl","shutdown","all"])
                        finish("Simulator shutdown completed.")
                    case .thin:
                        let result = try Shell.run("/usr/bin/tmutil", ["thinlocalsnapshots","/","50000000000","4"])
                        self.queue.async { self.lastSnapshot = 0 }
                        finish(result.isEmpty ? "Thinning request completed." : result)
                    case .terminate(let row, let command):
                        try Processes.terminate(row, confirmedCommand: command)
                        finish("Sent SIGTERM to PID \(row.pid).")
                    case .export: break
                    }
                } catch { finish(error.localizedDescription) }
            }
        }
    }
}

final class DashboardModel: ObservableObject {
    @Published var reading: Reading?
    @Published var notices = false
    @Published var result: String? {
        didSet { if let reading { updateStatus?(reading) } }
    }
    @Published var busy = false
    @Published var login = SMAppService.mainApp.status
    var monitor: Monitor!
    var updateStatus: ((Reading) -> Void)?
    private var debounce = Debounce()

    func receive(_ reading: Reading) {
        self.reading = reading
        updateStatus?(reading)
        guard notices else { return }
        let due = debounce.due(reading.issues, at: reading.sample.time, minutes: Limits.load().cooldown)
        guard let first = due.first else { return }
        let content = UNMutableNotificationContent()
        content.title = "SwapGuard · " + first.level.label
        content.body = due.map(\.message).joined(separator: " · ")
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { DispatchQueue.main.async { self.result = error.localizedDescription } }
        }
    }

    func checkNotifications(request: Bool = false) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if request && settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { _, error in
                    if let error { DispatchQueue.main.async { self.result = error.localizedDescription } }
                    else { self.checkNotifications() }
                }
            } else {
                DispatchQueue.main.async {
                    self.notices = [.authorized, .provisional].contains(settings.authorizationStatus)
                    if request && !self.notices {
                        self.result = "Allow SwapGuard in System Settings › Notifications."
                    }
                    if self.notices, let reading = self.reading { self.receive(reading) }
                }
            }
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { result = error.localizedDescription }
        login = SMAppService.mainApp.status
        if login == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func perform(_ action: Action) {
        guard !busy else { return }
        busy = true
        monitor.perform(action) { self.busy = false; self.result = $0 }
    }
}
