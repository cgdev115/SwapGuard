import AppKit
import CoreVideo
import IOSurface

func sizeText(_ value: Int64?) -> String {
    guard let value, value >= 0 else { return "—" }
    return value >= GiB ? gb(value) : String(format: "%.0f MB", Double(value)/Double(MiB))
}

private func deltaText(_ value: Int64?) -> String {
    guard let value else { return "—" }
    return (value > 0 ? "+" : value < 0 ? "−" : "") + sizeText(abs(value))
}

private func uptime(_ s: Sample) -> String {
    guard s.boot > 0 else { return "—" }
    let minutes = (s.time - s.boot) / 60
    return minutes >= 1440 ? "\(minutes/1440)d \(minutes/60%24)h" : "\(minutes/60)h \(minutes%60)m"
}

private enum Page { case home, details, settings, process, confirm }
private enum ListMode: String, CaseIterable {
    case largest = "Top Memory Hogs", growing = "Fastest Growing", all = "All Processes"
}


extension Severity {
    var color: NSColor { [.systemGreen, .systemYellow, .systemRed][rawValue] }
}

private final class Hit: NSButton {
    var invoke: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }
    @objc func activate() { invoke?() }
}

// Render all charts and cells in one backing surface. Native controls provide
// keyboard focus, VoiceOver labels and hit testing.
final class Dashboard: NSView {
    override var isFlipped: Bool { true }
    private let model: DashboardModel
    private var page: Page = .home
    private var days = 1
    private var mode: ListMode = .largest
    private var hours = 6
    private var family: Family?
    private var selected: TaskRow?
    private var command: String?
    private var loading = false
    private var action: Action?
    private var offset = 0
    private var painted = [() -> Void]()
    private var hits = [Hit]()
    private var nextHit = 0
    private var filter = ""
    private var selectFilter = false
    private var lineOffset = 0
    private var pageSize = 7

