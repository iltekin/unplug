import Foundation
import OSLog

@main
enum DisplayTests {
    @MainActor
    static func main() async {
        testChanges()
        testOperationFailures()
        testStaleSelection()
        testAmbiguousConnections()
        await testCallbackBurst()
        await testDisplayTransitions()
        await testEnumerationErrors()
        for logging in [true, false] {
            await testRecovery(logging: logging)
            print("Display recovery passed with logging \(logging ? "enabled" : "disabled")")
        }
    }
}

@MainActor
private func testChanges() {
    let a = display(1)
    let b = display(2)
    let builtin = display(3, builtin: true)
    let off = display(1, active: false)
    let fake = FakeDisplays()
    let manager = fake.manager

    func expectRefusal(_ reason: DisplayChangeError, _ state: DisplaySnapshot?,
                       target: Display = a, enabled: Bool = false, line: UInt = #line) {
        fake.state = state
        do {
            try manager.setEnabled(target, enabled)
            fatalError("Expected refusal at line \(line)")
        } catch {
            precondition(error == reason, "Unexpected error at line \(line): \(error)")
        }
        precondition(fake.requests.isEmpty, "Configuration attempted at line \(line)")
    }

    expectRefusal(.discovery(.onlineCount, code: 1001), nil)
    expectRefusal(.builtin, snapshot([a, builtin], lidClosed: false), target: builtin)
    expectRefusal(.unavailable, snapshot([b, builtin], lidClosed: false))
    expectRefusal(.unavailable, snapshot([display(1, serial: 2), b]))
    expectRefusal(.unavailable, snapshot([display(1, builtin: true), b]))
    expectRefusal(.changed, snapshot([off, b]))
    expectRefusal(.changed, snapshot([a, b]), target: off)
    expectRefusal(.unavailable, snapshot([a, b], attached: [b]))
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
    let identical = display(b.id, model: a.model, serial: 2, name: a.name)
    expectRefusal(.lastDisplay, snapshot([a, identical], attached: [a]))
    print("Direct manager refusals passed")

    let sleeping = display(1, active: false, online: true, asleep: true)
    let secondary = display(1, active: false, online: true, mirrorSource: b.id)
    expectRefusal(.asleep, snapshot([sleeping, b]))
    expectRefusal(.mirrored, snapshot([secondary, b]))
    expectRefusal(.lastDisplay, snapshot([secondary, b]), target: b)
    expectRefusal(.changed, snapshot([secondary, b]), target: off, enabled: true)
    expectRefusal(.changed, snapshot([sleeping, b]), target: off, enabled: true)
    expectRefusal(.asleep, snapshot([off, display(2, active: false, online: true, asleep: true)]),
                  target: off, enabled: true)
    expectRefusal(.discovery(.onlineCount, code: 1001), nil, target: off, enabled: true)
    expectRefusal(.unavailable, snapshot([off, b], attached: [b]), target: off, enabled: true)

    for state in [snapshot([a, builtin], lidClosed: false), snapshot([a, identical]), snapshot([a, b])] {
        fake.state = state
        try! manager.setEnabled(a, false)
        precondition(fake.requests == [Request(id: a.id, enabled: false)])
        fake.requests.removeAll()
    }

    // A successful request alone cannot change what the next snapshot reports.
    let beforeDisconnect = try! manager.snapshot()
    precondition(beforeDisconnect.displays.first?.isOn == true && !beforeDisconnect.confirmsToggle(of: a))
    fake.state = snapshot([off, b])
    let disconnected = try! manager.snapshot()
    precondition(disconnected.displays.first?.isOn == false && disconnected.confirmsToggle(of: a))
    try! manager.setEnabled(off, true)
    precondition(fake.requests == [Request(id: off.id, enabled: true)])
    let beforeReconnect = try! manager.snapshot()
    precondition(beforeReconnect.displays.first?.isOn == false && !beforeReconnect.confirmsToggle(of: off))
    fake.state = snapshot([a, b])
    precondition(try! manager.snapshot().confirmsToggle(of: off))
    print("Configuration requests and observed display state passed")
}

