import AppKit
import UserNotifications
import Probe

private final class DashboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private var item: NSStatusItem!
    private var popover: DashboardPanel?
    private let model = DashboardModel()
    private let memoryCheck = CommandLine.arguments.contains("--memory-test")
    private var test: Bool { memoryCheck || CommandLine.arguments.contains("--smoke-test") }
    private var testingStarted = false
    private var testDirectory: URL?
    private var lastLevel: Severity?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = " …"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let base: URL
        if test {
            let root = ProcessInfo.processInfo.environment["SWAPGUARD_TEST_ROOT"]
                .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
            base = root.appendingPathComponent(UUID().uuidString)
            testDirectory = base
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        model.monitor = Monitor(directory: base.appendingPathComponent("SwapGuard"), reports: test ? Reports(folders: []) : Reports()) { [weak self] reading in
            self?.model.receive(reading)
        }
        model.updateStatus = { [weak self] in self?.update($0) }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        if !test {
            UNUserNotificationCenter.current().delegate = self
            model.checkNotifications()
        }
        model.monitor.start()
    }

    private func cleanUpTest() {
        if let testDirectory { try? FileManager.default.removeItem(at: testDirectory) }
    }

    func applicationWillTerminate(_ notification: Notification) { cleanUpTest() }

    @objc private func sleep() { model.monitor.display(asleep: true) }
    @objc private func wake() { model.monitor.display(asleep: false) }

    private func update(_ reading: Reading) {
        guard let button = item.button else { return }
        let status = reading.status
        let used = reading.sample.used
        button.title = used < 0 ? " —" : String(format: " %.1fG", Double(used)/Double(GiB))
        if status != lastLevel {
            let icon = NSImage(size: NSSize(width: 14, height: 16), flipped: false) { _ in
                status.color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 1, y: 2, width: 12, height: 12)).fill()
                if status != .good {
                    NSColor.black.withAlphaComponent(0.75).setFill()
                    NSRect(x: 6, y: 7, width: 2, height: 5).fill()
                    NSRect(x: 6, y: 4, width: 2, height: 2).fill()
                }
                return true
            }
            icon.isTemplate = false
            icon.accessibilityDescription = status.label
            button.image = icon
            button.imagePosition = .imageLeading
            lastLevel = status
        }
        button.toolTip = "SwapGuard · \(status.label)\n" + reading.issues.map(\.message).joined(separator: "\n")
        (popover?.contentView as? Dashboard)?.render()
        if test && !testingStarted {
            testingStarted = true
            if memoryCheck { memoryTest() } else { smokeTest() }
        }
    }

    @objc private func toggle() {
        if let popover { popover.close(); return }
        if !test { model.checkNotifications() }
        guard let button = item.button else { return }
        guard let anchor = button.window, let screen = anchor.screen ?? NSScreen.main else { return }
        let view = Dashboard(model: model)
        let panel = DashboardPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = view
        let rect = screen.visibleFrame
        let x = max(rect.minX+4, min(anchor.frame.midX-view.bounds.width/2, rect.maxX-view.bounds.width-4))
        panel.setFrameTopLeftPoint(NSPoint(x: x, y: min(rect.maxY, anchor.frame.minY)-4))
        popover = panel
        model.monitor.charts(visible: true, days: 1)
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        if !test { popover?.close() }
    }

    func windowWillClose(_ notification: Notification) {
        model.monitor.charts(visible: false, days: 1)
        popover?.delegate = nil
        popover = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { malloc_zone_pressure_relief(nil, 0) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // Exercise the same controls as a user, including the button highlight,
    // discard an edit and tear down the whole panel between groups of visits.
    private func memoryTest() {
        var steps = ["launch", "dashboard", "week", "simulator", "details", "search", "filter", "inspect", "growth", "home"]
        for _ in 0..<4 {
            steps += ["settings", "edit", "type", "cancel", "settings", "back", "settings", "close", "dashboard"]
        }
        steps += ["close", "settled"]
        let sequence = steps
        var openings = 0
        func advance(_ index: Int) {
            let step = sequence[index]
            let view = popover?.contentView as? Dashboard
            let passed: Bool
            switch step {
            case "launch": passed = model.reading?.rows.isEmpty == false
            case "dashboard":
                toggle()
                passed = popover?.isVisible == true
            case "close":
                popover?.close()
                passed = popover == nil
            case "settled": passed = popover == nil && openings == 12
            default:
                passed = view?.testInteraction(step) == true && popover?.isVisible == true
                if step == "settings" { openings += 1 }
            }
            guard passed else {
                print("FAIL: could not complete", step)
                cleanUpTest(); exit(2)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (step == "settled" ? 3 : 0.6)) {
                var info = SGProcess()
                let peak = sg_peak_footprint()
                guard sg_process(getpid(), &info), info.footprint > 0, peak > 0 else { self.cleanUpTest(); exit(2) }
                if step == "week", ProcessInfo.processInfo.environment["SWAPGUARD_TEST_ROOT"] != nil {
                    let buckets = self.model.reading?.points.count ?? 0
                    print("Weekly chart buckets", buckets)
                    guard self.model.reading?.days == 7, buckets >= 288 else { self.cleanUpTest(); exit(2) }
                }
                print(step, "bytes", info.footprint, "peak", peak, "visits", openings)
                fflush(stdout)
                guard info.footprint < 30_000_000, peak < 30_000_000 else {
                    self.cleanUpTest()
                    exit(1)
                }
                if index+1 < sequence.count {
                    advance(index+1)
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+1) { advance(0) }
    }

    private func smokeTest() {
        let stages = CommandLine.arguments.contains("--basic") ?
            ["idle", "dashboard", "home", "closed", "next-poll"] :
            ["idle", "dashboard", "details", "search", "inspect", "growth", "settings", "home", "closed", "next-poll"]
        for (index, stage) in stages.enumerated() {
            let delay = index == stages.count - 1 ? 22 : index * 2 + 1
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) {
                let view = self.popover?.contentView as? Dashboard
                var info = SGProcess()
                if sg_process(getpid(), &info) {
                    print(stage, "phys_footprint", info.footprint, "rss", info.resident, "peak", sg_peak_footprint(),
                          "open", self.popover?.isVisible == true)
                    fflush(stdout)
                }
                switch stage {
                case "idle": self.toggle()
                case "home": self.popover?.close()
                case "closed": break
                case "next-poll": NSApp.terminate(nil)
                default: view?.exercise(stages[index+1])
                }
            }
        }
    }
}
