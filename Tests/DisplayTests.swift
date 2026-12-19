import AppKit

private struct Request: Equatable {
    let id: CGDirectDisplayID
    let enabled: Bool
}

private final class FakeDisplays {
    var state: DisplaySnapshot?
    var requests: [Request] = []

    lazy var manager = DisplayManager(readSnapshot: { self.state }, configure: { id, enabled in
        self.requests.append(Request(id: id, enabled: enabled))
        return true
    })
}

private func display(_ id: UInt32, builtin: Bool = false, active: Bool = true,
                     vendor: UInt32 = 1, serial: UInt32 = 1) -> Display {
    Display(id: id, name: "Display \(id)", active: active, builtin: builtin,
            vendor: vendor, model: id, serial: serial)
}

private func snapshot(_ displays: [Display], lidClosed: Bool? = true,
                      attached: [Display]? = nil, activeIDs: Set<UInt32>? = nil) -> DisplaySnapshot {
    let hardware = (attached ?? displays).filter { !$0.builtin }.map {
        AttachedHardware(vendor: $0.vendor, product: $0.model)
    }
    return DisplaySnapshot(displays: displays, activeIDs: activeIDs ?? Set(displays.filter(\.active).map(\.id)),
                           hardware: hardware, lidClosed: lidClosed)
}

@MainActor
func runDisplayTests() {
    let a = display(1)
    let b = display(2)
    let builtin = display(3, builtin: true)
    let off = display(1, active: false)
    let fake = FakeDisplays()
    let manager = fake.manager

    func expectRefusal(_ reason: DisplayChangeError, _ state: DisplaySnapshot?,
                       target: Display = a, line: UInt = #line) {
        fake.state = state
        do {
            try manager.setEnabled(target, false)
            fatalError("Expected refusal at line \(line)")
        } catch {
            precondition(error as? DisplayChangeError == reason, "Unexpected error at line \(line): \(error)")
        }
        precondition(fake.requests.isEmpty, "Configuration attempted at line \(line)")
    }

    expectRefusal(.unavailable, nil)
    expectRefusal(.builtin, snapshot([a, builtin], lidClosed: false), target: builtin)
    expectRefusal(.changed, snapshot([b, builtin], lidClosed: false))
    expectRefusal(.changed, snapshot([display(1, serial: 2), b]))
    expectRefusal(.changed, snapshot([display(1, builtin: true), b]))
    expectRefusal(.changed, snapshot([off, b]))
    expectRefusal(.changed, snapshot([a, b]), target: off)
    expectRefusal(.changed, snapshot([a, b], attached: [b]))
    expectRefusal(.changed, snapshot([a, b], activeIDs: [b.id]))
    expectRefusal(.lastDisplay, snapshot([a]))
    expectRefusal(.lastDisplay, snapshot([a, builtin]))
    expectRefusal(.lastDisplay, snapshot([a, builtin], lidClosed: nil))
    expectRefusal(.lastDisplay, snapshot([a, display(3, builtin: true, active: false)], lidClosed: false))
    expectRefusal(.lastDisplay, snapshot([a, display(2, active: false)]))
    expectRefusal(.lastDisplay, snapshot([a, display(2, vendor: 0)]))
    expectRefusal(.lastDisplay, snapshot([a, b], activeIDs: [a.id]))
    expectRefusal(.lastDisplay, snapshot([a, b], attached: [a]))
    let incomplete = [AttachedHardware(vendor: a.vendor, product: a.model),
                      AttachedHardware(vendor: b.vendor, product: nil)]
    expectRefusal(.lastDisplay, DisplaySnapshot(displays: [a, b], activeIDs: [a.id, b.id],
                                               hardware: incomplete, lidClosed: true))
    let identical = Display(id: b.id, name: a.name, active: true, builtin: false,
                            vendor: a.vendor, model: a.model, serial: 2)
    expectRefusal(.lastDisplay, snapshot([a, identical], attached: [a]))
    print("Direct manager refusals passed")

    // Exercise the real menu row and action without launching the app or registering login items.
    _ = NSApplication.shared
    let delegate = AppDelegate(manager: manager)
    let menu = NSMenu()
    func rows() -> [DisplayRowView] {
        menu.items.compactMap { $0.view as? DisplayRowView }
    }
    func staleClick(_ state: DisplaySnapshot?, expected: DisplayChangeError,
                    initial: DisplaySnapshot = snapshot([a, b])) {
        fake.state = initial
        delegate.menuNeedsUpdate(menu)
        let row = rows()[0]
        precondition(row.toggle.isEnabled && row.toggle.state == .on)
        fake.state = state
        row.toggle.state = .off
        precondition(row.toggle.sendAction(row.toggle.action, to: row.toggle.target))
        precondition(row.toggle.state == .on)
        precondition(fake.requests.isEmpty)
        precondition(menu.items.first?.title == expected.localizedDescription)
    }

    staleClick(snapshot([a]), expected: .lastDisplay)
    precondition(rows().count == 1 && !rows()[0].toggle.isEnabled)
    precondition(rows()[0].toolTip == DisplayChangeError.lastDisplay.localizedDescription)
    staleClick(nil, expected: .unavailable)
    precondition(rows().isEmpty)
    staleClick(snapshot([display(1, serial: 2), b]), expected: .changed)
    staleClick(snapshot([b]), expected: .changed)
    staleClick(snapshot([a, builtin]), expected: .lastDisplay, initial: snapshot([a, builtin], lidClosed: false))
    print("Stale menu refusals passed")

    for state in [snapshot([a, builtin], lidClosed: false), snapshot([a, b]), snapshot([a, identical])] {
        fake.state = state
        try! manager.setEnabled(a, false)
        precondition(fake.requests == [Request(id: a.id, enabled: false)])
        fake.requests.removeAll()
    }
    fake.state = snapshot([off, builtin])
    delegate.menuNeedsUpdate(menu)
    precondition(rows().count == 1)
    let row = rows()[0]
    precondition(row.toggle.isEnabled && row.toggle.state == .off)
    row.toggle.state = .on
    precondition(row.toggle.sendAction(row.toggle.action, to: row.toggle.target))
    precondition(fake.requests == [Request(id: a.id, enabled: true)])
    print("Allowed disconnects and re-enabling passed")
}