@MainActor
private func testOperationFailures() {
    let fake = FakeDisplays()
    let target = display(1)
    let both = snapshot([target, display(2)])
    func expectFailure(_ expected: DisplayChangeError, diagnostic: String, line: UInt = #line) {
        do {
            try fake.manager.setEnabled(target, false)
            fatalError("Expected failure at line \(line)")
        } catch {
            precondition(error == expected && error.diagnostic == diagnostic, "Unexpected failure at line \(line): \(error)")
        }
    }

    expectFailure(.discovery(.onlineCount, code: 1001), diagnostic: "Discovery onlineCount (CGError 1001)")
    precondition(fake.requests.isEmpty)
    fake.state = both
    fake.failures = [target.id]
    for stage in [DisplayChangeError.Stage.begin, .configure, .complete] {
        fake.configurationFailure = .configuration(stage, code: 1002)
        expectFailure(fake.configurationFailure, diagnostic: "Configuration \(stage.rawValue) (CGError 1002)")
    }
    fake.failures.removeAll()
    try! fake.manager.setEnabled(target, false)
    precondition(fake.requests == Array(repeating: Request(id: target.id, enabled: false), count: 4))
    print("Display failure stages, diagnostic error codes and retry passed")
}

@MainActor
private func testCallbackBurst() async {
    let fake = FakeDisplays()
    fake.state = snapshot([display(1, active: false)])
    var pending: [ScheduledRefresh] = []
    let checks = DisplayChecks(manager: fake.manager, scheduleRefresh: { pending.append($0) })
    var results: [DisplaySnapshot?] = []
    checks.onVerified = { state, unconfirmed in
        precondition(unconfirmed.isEmpty)
        results.append(state)
    }

    await Task.detached {
        for _ in 0..<40 { checks.displayChanged() }
    }.value
    await drainDisplayEvents()
    precondition(fake.reads == 0 && results.isEmpty)
    precondition(pending.filter { !$0.isCancelled }.count == 1)

    fake.state = snapshot([display(2)])
    let batch = pending
    pending.removeAll()
    for work in batch { work.perform() }
    await checks.verification?.value
    precondition(fake.reads == 1 && results.count == 1 && results[0]?.activeIDs == [2])
    precondition(pending.isEmpty && checks.fallback == nil)
    fake.expectRecovery([], waits: 0)
    print("Background callbacks coalesced into one settled check")
}

@MainActor
private func testStaleSelection() {
    let left = display(1, model: 42, serial: 101, name: "Twin")
    let right = display(2, model: 42, serial: 202, name: "Twin")
    for (kept, removed) in [(left, right), (right, left)] {
        let fake = FakeDisplays()
        fake.state = snapshot([left, right], attached: [right, left])
        let initial = try! fake.manager.snapshot()
        let selection = initial.menuDisplays.first { $0.id == kept.id }!
        precondition(initial.changeRefusal(for: selection) == nil)

        // The other cable is pulled after the menu opens. Both IDs still report active.
        let replugged = display(3, model: 42, serial: removed.serial, name: "Twin")
        for state in [snapshot([left, right], attached: [kept]),
                      snapshot([left, right, replugged], attached: [kept, replugged])] {
            fake.state = state
            precondition(state.menuDisplays.map(\.id) == [kept.id])
            do {
                try fake.manager.setEnabled(selection, false)
                fatalError("A stale selection disconnected the last verified display")
            } catch {
                precondition(error == .lastDisplay)
            }
            precondition(fake.requests.isEmpty)
        }

        let settled = snapshot([kept, replugged])
        fake.state = settled
        precondition(settled.menuDisplays.map(\.name) == ["1 · Twin", "2 · Twin"])
        try! fake.manager.setEnabled(kept, false)
        precondition(fake.requests == [Request(id: kept.id, enabled: false)])
    }
    print("Stale selections and identical monitor reconnections passed")
}

