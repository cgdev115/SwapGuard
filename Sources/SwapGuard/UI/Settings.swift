import SwiftUI

// A draft outlives dashboard redraws, but leaving Settings discards unsaved edits.
// SwiftUI bindings share the same validation between typing and step buttons.
final class SettingsDraft {
    typealias Field = WritableKeyPath<Limits, Int>
    static let rows: [(title: String, warning: Field, critical: Field?)] = [
        ("Swap above (GB)", \.swap, \.swapCritical),
        ("Swapfile count above", \.files, \.filesCritical),
        ("Free disk below (GB)", \.disk, \.diskCritical),
        ("Single bun or node above (GB)", \.runtime, nil),
        ("CoreSimulator footprint above (GB)", \.simulator, nil),
        ("Repeat alert after (minutes)", \.cooldown, nil)
    ]
    static let fields = rows.flatMap { [$0.warning, $0.critical].compactMap { $0 } }
    private(set) var values: Limits
    private(set) var editing: Field?
    private(set) var input = ""

    init(_ initial: Limits = .load()) { values = initial }

    func value(_ field: Field) -> Binding<Int> {
        Binding(get: { self.values[keyPath: field] }, set: { number in
            self.values[keyPath: field] = min(9999, max(1, number))
        })
    }

    func step(_ field: Field, by delta: Int) {
        let binding = value(field)
        binding.wrappedValue += delta
        select(field)
    }

    func select(_ field: Field?) {
        editing = field
        input = ""
    }

    func advance(backwards: Bool) {
        let fields = Self.fields
        let i = editing.flatMap { fields.firstIndex(of: $0) } ?? (backwards ? 0 : -1)
        select(fields[(i + (backwards ? -1 : 1) + fields.count) % fields.count])
    }

    func type(_ digit: Character) {
        guard let editing, digit.isASCII, digit.isNumber, input.count < 4 else { return }
        if input.isEmpty && digit == "0" { return }
        input.append(digit)
        if let n = Int(input) { value(editing).wrappedValue = n }
    }

    func backspace() {
        guard let editing else { return }
        if input.isEmpty { input = String(value(editing).wrappedValue) }
        input = String(input.dropLast())
        value(editing).wrappedValue = Int(input) ?? 1
    }

    func save(to defaults: UserDefaults = .standard) throws {
        guard values.valid else { throw Failure("Review the warning and critical limits.") }
        defaults.set(try JSONEncoder().encode(values), forKey: "limits")
    }
}
