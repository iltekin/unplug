import AppKit
import OSLog
import ServiceManagement

private final class FakeLoginService: LoginService {
    var status: SMAppService.Status = .notRegistered
    var requests: [SMAppService.Status] = []
    var result: (SMAppService.Status) throws -> SMAppService.Status = { $0 }

    func register() throws {
        requests.append(.enabled)
        status = try result(.enabled)
    }

    func unregister() throws {
        requests.append(.notRegistered)
        status = try result(.notRegistered)
    }
}

private struct Request: Equatable {
    let id: CGDirectDisplayID
    let enabled: Bool
}

private final class FakeDisplays {
    var state: DisplaySnapshot?
    var reads = 0
    var requests: [Request] = []
    var failures: Set<UInt32> = []
    var waits = 0
    var onWait: (@MainActor () async -> Void)?
    var log = Logger(subsystem: "com.iltekin.Unplug.tests", category: "safety")

    lazy var manager = DisplayManager(
        readSnapshot: { [unowned self] in
            self.reads += 1
            return self.state
        },
        configure: { [unowned self] id, enabled in
            self.requests.append(Request(id: id, enabled: enabled))
            return !self.failures.contains(id)
        },
        waitForRefresh: { [unowned self] in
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
                     online: Bool? = nil, asleep: Bool = false, mirrorSource: UInt32? = nil,
                     vendor: UInt32 = 1, model: UInt32? = nil, serial: UInt32 = 1, name: String? = nil) -> Display {
    Display(id: id, name: name ?? "Display \(id)", online: online ?? active, active: active,
            asleep: asleep, mirrorSource: mirrorSource, builtin: builtin,
            vendor: vendor, model: model ?? id, serial: serial)
}

private func snapshot(_ displays: [Display], lidClosed: Bool? = true,
                      attached: [Display]? = nil, activeIDs: Set<UInt32>? = nil) -> DisplaySnapshot {
    let hardware = (attached ?? displays).filter { !$0.builtin }.map {
        AttachedHardware(vendor: $0.vendor, product: $0.model, serial: $0.serial)
    }
    return DisplaySnapshot(displays: displays, activeIDs: activeIDs ?? Set(displays.filter(\.active).map(\.id)),
                           hardware: hardware, lidClosed: lidClosed)
}

@MainActor
private extension NSMenu {
    var displayItems: [NSMenuItem] { items.filter { $0.representedObject is Display } }

    func activate(_ item: NSMenuItem, line: UInt = #line) {
        precondition(item.isEnabled && item.menu === self, "Invalid menu action at line \(line)")
        performActionForItem(at: index(of: item))
    }
}

@MainActor
private extension NSMenuItem {
    var display: Display { representedObject as! Display }

    var visibleReason: String? {
        if #available(macOS 14.4, *) { return subtitle }
        guard let menu, let next = menu.item(at: menu.index(of: self) + 1),
              next.indentationLevel == 1, !next.isEnabled else { return nil }
        return next.title
    }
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
                       target: Display = a, enabled: Bool = false, line: UInt = #line) {
        fake.state = state
        do {
            try manager.setEnabled(target, enabled)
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
    let identical = display(b.id, model: a.model, serial: 2, name: a.name)
    expectRefusal(.lastDisplay, snapshot([a, identical], attached: [a]))
    print("Direct manager refusals passed")

    // Exercise the real menu row and action without launching the app or registering login items.
    _ = NSApplication.shared
    let delegate = AppDelegate(manager: manager, loginService: FakeLoginService())
    let menu = NSMenu()
    func staleClick(_ state: DisplaySnapshot?, expected: DisplayChangeError,
                    initial: DisplaySnapshot = snapshot([a, b])) {
        fake.state = initial
        delegate.menuNeedsUpdate(menu)
        let row = menu.displayItems[0]
        precondition(row.isEnabled && row.state == .on)
        fake.state = state
        menu.activate(row)
        precondition(row.state == .on)
        precondition(fake.requests.isEmpty)
        precondition(menu.items.first?.title == expected.localizedDescription)
    }

    staleClick(snapshot([a]), expected: .lastDisplay)
    precondition(menu.displayItems.count == 1 && !menu.displayItems[0].isEnabled)
    precondition(menu.displayItems[0].visibleReason == DisplayChangeError.lastDisplay.localizedDescription)
    staleClick(nil, expected: .unavailable)
    precondition(menu.displayItems.isEmpty)
    staleClick(snapshot([display(1, serial: 2), b]), expected: .changed)
    staleClick(snapshot([b]), expected: .changed)
    staleClick(snapshot([a, builtin]), expected: .lastDisplay, initial: snapshot([a, builtin], lidClosed: false))
    print("Stale menu refusals passed")

    let sleeping = display(1, active: false, online: true, asleep: true)
    let secondary = display(1, active: false, online: true, mirrorSource: b.id)
    staleClick(snapshot([sleeping, b]), expected: .asleep)
    precondition(menu.displayItems[0].state == .on && !menu.displayItems[0].isEnabled)
    precondition(menu.displayItems[0].visibleReason == DisplayChangeError.asleep.localizedDescription)
    staleClick(snapshot([secondary, b]), expected: .mirrored)
    precondition(menu.displayItems.count == 2 && menu.displayItems.allSatisfy { $0.state == .on && !$0.isEnabled })
    precondition(menu.displayItems[0].visibleReason == DisplayChangeError.mirrored.localizedDescription)
    precondition(menu.displayItems[1].visibleReason == DisplayChangeError.lastDisplay.localizedDescription)
    expectRefusal(.lastDisplay, snapshot([secondary, b]), target: b)
    expectRefusal(.changed, snapshot([secondary, b]), target: off, enabled: true)
    expectRefusal(.changed, snapshot([sleeping, b]), target: off, enabled: true)
    expectRefusal(.asleep, snapshot([off, display(2, active: false, online: true, asleep: true)]),
                  target: off, enabled: true)
    expectRefusal(.unavailable, nil, target: off, enabled: true)
    expectRefusal(.unavailable, snapshot([off, b], attached: [b]), target: off, enabled: true)
    fake.state = snapshot([a, b])
    delegate.menuNeedsUpdate(menu)
    precondition(menu.displayItems.allSatisfy { $0.state == .on && $0.isEnabled })
    print("Sleep, wake and mirror menu states passed")

    for state in [snapshot([a, builtin], lidClosed: false), snapshot([a, b]), snapshot([a, identical])] {
        fake.state = state
        try! manager.setEnabled(a, false)
        precondition(fake.requests == [Request(id: a.id, enabled: false)])
        fake.requests.removeAll()
    }
    fake.state = snapshot([off, builtin])
    delegate.menuNeedsUpdate(menu)
    precondition(menu.displayItems.count == 1)
    let row = menu.displayItems[0]
    precondition(row.isEnabled && row.state == .off)
    menu.activate(row)
    precondition(fake.requests == [Request(id: a.id, enabled: true)])
    print("Allowed disconnects and re-enabling passed")

    testNativeMenu()
    testPrivateDisplayAPI()
    testLaunchAtLogin()
    await testIdenticalDisplays()
    await testMenuRefresh()
    await testVerification()
    await testDisplayTransitions()
    await testEnumerationErrors()
    for logging in [true, false] {
        await testRecovery(logging: logging)
        print("Display recovery passed with logging \(logging ? "enabled" : "disabled")")
    }
}

@MainActor
private func testPrivateDisplayAPI() {
    let list: PrivateDisplayAPI.GetDisplayList = { capacity, ids, count in
        precondition(capacity >= 2)
        ids[0] = 1
        ids[1] = 2
        count.pointee = 2
        return .success
    }
    let configure: PrivateDisplayAPI.ConfigureEnabled = { config, id, enabled in
        let request = UnsafeMutablePointer<Request?>(config)
        request.pointee = Request(id: id, enabled: enabled)
        return id == 1 ? .success : .failure
    }
    func resolve(_ list: PrivateDisplayAPI.GetDisplayList?, _ configure: PrivateDisplayAPI.ConfigureEnabled?) -> PrivateDisplayAPI? {
        PrivateDisplayAPI { name in
            switch name {
            case "CGSGetDisplayList":
                return list.map { unsafeBitCast($0, to: UnsafeMutableRawPointer.self) }
            case "CGSConfigureDisplayEnabled":
                return configure.map { unsafeBitCast($0, to: UnsafeMutableRawPointer.self) }
            default: return nil
            }
        }
    }

    let turkish = UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first == "tr"
    let message = turkish ? "Unplug bu macOS sürümünde ekranları açıp kapatamıyor."
        : "Unplug can't switch displays on this version of macOS."
    for api in [resolve(nil, configure), resolve(list, nil), resolve(nil, nil)] {
        let manager = DisplayManager(api: api)
        precondition(api == nil && manager == nil)
        let delegate = AppDelegate(manager: manager, loginService: FakeLoginService(),
                                   scheduleRefresh: { _ in fatalError("Unsupported system scheduled a retry") })
        delegate.scheduleLaunchCheck()
        let menu = NSMenu()
        delegate.menuNeedsUpdate(menu)
        menu.update()
        precondition(menu.displayItems.isEmpty && menu.items[0].title == message && !menu.items[0].isEnabled)
        let about = menu.item(withTitle: turkish ? "Hakkında" : "About")!
        let quit = menu.item(withTitle: turkish ? "Çıkış" : "Quit")!
        precondition(about.isEnabled && about.action == NSSelectorFromString("showAbout"))
        precondition(about.target === delegate && delegate.responds(to: about.action))
        precondition(quit.isEnabled && quit.action == #selector(NSApplication.terminate(_:)) && quit.keyEquivalent == "q")
        precondition(NSApp.target(forAction: quit.action!, to: quit.target, from: quit) as? NSApplication === NSApp)
    }
    print("Unsupported menu passed for all three missing API combinations (\(turkish ? "tr" : "en"))")

    let failedList: PrivateDisplayAPI.GetDisplayList = { _, _, _ in .failure }
    let fullList: PrivateDisplayAPI.GetDisplayList = { capacity, _, count in
        count.pointee = capacity
        return .success
    }
    precondition(resolve(failedList, configure)!.allDisplayIDs() == nil)
    precondition(resolve(fullList, configure)!.allDisplayIDs() == nil)
    let api = resolve(list, configure)!
    precondition(api.allDisplayIDs() == [1, 2])
    precondition(!api.configure(1, false, begin: { _ in .failure },
                                cancel: { _ in fatalError() }, complete: { _, _ in fatalError() }))

    // Store the staged change in a fake configuration. No real monitor is switched.
    func transaction(_ id: UInt32, _ enabled: Bool, completion: CGError = .success) -> Bool {
        var request: Request?
        var cancellations = 0
        var completions = 0
        let result = withUnsafeMutablePointer(to: &request) { pointer in
            let config = OpaquePointer(pointer)
            return api.configure(id, enabled, begin: {
                $0.pointee = config
                return .success
            }, cancel: {
                precondition($0 == config)
                cancellations += 1
                return .success
            }, complete: {
                precondition($0 == config && $1 == .forSession)
                completions += 1
                return completion
            })
        }
        precondition(request == Request(id: id, enabled: enabled))
        precondition(cancellations == (id == 1 ? 0 : 1) && completions == (id == 1 ? 1 : 0))
        return result
    }
    precondition(transaction(1, false))
    precondition(transaction(1, true))
    precondition(!transaction(2, false))
    precondition(!transaction(1, false, completion: .failure))
    print("Private enumeration, session disconnect/reconnect, cancellation and completion failures passed")
}

@MainActor
private func testLaunchAtLogin() {
    let displays = FakeDisplays()
    displays.state = snapshot([])
    let service = FakeLoginService()
    var alerts: [NSAlert] = []
    func launch() -> AppDelegate {
        AppDelegate(manager: displays.manager, loginService: service, presentLoginAlert: { alerts.append($0) })
    }
    var delegate = launch()
    let menu = NSMenu()
    func openMenu() -> NSMenuItem {
        delegate.menuNeedsUpdate(menu)
        menu.update()
        return menu.items.first { $0.representedObject is SMAppService.Status }!
    }

    let login = openMenu()
    precondition(login.title == NSLocalizedString("Launch at Login", comment: ""))
    precondition(login.state == .off && service.requests.isEmpty)
    menu.activate(login)
    precondition(login.state == .on && service.requests == [.enabled])
    let enabled = openMenu()
    precondition(enabled.state == .on)
    menu.activate(enabled)
    precondition(enabled.state == .off && service.requests == [.enabled, .notRegistered])
    delegate = launch()
    precondition(openMenu().state == .off && alerts.isEmpty)

    // System Settings can change consent both between openings and during a click.
    service.status = .enabled
    let stale = openMenu()
    precondition(stale.state == .on)
    service.status = .notRegistered
    menu.activate(stale)
    precondition(stale.state == .off && openMenu().state == .off)
    service.status = .requiresApproval
    delegate = launch()
    let approval = openMenu()
    precondition(approval.state == .off && approval.title == NSLocalizedString("Launch at Login (Approval Required)…", comment: ""))
    precondition(alerts.isEmpty)
    menu.activate(approval)
    precondition(alerts.count == 1 && alerts[0].buttons.first?.title == NSLocalizedString("Open Login Items", comment: ""))
    precondition(service.requests == [.enabled, .notRegistered])

    service.status = .notRegistered
    service.result = { _ in .requiresApproval }
    let pending = openMenu()
    menu.activate(pending)
    precondition(pending.state == .off && pending.title == approval.title)
    precondition(alerts.count == 2 && alerts[1].messageText == alerts[0].messageText)
    service.status = .enabled
    precondition(openMenu().state == .on)

    service.result = { _ in throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Denied"]) }
    for status in [SMAppService.Status.enabled, .notRegistered] {
        service.status = status
        let item = openMenu()
        menu.activate(item)
        precondition(item.state == (status == .enabled ? .on : .off))
        precondition(alerts.last?.informativeText == "Denied")
    }
    precondition(alerts.count == 4)

    // A request can return without error while the system leaves the setting off.
    service.result = { _ in .notRegistered }
    let unchanged = openMenu()
    menu.activate(unchanged)
    precondition(unchanged.state == .off && alerts.count == 5)
    precondition(alerts.last?.informativeText == NSLocalizedString("Check Unplug in Login Items in System Settings.", comment: ""))

    // A new app and an app removed in System Settings can both report .notFound.
    service.status = .notFound
    service.result = { $0 == .enabled ? .enabled : .notFound }
    let fresh = openMenu()
    precondition(fresh.state == .off)
    menu.activate(fresh)
    precondition(fresh.state == .on)
    menu.activate(fresh)
    precondition(fresh.state == .off && alerts.count == 5)
    precondition(displays.requests.isEmpty)
    print("Launch at Login toggles, relaunch, external changes, approval and failures passed")
}

@MainActor
private func testNativeMenu() {
    let fake = FakeDisplays()
    let delegate = AppDelegate(manager: fake.manager, loginService: FakeLoginService())
    let menu = NSMenu()
    let longName = "Çalışma Odası – Geniş Renk Gamlı Ultra Yüksek Çözünürlüklü Ekran"
    let active = display(1, name: longName)
    let off = display(2, active: false, name: "Projektör")
    let lockedReason = DisplayChangeError.lastDisplay.localizedDescription

    fake.state = snapshot([active, off])
    delegate.menuNeedsUpdate(menu)
    menu.update()
    precondition(!menu.autoenablesItems && menu.displayItems.count == 2)
    let locked = menu.displayItems.first { $0.display.id == active.id }!
    let available = menu.displayItems.first { $0.display.id == off.id }!
    for item in [locked, available] {
        precondition(item.view == nil && item.action != nil && item.target === delegate)
        precondition(item.accessibilityRole() == .menuItem)
        precondition(item.accessibilityTitle()?.contains(item.display.name) == true)
        precondition(item.isAccessibilityEnabled() == item.isEnabled)
        precondition(item.accessibilityLabel()?.contains(item.title) == true)
    }
    precondition(locked.title == longName && locked.state == .on && !locked.isEnabled)
    precondition(locked.visibleReason == lockedReason)
    precondition(locked.accessibilityLabel()?.contains(lockedReason) == true)
    precondition(available.state == .off && available.isEnabled && available.visibleReason == nil)
    let offTitle = String(format: NSLocalizedString("%@ (Off)", comment: ""), off.name)
    precondition(available.title == offTitle && available.accessibilityTitle() == offTitle)
    // Even direct target/action dispatch must respect a disabled item.
    let reads = fake.reads
    precondition(NSApp.sendAction(locked.action!, to: locked.target, from: locked))
    precondition(fake.reads == reads && fake.requests.isEmpty)

    fake.failures = [off.id]
    menu.activate(available)
    precondition(fake.requests == [Request(id: off.id, enabled: true)])
    precondition(menu.displayItems.first { $0.display.id == off.id }?.state == .off)
    // Reopening shows the failure alongside a fresh reading, even if macOS changed the state.
    fake.state = snapshot([active, display(off.id, name: off.name)])
    delegate.menuNeedsUpdate(menu)
    menu.update()
    delegate.menuWillOpen(menu)
    precondition(menu.items.first?.title == DisplayChangeError.configuration.localizedDescription)
    precondition(menu.displayItems.allSatisfy { $0.isEnabled && $0.state == .on })
    let restored = menu.displayItems.first { $0.display.id == off.id }!
    precondition(restored.accessibilityLabel() != available.accessibilityLabel())
    delegate.menuDidClose(menu)

    fake.state = snapshot([display(3, builtin: true)], lidClosed: false)
    delegate.menuNeedsUpdate(menu)
    menu.update()
    precondition(menu.displayItems.isEmpty)
    precondition(menu.items.first?.title == NSLocalizedString("Displays", comment: ""))
    let empty = menu.items[1]
    precondition(empty.title == NSLocalizedString("No external displays", comment: ""))
    precondition(!empty.isEnabled && empty.action == nil && empty.view == nil)
    precondition(menu.items.suffix(2).allSatisfy { $0.isEnabled && $0.action != nil })
    print("Native menu accessibility, disabled actions, failures and empty state passed")
}

@MainActor
private func testIdenticalDisplays() async {
    let fake = FakeDisplays()
    let delegate = AppDelegate(manager: fake.manager, loginService: FakeLoginService())
    let menu = NSMenu()

    func rows(_ state: DisplaySnapshot) -> [NSMenuItem] {
        fake.state = state
        delegate.menuNeedsUpdate(menu)
        return menu.displayItems
    }

    let left = display(10, model: 42, serial: 101, name: "Twin")
    let right = display(20, model: 42, serial: 202, name: "Twin")
    for (removed, kept) in [(left, right), (right, left)] {
        let pair = [removed, kept]
        let both = snapshot(pair, attached: [kept, removed])
        let connected = rows(both)
        precondition(connected.map(\.display.id) == [left.id, right.id])
        precondition(connected.map(\.title) == ["1 · Twin", "2 · Twin"])
        precondition(connected.allSatisfy { $0.isEnabled && $0.state == .on })
        menu.activate(connected.first { $0.display.id == removed.id }!)
        precondition(fake.requests == [Request(id: removed.id, enabled: false)])
        fake.requests.removeAll()

        let off = display(removed.id, active: false, model: 42, serial: removed.serial, name: "Twin")
        let oneOff = rows(snapshot([kept, off]))
        precondition(oneOff.count == 2 && !oneOff.first { $0.display.id == kept.id }!.isEnabled)
        menu.activate(oneOff.first { $0.display.id == off.id }!)
        precondition(fake.requests == [Request(id: off.id, enabled: true)])
        fake.requests.removeAll()

        // Both IDs remain active after pulling a cable. Neither stale item may act.
        let unplugged = snapshot(pair, attached: [kept])
        for target in pair {
            let stale = rows(both).first { $0.display.id == target.id }!
            fake.state = unplugged
            menu.activate(stale)
            precondition(fake.requests.isEmpty && stale.state == .on)
        }
        let survivor = rows(unplugged)
        precondition(survivor.count == 1 && survivor[0].display.id == kept.id)
        precondition(survivor[0].title == "Twin" && !survivor[0].isEnabled)
        precondition(unplugged.hasUsableDisplay && unplugged.changeRefusal(for: kept) == .lastDisplay)
        precondition(rows(snapshot([off, kept], attached: [kept])).map(\.display.id) == [kept.id])

        // A stale active twin must not mask the only connected screen being off.
        let outage = snapshot([kept, off], attached: [off])
        precondition(!outage.hasUsableDisplay && outage.canRestore(off))
        fake.state = outage
        fake.onWait = { [unowned fake] in fake.state = snapshot(pair, attached: [removed]) }
        await fake.manager.restoreIfNoActiveDisplay()
        precondition(fake.requests == [Request(id: off.id, enabled: true)])
        fake.requests.removeAll()

        // Reconnecting under a new ID can temporarily duplicate the old serial.
        let new = display(30, model: 42, serial: removed.serial, name: "Twin")
        let overlap = snapshot(pair + [new], attached: [kept, new])
        precondition(overlap.menuDisplays.map(\.id) == [kept.id])
        precondition(overlap.changeRefusal(for: kept) == .lastDisplay)
        let reconnected = rows(snapshot([new, kept]))
        precondition(reconnected.map(\.title) == connected.map(\.title))
        precondition(reconnected.map(\.display.id) == connected.map { $0.display.id == removed.id ? new.id : kept.id })
        precondition(reconnected.allSatisfy { $0.isEnabled })
        menu.activate(reconnected.first { $0.display.id == new.id }!)
        precondition(fake.requests == [Request(id: new.id, enabled: false)])
        fake.requests.removeAll()
    }
    print("Identical display actions, stale IDs, reconnection and recovery passed")
    testAmbiguousConnections()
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
private func testMenuRefresh() async {
    let fake = FakeDisplays()
    var pending: [DispatchWorkItem] = []
    let delegate = AppDelegate(manager: fake.manager, loginService: FakeLoginService(), scheduleRefresh: { pending.append($0) })
    let center = NotificationCenter()
    delegate.observeWake(in: center)
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    delegate.menuWillOpen(menu)
    precondition(menu.items.first?.title == DisplayChangeError.unavailable.localizedDescription)
    precondition(pending.count == 1)
    pending.removeFirst().perform()
    precondition(pending.isEmpty && fake.reads == 2)

    delegate.menuNeedsUpdate(menu)
    fake.state = snapshot([display(1, active: false, online: true, asleep: true)])
    pending.removeFirst().perform()
    let sleeping = menu.displayItems
    precondition(sleeping.count == 1 && sleeping[0].state == .on && !sleeping[0].isEnabled)

    fake.state = snapshot([display(1), display(2)])
    let reads = fake.reads
    center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    precondition(pending.count == 1)
    pending.removeFirst().perform()
    await delegate.verification?.value
    precondition(fake.reads == reads + 1 && pending.isEmpty)
    let awake = menu.displayItems
    precondition(awake.count == 2 && awake.allSatisfy { $0.isEnabled })
    delegate.menuDidClose(menu)
    fake.expectRecovery([], waits: 0)
    print("Open menu retry and screen wake refresh passed")
}

@MainActor
private func testVerification() async {
    let fake = FakeDisplays()
    var pending: [DispatchWorkItem] = []
    let delegate = AppDelegate(manager: fake.manager, loginService: FakeLoginService(), scheduleRefresh: { pending.append($0) })
    let center = NotificationCenter()
    delegate.observeWake(in: center)
    delegate.observeScreenChanges(in: center)
    let a = display(1)
    let b = display(2)
    let off = display(1, active: false)

    func advance(line: UInt = #line) async {
        precondition(pending.filter { !$0.isCancelled }.count == 1, "Expected one check at line \(line)")
        let batch = pending
        pending.removeAll()
        for work in batch { work.perform() }
        await delegate.verification?.value
        precondition(delegate.verification == nil)
    }

    // A burst during launch preserves the one-time built-in panel fix.
    let panel = display(3, builtin: true, active: false)
    fake.state = snapshot([a, panel], lidClosed: false)
    fake.onWait = { [unowned fake] in
        fake.state = snapshot([a, display(3, builtin: true)], lidClosed: false)
    }
    delegate.scheduleLaunchCheck()
    delegate.scheduleSafetyCheck()
    await advance()
    fake.expectRecovery([3], waits: 1)
    precondition(pending.isEmpty && delegate.fallback == nil)

    // Rapid disconnect/reconnect, with only the final topology worth reading.
    let start = fake.reads
    for _ in 0..<20 {
        fake.state = snapshot([off])
        delegate.scheduleSafetyCheck()
        fake.state = snapshot([a, b])
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
    await advance()
    precondition(fake.reads == start + 1 && pending.isEmpty && delegate.fallback == nil)
    fake.expectRecovery([3], waits: 1)

    // Wake before the screens settle. Events during activation need one follow-up.
    fake.state = snapshot([display(2, active: false, online: true, asleep: true), off])
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    await advance()
    fake.expectRecovery([3], waits: 1)
    fake.state = snapshot([off])
    fake.onWait = { [unowned fake, unowned delegate] in
        delegate.scheduleSafetyCheck()
        delegate.scheduleSafetyCheck()
        fake.state = snapshot([a])
    }
    await advance()
    fake.expectRecovery([3, 1], waits: 2)
    fake.state = snapshot([display(2, active: false)])
    fake.onWait = { [unowned fake] in fake.state = snapshot([b]) }
    await advance()
    fake.expectRecovery([3, 1, 2], waits: 3)
    precondition(pending.isEmpty && delegate.fallback == nil)

    // Successful menu toggle with no callback. The first read still shows both on.
    fake.requests.removeAll()
    fake.state = snapshot([a, b])
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    let row = menu.displayItems.first!
    menu.activate(row)
    await advance()
    fake.state = snapshot([off, b])
    await advance()
    precondition(fake.requests == [Request(id: a.id, enabled: false)] && pending.isEmpty)

    // Both notification paths miss a cable pull. CG still reports b as active.
    let timer = delegate.fallback!
    precondition(timer.isValid && (55...60).contains(timer.fireDate.timeIntervalSinceNow) && timer.tolerance > 0)
    fake.state = snapshot([off, b], attached: [off])
    fake.onWait = { [unowned fake] in fake.state = snapshot([a]) }
    precondition(pending.isEmpty && fake.requests.count == 1)
    timer.fire()
    await advance()
    precondition(fake.requests.last == Request(id: a.id, enabled: true))
    precondition(!timer.isValid && delegate.fallback == nil && pending.isEmpty)

    // A persistent outage exhausts both the device and verification budgets.
    fake.requests.removeAll()
    fake.onWait = nil
    fake.state = snapshot([off])
    delegate.scheduleSafetyCheck()
    for _ in 0..<3 { await advance() }
    precondition(fake.requests.count == 2 && pending.isEmpty)
    let beforeFallback = fake.reads
    delegate.fallback!.fire()
    await advance()
    precondition(fake.reads == beforeFallback + 1 && fake.requests.count == 2 && pending.isEmpty)
    let fallback = delegate.fallback!
    fake.state = snapshot([a])
    center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    precondition(!fallback.isValid)
    await advance()
    precondition(delegate.fallback == nil && pending.isEmpty)

    // The last hot-plug event leaves no usable output. The first enumeration fails.
    fake.requests.removeAll()
    fake.state = nil
    fake.onWait = { [unowned fake] in
        fake.state = fake.requests.isEmpty ? snapshot([off, b], attached: [off]) : snapshot([a])
    }
    for _ in 0..<10 { delegate.scheduleSafetyCheck() }
    await advance()
    precondition(fake.requests == [Request(id: a.id, enabled: true)])
    precondition(delegate.fallback == nil && pending.isEmpty)

    // Persistently failed reads must also return to idle between slow checks.
    fake.onWait = nil
    fake.state = nil
    let beforeFailure = fake.reads
    delegate.scheduleSafetyCheck()
    for _ in 0..<3 { await advance() }
    precondition(fake.reads == beforeFailure + 6 && fake.requests.count == 1)
    precondition(pending.isEmpty && delegate.fallback?.isValid == true)
    delegate.fallback?.invalidate()
    print("Launch, hot-plug bursts, wake, toggle, missed callbacks and retry limits passed")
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
    // A failed count or fill must not be interpreted as a successful empty active list.
    precondition(DisplayManager.displayIDs { _, _, _ in .failure } == nil)
    precondition(DisplayManager.displayIDs { _, ids, count in
        count?.pointee = 0
        return ids == nil ? .success : .failure
    } == nil)
    precondition(DisplayManager.displayIDs { _, _, count in
        count?.pointee = 0
        return .success
    } == [])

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
