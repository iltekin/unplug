import AppKit
import OSLog

private struct Request: Equatable {
    let id: CGDirectDisplayID
    let enabled: Bool
}

private final class FakeDisplays {
    var state: DisplaySnapshot?
    var requests: [Request] = []
    var failures: Set<UInt32> = []
    var waits = 0
    var onWait: (@MainActor () async -> Void)?
    var log = Logger(subsystem: "com.iltekin.Unplug.tests", category: "safety")

    lazy var manager = DisplayManager(
        readSnapshot: { [unowned self] in self.state },
        configure: { [unowned self] id, enabled in
            self.requests.append(Request(id: id, enabled: enabled))
            return !self.failures.contains(id)
        },
        waitForActivation: { [unowned self] in
            self.waits += 1
            await self.onWait?()
        },
        log: log
    )

    func expectRecovery(_ ids: [UInt32], waits: Int, line: UInt = #line) {
        precondition(requests == ids.map { Request(id: $0, enabled: true) },
                     "Unexpected requests at line \(line): \(requests)")
        precondition(self.waits == waits, "Unexpected waits at line \(line): \(self.waits)")
    }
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
func runDisplayTests() async {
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

    for logging in [true, false] {
        await testRecovery(logging: logging)
        print("Display recovery passed with logging \(logging ? "enabled" : "disabled")")
    }
}

@MainActor
private func testRecovery(logging: Bool) async {
    let panel = display(1, builtin: true, active: false)
    let external = display(2, active: false)
    let unplugged = display(3, active: false)
    let spare = display(4, active: false)
    let placeholder = display(5, active: false, vendor: 0)
    let outage = snapshot([external, panel, spare], lidClosed: false)
    let restored = snapshot([display(2), panel, spare], lidClosed: false)

    func backend(_ state: DisplaySnapshot?) -> FakeDisplays {
        let fake = FakeDisplays()
        fake.state = state
        if !logging { fake.log = Logger(.disabled) }
        return fake
    }

    // Simulate the legacy preference without writing to the user's defaults.
    let defaults = UserDefaults.standard
    let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defer {
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
    let missing = backend(snapshot([unplugged, spare, placeholder, external],
                                   attached: [external, spare, placeholder]))
    missing.onWait = { [unowned missing] in missing.state = restored }
    await missing.manager.restoreIfNoActiveDisplay()
    missing.expectRecovery([2], waits: 1)

    defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
    defaults.setVolatileDomain(["builtinDisplayID": 1], forName: UserDefaults.argumentDomain)
    precondition(defaults.integer(forKey: "builtinDisplayID") == 1)
    for lid in [true, nil, false] {
        let displays = lid == false ? [external, unplugged] : [panel, external, unplugged]
        let fake = backend(snapshot(displays, lidClosed: lid, attached: [external]))
        fake.failures = [1]
        fake.onWait = { [unowned fake] in fake.state = snapshot([display(2)]) }
        await fake.manager.restoreIfNoActiveDisplay(atLaunch: true)
        await fake.manager.restoreIfNoActiveDisplay()
        fake.expectRecovery([2], waits: 1)
    }

    let builtin = backend(outage)
    builtin.onWait = { [unowned builtin] in
        // A reconfiguration callback during the wait must not start another pass.
        await builtin.manager.restoreIfNoActiveDisplay()
        builtin.state = snapshot([display(1, builtin: true), external, spare], lidClosed: false)
    }
    await builtin.manager.restoreIfNoActiveDisplay(atLaunch: true)
    builtin.expectRecovery([1], waits: 1)

    for rejected in [true, false] {
        let fake = backend(outage)
        if rejected { fake.failures = [1] }
        fake.onWait = { [unowned fake] in
            if fake.requests.last?.id == 2 { fake.state = restored }
        }
        await fake.manager.restoreIfNoActiveDisplay(atLaunch: true)
        await fake.manager.restoreIfNoActiveDisplay()
        fake.expectRecovery([1, 2], waits: rejected ? 1 : 2)
    }

    let startup = backend(restored)
    await startup.manager.restoreIfNoActiveDisplay()
    startup.expectRecovery([], waits: 0)
    await startup.manager.restoreIfNoActiveDisplay(atLaunch: true)
    startup.expectRecovery([1], waits: 0)

    let disconnected = backend(outage)
    disconnected.onWait = { [unowned disconnected] in
        disconnected.state = snapshot([panel, external, spare], lidClosed: true, attached: [spare])
    }
    await disconnected.manager.restoreIfNoActiveDisplay()
    disconnected.expectRecovery([1, 4], waits: 2)

    // Ghost active IDs, a closed panel and an unconfirmed active flag cannot prove recovery.
    let ghosts = backend(outage)
    ghosts.onWait = { [unowned ghosts] in
        let screens = [display(1, builtin: true), display(3), display(5, vendor: 0),
                       display(6), external, spare]
        ghosts.state = snapshot(screens, attached: [display(6), external, spare], activeIDs: [1, 3, 5])
        if ghosts.waits == 2 { ghosts.state = restored }
    }
    await ghosts.manager.restoreIfNoActiveDisplay()
    ghosts.expectRecovery([1, 2], waits: 2)

    // A different screen may come online while the built-in panel is still inactive.
    let spontaneous = backend(outage)
    spontaneous.onWait = { [unowned spontaneous] in
        spontaneous.state = snapshot([panel, external, display(4)], lidClosed: false)
    }
    await spontaneous.manager.restoreIfNoActiveDisplay()
    spontaneous.expectRecovery([1], waits: 1)

    let unavailable = backend(nil)
    await unavailable.manager.restoreIfNoActiveDisplay()
    unavailable.state = snapshot([panel, unplugged, placeholder], attached: [placeholder])
    await unavailable.manager.restoreIfNoActiveDisplay()
    unavailable.expectRecovery([], waits: 0)

    let stuck = backend(snapshot([panel, external, unplugged, placeholder], lidClosed: false,
                                 attached: [external, placeholder]))
    stuck.failures = [1]
    for _ in 0..<10 { await stuck.manager.restoreIfNoActiveDisplay() }
    stuck.expectRecovery([1, 2, 1, 2], waits: 2)
    // A replacement monitor can inherit an exhausted ID between checks.
    let replacement = snapshot([display(2, active: false, serial: 2)])
    stuck.state = replacement
    for _ in 0..<3 { await stuck.manager.restoreIfNoActiveDisplay() }
    stuck.expectRecovery([1, 2, 1, 2, 2, 2], waits: 4)
    stuck.state = snapshot([display(2, serial: 2)])
    await stuck.manager.restoreIfNoActiveDisplay()
    stuck.state = replacement
    await stuck.manager.restoreIfNoActiveDisplay()
    stuck.expectRecovery([1, 2, 1, 2, 2, 2, 2], waits: 5)
}