    init(model: DashboardModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 544, height: 630))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        render()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // AppKit's accelerated backing store can create a large Metal context on
    // redraw. Rasterize this small, infrequently changing surface on the CPU.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // Bound each frame to one pixel per point even on HiDPI screens.
        // Multiple frames may briefly coexist while WindowServer presents them.
        let scale: CGFloat = 1
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
        guard let surface = IOSurface(properties: [.width: width, .height: height,
                .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]),
              surface.lock(options: [], seed: nil) == KERN_SUCCESS else { return }
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(data: surface.baseAddress, width: width,
                                      height: height, bitsPerComponent: 8,
                                      bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                          CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        context.translateBy(x: 0, y: bounds.height * scale)
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(bounds)
        NSGraphicsContext.restoreGraphicsState()
        layer?.contentsScale = scale
        layer?.contents = surface
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
        painted.forEach { $0() }
    }

    private func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat,
                       _ size: CGFloat = 12, _ weight: NSFont.Weight = .regular,
                       _ color: NSColor = .labelColor, right: Bool = false) {
        painted.append {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            style.alignment = right ? .right : .left
            (text as NSString).draw(in: NSRect(x: x, y: y, width: w, height: size+6), withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
                .foregroundColor: color, .paragraphStyle: style
            ])
        }
    }

    private func box(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat = 7) {
        painted.append {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
    }

    private func hit(_ rect: NSRect, _ name: String, _ handler: @escaping (Dashboard) -> Void) {
        if nextHit == hits.count {
            let button = Hit(frame: rect)
            button.isBordered = false; button.title = ""; button.target = button
            button.action = #selector(Hit.activate)
            button.bezelStyle = .regularSquare
            addSubview(button); hits.append(button)
        }
        let button = hits[nextHit]; nextHit += 1
        button.isHidden = false; button.frame = rect
        button.setAccessibilityLabel(name)
        button.toolTip = name
        button.invoke = { [weak self] in
            guard let self else { return }
            handler(self); self.render()
        }
    }

    private func button(_ text: String, x: CGFloat, y: CGFloat, w: CGFloat,
                        active: Bool = false, destructive: Bool = false,
                        onClick: @escaping (Dashboard) -> Void) {
        let rect = NSRect(x: x, y: y, width: w, height: 25)
        let tint: NSColor = destructive ? .systemRed : .controlAccentColor
        box(rect, active || destructive ? tint.withAlphaComponent(0.15) : NSColor.labelColor.withAlphaComponent(0.055))
        label(text, x+8, y+5, w-12, 12, .medium, active || destructive ? tint : .labelColor)
        hit(rect, text, onClick)
    }

    func testInteraction(_ step: String) -> Bool {
        func press(_ name: String) -> Bool {
            guard let hit = hits.first(where: { !$0.isHidden && $0.toolTip == name }) else { return false }
            hit.performClick(nil)
            return true
        }
        switch step {
        case "simulator":
            guard let hit = hits.first(where: { !$0.isHidden && $0.toolTip?.hasPrefix("CoreSimulator ·") == true }) else { return false }
            hit.performClick(nil)
            return mode == .all && family == .simulator
        case "settings": return press("Settings") && draft != nil && page == .settings
        case "filter":
            guard let window, press("Filter processes") else { return false }
            for character in "node" {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: String(character),
                    charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: 45) else { return false }
                window.sendEvent(event)
            }
            return filter == "node"
        case "week": return press("7d") && days == 7
        case "type":
            guard let draft, let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "4", charactersIgnoringModifiers: "4", isARepeat: false, keyCode: 21)
            else { return false }
            guard press("Edit Swap above (GB), warning, " + String(draft.values.swap)) else { return false }
            window.sendEvent(event)
            return draft.values.swap == 4
        case "edit":
            guard let draft else { return false }
            let before = draft.values.cooldown
            let verb = before == 9999 ? "Decrease" : "Increase"
            return press("\(verb) Repeat alert after (minutes), warning, \(before)") && draft.values.cooldown != before
        case "cancel": return press("Cancel") && draft == nil && page == .home
        case "back": return press("‹  Dashboard") && draft == nil && page == .home
        default:
            exercise(step)
            return page != .settings
        }
    }

    func exercise(_ stage: String) {
        switch stage {
        case "details": show(.details)
        case "settings": show(.settings)
        case "search": openFamily(.node)
        case "inspect":
            if let row = model.reading?.rows.first(where: { $0.pid == getpid() }) { inspect(row) }
        case "growth": show(.home); mode = .growing
        case "home": show(.home); mode = .largest
        default: break
        }
        render()
    }

    private func show(_ page: Page) {
        self.page = page; lineOffset = 0
        draft = page == .settings ? SettingsDraft() : nil
        if page == .settings || (page == .home && mode == .all) { window?.makeFirstResponder(self) }
    }

    private var draft: SettingsDraft?
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if page == .home, mode == .all, filterKey(event) { render(); return }
        guard let draft, page == .settings else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 53: show(.home)
        case 36, 76: saveSettings()
        case 48: draft.advance(backwards: event.modifierFlags.contains(.shift))
        case 51, 117: draft.backspace()
        case 125, 126:
            if let field = draft.editing { draft.step(field, by: event.keyCode == 126 ? 1 : -1) }
        default:
            if let digit = event.characters?.first, digit.isNumber { draft.type(digit) }
            else { super.keyDown(with: event); return }
        }
        render()
    }

    private func saveSettings() {
        guard let draft, draft.values.valid else { return }
        do {
            try draft.save()
            model.monitor.refresh()
            show(.home)
        } catch { model.result = error.localizedDescription }
    }

    private func settings(_ draft: SettingsDraft) {
        label("Settings", 16, 62, 250, 18, .semibold)
        label("Launch at Login", 16, 104, 240, 13, .medium)
        let enabled = model.login == .enabled
        button(enabled ? "On" : "Off", x: 404, y: 98, w: 124, active: enabled) {
            $0.model.setLogin(!enabled)
        }
        label("Notifications", 16, 140, 230, 13, .medium)
        if model.notices { label("Allowed", 404, 140, 124, 13, .medium, .systemGreen) }
        else { button("Enable Alerts", x: 404, y: 134, w: 124, active: true) { $0.model.checkNotifications(request: true) } }
        box(NSRect(x: 16, y: 173, width: 512, height: 1), .separatorColor, 0)
        label("Thresholds", 16, 188, 235, 14, .semibold)
        label("Warning", 289, 188, 105, 12, .medium, .secondaryLabelColor)
        label("Critical", 431, 188, 95, 12, .medium, .secondaryLabelColor)
        for (i, row) in SettingsDraft.rows.enumerated() {
            let y = CGFloat(214 + i * 36)
            label(row.title, 16, y+5, 243)
            number(row.warning, title: row.title + ", warning", x: 266, y: y, draft)
            if let field = row.critical { number(field, title: row.title + ", critical", x: 404, y: y, draft) }
        }
        label("Click a number to type, or use − and +. Tab moves between values.", 16, 438, 512, 12, .regular, .secondaryLabelColor)
        if draft.values.valid {
            label("Memory pressure follows macOS. Escalations bypass the repeat delay.", 16, 460, 512, 12, .regular, .secondaryLabelColor)
            button("Save Thresholds", x: 389, y: 510, w: 139, active: true) { $0.saveSettings() }
        } else {
            label("Critical limits must be more severe than warnings.", 16, 460, 512, 12, .medium, .systemOrange)
        }
        button("Restore Defaults", x: 16, y: 510, w: 138) { $0.draft = SettingsDraft(Limits()) }
        button("Cancel", x: 303, y: 510, w: 78) { $0.show(.home) }
    }

    private func number(_ field: SettingsDraft.Field, title: String, x: CGFloat, y: CGFloat, _ draft: SettingsDraft) {
        let value = String(draft.values[keyPath: field])
        let active = draft.editing == field
        let rect = NSRect(x: x, y: y, width: 124, height: 26)
        box(rect, active ? NSColor.controlAccentColor.withAlphaComponent(0.18) : NSColor.labelColor.withAlphaComponent(0.06))
        label("−", x+8, y+3, 18, 15, .medium)
        label(value, x+32, y+5, 56, 13, .medium, active ? .controlAccentColor : .labelColor, right: true)
        label("+", x+105, y+3, 18, 15, .medium)
        for delta in [-1, 0, 1] {
            let region = NSRect(x: x + (delta == 1 ? 96 : delta == 0 ? 28 : 0), y: y,
                                width: delta == 0 ? 68 : 28, height: 26)
            let verb = delta == 0 ? "Edit" : delta == 1 ? "Increase" : "Decrease"
            hit(region, "\(verb) \(title), \(value)") { view in
                view.window?.makeFirstResponder(view)
                if delta == 0 { view.draft?.select(field) }
                else { view.draft?.step(field, by: delta) }
            }
        }
    }

    func render() {
        guard let r = model.reading else { return }
        painted.removeAll(keepingCapacity: true)
        nextHit = 0
        if page == .home {
            label("SwapGuard", 16, 13, 116, 18, .bold)
            box(NSRect(x: 133, y: 20, width: 9, height: 9), r.status.color)
            label(r.status.label, 148, 16, 80, 13, .medium)
        } else {
            button("‹  Dashboard", x: 16, y: 12, w: 101) { $0.show(.home) }
        }
        if !model.notices && page != .settings {
            button("Enable Alerts", x: 244, y: 12, w: 102, active: true) { $0.model.checkNotifications(request: true) }
        }
        button("Refresh", x: 354, y: 12, w: 76) { $0.model.monitor.refresh() }
        button("Settings", x: 438, y: 12, w: 90) { $0.show(.settings) }
        box(NSRect(x: 16, y: 48, width: 512, height: 1), .separatorColor, 0)
        switch page {
        case .home: overview(r)
        case .details: details(r)
        case .process: if let selected { inspector(selected) }
        case .confirm: if let action { confirmation(action) }
        case .settings: if let draft { settings(draft) }
        }
        if let result = model.result {
            label(result, 16, 563, 435, 11, .medium, .secondaryLabelColor)
            hit(NSRect(x: 16, y: 560, width: 435, height: 20), result) { $0.show(.details) }
            button("Dismiss", x: 458, y: 558, w: 70) { $0.model.result = nil }
        } else {
            var seconds = time_t(r.sample.time)
            var local = tm()
            localtime_r(&seconds, &local)
            label("Updated " + String(format: "%02d:%02d:%02d", local.tm_hour, local.tm_min, local.tm_sec) + "   ·   \(r.rows.count) readable processes", 16, 563, 430, 11, .regular, .secondaryLabelColor)
        }
        box(NSRect(x: 16, y: 586, width: 512, height: 1), .separatorColor, 0)
        if model.busy {
            label("Working…", 16, 600, 200)
        } else {
            button("Stop Simulators…", x: 16, y: 595, w: 131) { $0.confirm(.shutdown) }
            button("Thin Snapshots…", x: 155, y: 595, w: 127) { $0.confirm(.thin) }
            button("Export 24h", x: 290, y: 595, w: 99) { $0.model.perform(.export) }
        }
        button("Quit", x: 478, y: 595, w: 50) { _ in NSApp.terminate(nil) }
        for button in hits.dropFirst(nextHit) { button.isHidden = true; button.invoke = nil }
        needsDisplay = true
    }

    private func overview(_ r: Reading) {
        let s = r.sample
        let percent = s.diskTotal > 0 && s.diskFree >= 0 ? String(format: "%.1f%% available", 100*Double(s.diskFree)/Double(s.diskTotal)) : "Unavailable"
        let metrics = [("Pressure", s.pressure.rawValue, sizeText(s.wired)+" wired"),
                       ("Swap used", gb(s.used), s.files < 0 ? "Files unavailable" : "\(s.files) swapfiles"),
                       ("Free disk", gb(s.diskFree), percent),
                       ("Uptime", uptime(s), String(format: "Load %.2f", s.loads[0]))]
        for (i, m) in metrics.enumerated() {
            let x = CGFloat(i * 130 + 16)
            label(m.0, x, 60, 125, 12, .regular, .secondaryLabelColor)
            label(m.1, x, 77, 125, 18, .semibold)
            label(m.2, x, 101, 125, 11, .regular, .secondaryLabelColor)
        }
        let banner = NSRect(x: 16, y: 125, width: 512, height: 29)
        box(banner, r.status.color.withAlphaComponent(0.13))
        var message = "All readings within thresholds"
        if let sim = s.simulator, sim.excluded > 0 {
            message = "\(sim.activity) · \(sizeText(sim.excluded)) excluded from simulator limit"
        }
        if let first = r.issues.first { message = first.message }
        label(message, 25, 132, 345, 12, .medium)
        label(r.issues.count > 1 ? "+\(r.issues.count-1) more   ·   Details ›" : "Details ›", 375, 132, 143, 12, .medium, .labelColor, right: true)
        hit(NSRect(x: 16, y: 56, width: 512, height: 98), "System readings and alerts · " + message) { $0.show(.details) }
        label("History", 16, 167, 100, 14, .semibold)
        if r.points.count < 2 {
            label("Collecting samples…", 81, 169, 240, 11, .regular, .secondaryLabelColor)
        }
        for (index, d) in [1,7].enumerated() {
            button(d == 1 ? "24h" : "7d", x: CGFloat(433+index*50), y: 163, w: 45, active: days == d) {
                $0.days = d; $0.model.monitor.charts(visible: true, days: d)
            }
        }
        chart(r, 16, "Swap", s.used, \.swap, .systemBlue)
        chart(r, 190, "Compressed", s.compressed, \.compressed, .systemPurple)
        chart(r, 364, "Free disk", s.diskFree, \.disk, .systemTeal)
        for (i, group) in r.groups.prefix(4).enumerated() {
            let x = CGFloat(16 + i*126 + (i == 3 ? 16 : 0))
            let rect = NSRect(x: x, y: 251, width: group.family == .simulator ? 134 : 118, height: 63)
            box(rect, NSColor.labelColor.withAlphaComponent(0.048))
            if group.family == .simulator {
                let state = s.simulator
                let activity = state?.activity ?? "Scan paused"
                let measure = state?.estimated == true ? "est. footprint" : "footprint"
                let primary = sizeText(state?.measured) + " " + measure
                let rss = sizeText(state?.rss) + " RSS"
                label("CoreSimulator", x+7, 254, 90, 11, .semibold)
                label(String(group.members.count), x+94, 254, 33, 11, .medium, .secondaryLabelColor, right: true)
                label(primary, x+7, 268, 122, 11, .semibold)
                label(rss, x+7, 282, 122, 11, .regular, .secondaryLabelColor)
                label(activity, x+7, 296, 122, 11, .medium, state?.suspect == nil ? .systemBlue : .systemOrange)
                hit(rect, "CoreSimulator · \(activity) · \(primary) · \(rss) · show by footprint") { $0.openFamily(.simulator) }
                continue
            }
            label(group.family.rawValue, x+7, 257, 86, 11, .medium)
            label(String(group.members.count), x+86, 257, 30, 11, .medium, .secondaryLabelColor, right: true)
            label(sizeText(group.rss)+" RSS", x+7, 274, 109, 13, .semibold)
            label(group.largest.map { "PID \($0.pid) ›" } ?? "No processes", x+7, 293, 109, 11, .regular, .secondaryLabelColor)
            hit(rect, "\(group.family.rawValue) · show all by RSS") { $0.openFamily(group.family) }
        }
        table(r)
    }

    private func chart(_ r: Reading, _ x: CGFloat, _ name: String, _ value: Int64, _ key: KeyPath<Point, Int64>, _ color: NSColor) {
        label(name, x, 193, 86, 11, .regular, .secondaryLabelColor)
        label(gb(value), x+82, 193, 82, 11, .medium, .labelColor, right: true)
        box(NSRect(x: x, y: 210, width: 164, height: 30), color.withAlphaComponent(0.08), 5)
        let data = r.points.filter { $0[keyPath: key] >= 0 }
        let values = data.map { $0[keyPath: key] }
        guard let low = values.min(), let high = values.max() else { return }
        painted.append {
            let path = NSBezierPath()
            var last: Int64?
            let duration = Int64(r.days*86400)
            color.set()
            for point in data {
                let fraction = high == low ? 0.5 : CGFloat(point[keyPath: key]-low)/CGFloat(high-low)
                let px = x + 161 - 158 * CGFloat(r.sample.time-point.time)/CGFloat(duration)
                let p = NSPoint(x: px, y: 236 - fraction*22)
                if let last, point.time - last <= duration/144 { path.line(to: p) }
                else {
                    NSBezierPath(ovalIn: NSRect(x: p.x-1.8, y: p.y-1.8, width: 3.6, height: 3.6)).fill()
                    path.move(to: p)
                }
                last = point.time
            }
            path.lineWidth = 1.7; path.stroke()
        }
    }
    private func filtered(_ r: Reading) -> [TaskRow] {
        switch mode {
        case .largest: return Array(r.rows.prefix(30))
        case .growing:
            return r.rows.filter { ($0.growth[hours]?.perHour ?? 0) > 0 }
                .sorted { ($0.growth[hours]?.perHour ?? 0) > ($1.growth[hours]?.perHour ?? 0) }
        case .all:
            return r.rows.filter {
                (family == nil || $0.family == family) && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter)
                    || $0.parentName.localizedCaseInsensitiveContains(filter) || String($0.pid).contains(filter))
            }.sorted { family == .simulator ? $0.usage.size > $1.usage.size : $0.usage.rss > $1.usage.rss }
        }
    }


    private func openFamily(_ group: Family?) {
        family = group; mode = .all; offset = 0; filter = ""; selectFilter = false; show(.home)
    }

    // Type-to-filter avoids retaining a second text system for a single query.
    private func filterKey(_ event: NSEvent) -> Bool {
        let command = event.modifierFlags.contains(.command)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if command && key == "a" {
            selectFilter = !filter.isEmpty
            return true
        }
        if event.keyCode == 53 && !filter.isEmpty {
            filter = ""
        } else if event.keyCode == 51 || event.keyCode == 117 {
            if selectFilter || command { filter = "" }
            else if !filter.isEmpty { filter.removeLast() }
        } else {
            let characters = command && key == "v" ? NSPasteboard.general.string(forType: .string) : event.characters
            guard !command || key == "v", !event.modifierFlags.contains(.control),
                  let characters, !characters.isEmpty, characters.allSatisfy({ !$0.isNewline }),
                  !characters.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) })
            else { return false }
            filter = String(((selectFilter ? "" : filter) + characters).prefix(100))
        }
        selectFilter = false; offset = 0
        return true
    }

    private func table(_ r: Reading) {
        for (i, tab) in ListMode.allCases.enumerated() {
            button(tab.rawValue, x: CGFloat(16+144*i), y: 324, w: 138, active: mode == tab) {
                $0.mode = tab; $0.offset = 0
                if tab == .all { $0.openFamily(nil) }
            }
        }
        let list = filtered(r)
        pageSize = mode == .largest ? 7 : 6
        if offset >= list.count { offset = 0 }
        if offset > 0 {
            button("‹", x: 454, y: 324, w: 33) { $0.offset = max(0, $0.offset - $0.pageSize) }
        }
        if offset + pageSize < list.count {
            button("›", x: 494, y: 324, w: 34) { $0.offset += $0.pageSize }
        }
        if mode == .all {
            let rect = NSRect(x: 16, y: 354, width: 280, height: 25)
            box(rect, (selectFilter ? NSColor.controlAccentColor : NSColor.labelColor).withAlphaComponent(selectFilter ? 0.22 : 0.07))
            let query = filter.isEmpty ? "Type to filter by process, parent or PID" : String(filter.suffix(32))
            label(query, 24, 359, 245, 12, .regular, filter.isEmpty ? .secondaryLabelColor : .labelColor)
            hit(NSRect(x: 16, y: 354, width: 245, height: 25), "Filter processes") {
                $0.window?.makeFirstResponder($0); $0.selectFilter = !$0.filter.isEmpty
            }
            if !filter.isEmpty {
                button("×", x: 264, y: 354, w: 32) { $0.filter = ""; $0.selectFilter = false; $0.offset = 0 }
            }
            let title = family == .simulator ? "CoreSimulator · Footprint   ×" : family.map { $0.rawValue + "   ×" }
            button(title ?? "All families · RSS order", x: 306, y: 354, w: 222) { $0.openFamily(nil) }
        } else if mode == .growing {
            label("Growth · physical footprint or RSS", 16, 361, 320, 11, .regular, .secondaryLabelColor)
            for (i, h) in [1,6,24].enumerated() {
                button("\(h)h", x: CGFloat(378+i*52), y: 354, w: 46, active: hours == h) { $0.hours = h; $0.offset = 0 }
            }
        }
        let top: CGFloat = mode == .largest ? 358 : 387
        func columns(_ strings: [String], y: CGFloat, heading: Bool = false) {
            let xs: [CGFloat] = [16,139,191,304,373,453,534]
            for (i, name) in strings.enumerated() {
                label(name, xs[i], y, xs[i+1]-xs[i]-7, heading ? 11 : 12, heading || i == 0 ? .medium : .regular,
                      heading ? .secondaryLabelColor : .labelColor, right: i == 1 || i >= 3)
            }
        }
        columns(["Process", "PID", "Parent", "RSS", "Δ 6h", mode == .growing ? "MB/h" : "Footprint"], y: top, heading: true)
        for (index, row) in list.dropFirst(offset).prefix(pageSize).enumerated() {
            let y = top + 19 + CGFloat(index*26)
            let rect = NSRect(x: 14, y: y, width: 516, height: 25)
            if index % 2 == 0 { box(rect, NSColor.labelColor.withAlphaComponent(0.035), 4) }
            let tail = mode == .growing ? String(format: "+%.1f", row.growth[hours]?.perHour ?? 0) : sizeText(row.usage.footprint)
            columns([row.name, String(row.pid), row.parentName, sizeText(row.usage.rss), deltaText(row.growth[6]?.delta), tail], y: y+5)
            hit(rect, "Inspect \(row.name) (\(row.pid)) · Parent \(row.parentName) · \(tail)") { $0.inspect(row) }
        }
        if list.isEmpty {
            label(mode == .growing ? "No positive growth with a matching \(hours)h baseline yet." : "No matching processes.", 16, top+38, 495, 12, .regular, .secondaryLabelColor)
        }
    }

    private func details(_ r: Reading) {
        let s = r.sample
        label("System readings", 16, 58, 400, 16, .semibold)
        let fields = [
            ("Swap · used / total / free", [s.used,s.total,s.available].map(gb).joined(separator: " / ")),
            ("Swapfiles · count / size", "\(s.files < 0 ? "—" : String(s.files)) / \(gb(s.fileSize))"),
            ("Active / wired", "\(gb(s.active)) / \(gb(s.wired))"),
            ("Free / purgeable", "\(gb(s.free)) / \(gb(s.purgeable))"),
            ("Compressor · occupied / original", "\(gb(s.compressed)) / \(gb(s.stored))"),
            ("Data volume · free / total", "\(gb(s.diskFree)) / \(gb(s.diskTotal))"),
            ("Time Machine snapshots", s.snapshots.map(String.init) ?? "Unavailable"),
            ("Load · 1 / 5 / 15 minutes", s.loads.map { String(format: "%.2f", $0) }.joined(separator: " / "))
        ]
        for (i, pair) in fields.enumerated() {
            let y = CGFloat(i*21+86)
            label(pair.0, 16, y, 261, 12, .regular, .secondaryLabelColor)
            label(pair.1, 278, y, 250, 12, .medium, .labelColor, right: true)
        }
        label("Process families", 16, 260, 400, 15, .semibold)
        for (i, group) in r.groups.enumerated() {
            let y = CGFloat(286+i*22)
            let sim = group.family == .simulator ? s.simulator : nil
            let description = sim.map { "CoreSimulator · " + $0.activity } ?? "\(group.family.rawValue) (\(group.members.count))"
            let measure = sim?.estimated == true ? "estimate" : "footprint"
            label(description, 16, y, 205)
            label("\(sizeText(group.rss)) RSS   ·   \(sizeText(sim?.measured ?? group.footprint)) \(measure)   ›", 224, y, 304, 12, .regular, .labelColor, right: true)
            hit(NSRect(x: 16, y: y-2, width: 512, height: 21), group.family.rawValue) { $0.openFamily(group.family) }
        }
        label("Active alerts", 16, 444, 140, 14, .semibold)
        if let sim = s.simulator, sim.excluded > 0 || sim.estimated {
            let note = sim.estimated ? " · RSS fallback" : ""
            label("Simulator limit checks " + sizeText(sim.eligible) + note, 156, 446, 372, 11,
                  .regular, .secondaryLabelColor, right: true)
        }
        var messages = r.issues.map { $0.level.label + " · " + $0.message }
        if let result = model.result { messages.insert(result, at: 0) }
        textArea((messages.isEmpty ? ["No active alerts"] : messages).joined(separator: "\n"), y: 467, height: 85)
    }

    private func textArea(_ text: String, y: CGFloat, height: CGFloat) {
        // Keep a single drawing surface even for long argument lists.
        // Wrap at grapheme boundaries, measuring wide Unicode glyphs too.
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let count = Int((height-12)/16)
        var lines = [String]()
        for paragraph in text.components(separatedBy: "\n") {
            var rest = paragraph[...]
            repeat {
                var n = rest.prefix(62).count
                while n > 1 && (String(rest.prefix(n)) as NSString).size(withAttributes: attributes).width > 454 {
                    n = max(1, n - 3)
                }
                lines.append(String(rest.prefix(n)))
                rest = rest.dropFirst(n)
            } while !rest.isEmpty
        }
        lineOffset = min(lineOffset, max(0, lines.count-1))
        box(NSRect(x: 16, y: y, width: 512, height: height), NSColor.labelColor.withAlphaComponent(0.06))
        for (i, line) in lines.dropFirst(lineOffset).prefix(count).enumerated() {
            painted.append { (line as NSString).draw(at: NSPoint(x: 24, y: y+6+CGFloat(i*16)), withAttributes: attributes) }
        }
        if lineOffset > 0 {
            button("↑", x: 487, y: y+4, w: 33) { $0.lineOffset = max(0, $0.lineOffset-count) }
        }
        if lineOffset+count < lines.count {
            button("↓", x: 487, y: y+height-29, w: 33) { $0.lineOffset += count }
        }
    }

    private func inspect(_ row: TaskRow) {
        selected = row; command = nil; loading = true; show(.process)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let value = Processes.command(row)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selected?.id == row.id else { return }
                self.command = value; self.loading = false; self.render()
            }
        }
    }

    private func inspector(_ row: TaskRow) {
        label(row.name, 16, 64, 512, 18, .semibold)
        label("PID \(row.pid)    ·    Parent \(row.parentName) (\(row.parent))", 16, 92, 512, 13, .regular, .secondaryLabelColor)
        label("RSS  \(sizeText(row.usage.rss))      Physical footprint  \(sizeText(row.usage.footprint))", 16, 123, 512, 14, .medium)
        for (i, h) in [1,6,24].enumerated() {
            let y = CGFloat(162+i*25)
            label("Last \(h)h", 16, y, 130)
            if let rate = row.growth[h] {
                label((rate.physical ? "Footprint   " : "RSS   ") + deltaText(rate.delta), 184, y, 192)
                label(String(format: "%+.1f MB/h", rate.perHour), 380, y, 148, 12, .medium, .labelColor, right: true)
            } else { label("Awaiting baseline", 184, y, 340, 12, .regular, .secondaryLabelColor) }
        }
        label("Full command line", 16, 248, 360, 14, .semibold)
        if let command {
            button("Copy command", x: 410, y: 243, w: 118) { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        }
        textArea(command ?? (loading ? "Reading…" : "Process exited or macOS restricted access."), y: 274, height: 227)
        if Processes.eligible(row), let command, !model.busy {
            button("Terminate Process…", x: 16, y: 519, w: 163, destructive: true) { $0.confirm(.terminate(row, command)) }
        }
    }

    private func confirm(_ action: Action) { self.action = action; show(.confirm) }
    private func confirmation(_ action: Action) {
        label(action.title + "?", 16, 65, 512, 17, .semibold)
        textArea(action.detail, y: 105, height: 383)
        button("Cancel", x: 16, y: 510, w: 76) { $0.show(.home) }
        button(action.title, x: 185, y: 510, w: 343, destructive: true) {
            $0.model.perform(action); $0.show(.home)
        }
    }
}