private func testAmbiguousConnections() {
    for serial: UInt32 in [0, 7] {
        let first = display(1, model: 42, serial: serial)
        let second = display(2, model: 42, serial: serial)
        let both = snapshot([first, second])
        precondition(both.menuDisplays.count == 2)
        precondition(both.changeRefusal(for: first) == nil && both.changeRefusal(for: second) == nil)
        let off = display(2, active: false, model: 42, serial: serial)
        for other in [second, off] {
            let uncertain = snapshot([first, other], attached: [other])
            precondition(uncertain.menuDisplays.isEmpty && !uncertain.hasUsableDisplay)
            precondition(!uncertain.canRestore(other) && uncertain.changeRefusal(for: first) != nil)
            let only = display(3)
            let state = snapshot([first, only, other], attached: [only, other])
            precondition(state.changeRefusal(for: only) == .lastDisplay)
        }
    }

    let unknown = display(1, model: 42, serial: 0, name: "")
    let known = display(2, model: 42, serial: 99, name: "")
    let exact = AttachedHardware(vendor: 1, product: 42, serial: 99, name: "Right")
    let anonymous = AttachedHardware(vendor: 1, product: 42, name: "Left")
    let incomplete = AttachedHardware(vendor: 1, product: nil)
    func match(_ hardware: [AttachedHardware]) -> DisplaySnapshot {
        DisplaySnapshot(displays: [unknown, known], activeIDs: [1, 2], hardware: hardware, lidClosed: true)
    }
    for connections in [[exact, anonymous], [anonymous, exact]] {
        let state = match(connections)
        precondition(state.menuDisplays.map(\.name) == ["Left", "Right"])
        precondition(state.menuDisplays.map(\.id) == [unknown.id, known.id])
    }
    precondition(match([incomplete]).menuDisplays.isEmpty)
    precondition(match([exact, incomplete]).menuDisplays.map(\.id) == [known.id])
    precondition(match([exact, incomplete]).changeRefusal(for: known) == .lastDisplay)
    let mismatch = snapshot([known], attached: [display(3, model: 42, serial: 100)])
    precondition(mismatch.menuDisplays.isEmpty && !mismatch.hasUsableDisplay)
    print("Missing, duplicated and conflicting hardware identifiers passed")
}

@MainActor
private func testDisplayTransitions() async {
    let sleeping = display(1, active: false, online: true, asleep: true)
    let mirror = display(1, active: false, online: true, mirrorSource: 2)
    let inactive = display(1, active: false, online: true)
    let spare = display(3, active: false)
    let panel = display(4, builtin: true, active: false)
    let fake = FakeDisplays()

    // Neither the inactive display nor a disconnected spare should be enabled.
    for screen in [sleeping, mirror, inactive] {
        let state = snapshot([screen, spare, panel], lidClosed: false)
        precondition(!state.hasUsableDisplay && !state.canRestore(screen))
        fake.state = state
        await fake.manager.restoreIfNoActiveDisplay(atLaunch: true)
        await fake.manager.restoreIfNoActiveDisplay()
    }
    // Sleep must also suppress the launch-only restore of an old disabled panel.
    fake.state = snapshot([sleeping, display(2), panel], lidClosed: false)
    await fake.manager.restoreIfNoActiveDisplay(atLaunch: true)
    fake.state = snapshot([display(1), spare])
    await fake.manager.restoreIfNoActiveDisplay()
    fake.expectRecovery([], waits: 0)

    // The last output really disappears. Sleep begins during activation, before fallback.
    fake.state = snapshot([spare, panel], lidClosed: false)
    fake.onWait = { [unowned fake] in fake.state = snapshot([sleeping, spare]) }
    await fake.manager.restoreIfNoActiveDisplay()
    fake.expectRecovery([panel.id], waits: 1)
    // A closed laptop panel sleeping under the lid cannot rescue the last external output.
    let closedPanel = display(4, builtin: true, active: false, online: true, asleep: true)
    fake.state = snapshot([closedPanel, spare], lidClosed: true)
    fake.onWait = { [unowned fake] in fake.state = snapshot([display(3)]) }
    await fake.manager.restoreIfNoActiveDisplay()
    fake.expectRecovery([panel.id, spare.id], waits: 2)
    print("Sleep, wake and last-output recovery passed")
}

@MainActor
private func testEnumerationErrors() async {
    let fake = FakeDisplays()
    await fake.manager.restoreIfNoActiveDisplay(atLaunch: true)
    precondition(fake.reads == 2)
    fake.expectRecovery([], waits: 1)
    fake.onWait = { [unowned fake] in fake.state = snapshot([display(1)]) }
    await fake.manager.restoreIfNoActiveDisplay()
    precondition(fake.reads == 4)
    fake.expectRecovery([], waits: 2)

    let failedVerification = FakeDisplays()
    failedVerification.state = snapshot([display(1, active: false), display(2, active: false)])
    failedVerification.onWait = { [unowned failedVerification] in failedVerification.state = nil }
    await failedVerification.manager.restoreIfNoActiveDisplay()
    failedVerification.expectRecovery([1], waits: 2)
    print("Enumeration failures and bounded refresh passed")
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

    let missing = backend(snapshot([unplugged, spare, placeholder, external],
                                   attached: [external, spare, placeholder]))
    missing.onWait = { [unowned missing] in missing.state = restored }
    await missing.manager.restoreIfNoActiveDisplay()
    missing.expectRecovery([2], waits: 1)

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
    startup.expectRecovery([1], waits: 1)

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
    unavailable.expectRecovery([], waits: 1)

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
