import AppKit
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

@main
enum MenuTests {
    @MainActor
    static func main() async {
        _ = NSApplication.shared
        testDisplayActions()
        testNativeMenu()
        testPrivateDisplayAPI()
        testLaunchAtLogin()
        await testIdenticalDisplays()
        await testMenuRefresh()
        await testVerification()
    }
}

@MainActor
private func testDisplayActions() {
    let a = display(1)
    let b = display(2)
    let builtin = display(3, builtin: true)
    let off = display(1, active: false)
    let fake = FakeDisplays()
    let manager = fake.manager

    // Exercise the real menu row and action without launching the app or registering login items.
    let delegate = DisplayMenu(manager: manager, loginService: FakeLoginService())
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
    fake.state = snapshot([a, b])
    delegate.menuNeedsUpdate(menu)
    precondition(menu.displayItems.allSatisfy { $0.state == .on && $0.isEnabled })
    print("Sleep, wake and mirror menu states passed")

    fake.state = snapshot([off, builtin])
    delegate.menuNeedsUpdate(menu)
    precondition(menu.displayItems.count == 1)
    let row = menu.displayItems[0]
    precondition(row.isEnabled && row.state == .off)
    menu.activate(row)
    precondition(fake.requests == [Request(id: a.id, enabled: true)])
    print("Allowed disconnects and re-enabling passed")
}

@MainActor
private func testPrivateDisplayAPI() {
    // A failed count or fill must not be interpreted as a successful empty active list.
    precondition(SystemDisplays.displayIDs { _, _, _ in .failure } == nil)
    precondition(SystemDisplays.displayIDs { _, ids, count in
        count?.pointee = 0
        return ids == nil ? .success : .failure
    } == nil)
    precondition(SystemDisplays.displayIDs { _, _, count in
        count?.pointee = 0
        return .success
    } == [])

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

    let turkish = CommandLine.arguments.last == "(tr)"
    let message = turkish ? "Unplug bu macOS sürümünde ekranları açıp kapatamıyor."
        : "Unplug can't switch displays on this version of macOS."
    for api in [resolve(nil, configure), resolve(list, nil), resolve(nil, nil)] {
        let manager = DisplayManager(api: api)
        precondition(api == nil && manager == nil)
        let delegate = DisplayMenu(manager: manager, loginService: FakeLoginService(),
                                   scheduleRefresh: { _ in fatalError("Unsupported system scheduled a retry") })
        precondition(delegate.checks == nil)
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
    func launch() -> DisplayMenu {
        DisplayMenu(manager: displays.manager, loginService: service, presentLoginAlert: { alerts.append($0) })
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
    let delegate = DisplayMenu(manager: fake.manager, loginService: FakeLoginService())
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
    let delegate = DisplayMenu(manager: fake.manager, loginService: FakeLoginService())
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
}

@MainActor
private func testMenuRefresh() async {
    let fake = FakeDisplays()
    var pending: [ScheduledRefresh] = []
    let delegate = DisplayMenu(manager: fake.manager, loginService: FakeLoginService(), scheduleRefresh: { pending.append($0) })
    let checks = delegate.checks!
    let center = NotificationCenter()
    checks.observeWake(in: center)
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
    await drainDisplayEvents()
    precondition(pending.count == 1)
    pending.removeFirst().perform()
    await checks.verification?.value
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
    var pending: [ScheduledRefresh] = []
    let delegate = DisplayMenu(manager: fake.manager, loginService: FakeLoginService(), scheduleRefresh: { pending.append($0) })
    let checks = delegate.checks!
    let center = NotificationCenter()
    checks.observeWake(in: center)
    checks.observeScreenChanges(in: center)
    let a = display(1)
    let b = display(2)
    let off = display(1, active: false)

    func advance(line: UInt = #line) async {
        await drainDisplayEvents()
        precondition(pending.filter { !$0.isCancelled }.count == 1, "Expected one check at line \(line)")
        let batch = pending
        pending.removeAll()
        for work in batch { work.perform() }
        await checks.verification?.value
        precondition(checks.verification == nil)
    }

    // A burst during launch preserves the one-time built-in panel fix.
    let panel = display(3, builtin: true, active: false)
    fake.state = snapshot([a, panel], lidClosed: false)
    fake.onWait = { [unowned fake] in
        fake.state = snapshot([a, display(3, builtin: true)], lidClosed: false)
    }
    checks.scheduleLaunchCheck()
    checks.scheduleSafetyCheck()
    await advance()
    fake.expectRecovery([3], waits: 1)
    precondition(pending.isEmpty && checks.fallback == nil)

    // Rapid disconnect/reconnect, with only the final topology worth reading.
    let start = fake.reads
    fake.state = snapshot([off])
    let screenChanged = NSApplication.didChangeScreenParametersNotification
    await Task.detached {
        let context = Unmanaged.passUnretained(checks).toOpaque()
        displayReconfigured(1, .beginConfigurationFlag, context)
        for _ in 0..<20 {
            displayReconfigured(1, .removeFlag, context)
            center.post(name: screenChanged, object: nil)
        }
    }.value
    await drainDisplayEvents()
    precondition(pending.count == 40 && fake.reads == start)
    fake.state = snapshot([a, b])
    await advance()
    precondition(fake.reads == start + 1 && pending.isEmpty && checks.fallback == nil)
    fake.expectRecovery([3], waits: 1)

    // Wake before the screens settle. Events during activation need one follow-up.
    fake.state = snapshot([display(2, active: false, online: true, asleep: true), off])
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    await advance()
    fake.expectRecovery([3], waits: 1)
    fake.state = snapshot([off])
    fake.onWait = { [unowned fake, unowned checks] in
        checks.scheduleSafetyCheck()
        checks.scheduleSafetyCheck()
        fake.state = snapshot([a])
    }
    await advance()
    fake.expectRecovery([3, 1], waits: 2)
    fake.state = snapshot([display(2, active: false)])
    fake.onWait = { [unowned fake] in fake.state = snapshot([b]) }
    await advance()
    fake.expectRecovery([3, 1, 2], waits: 3)
    precondition(pending.isEmpty && checks.fallback == nil)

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
    let timer = checks.fallback!
    precondition(timer.isValid && (55...60).contains(timer.fireDate.timeIntervalSinceNow) && timer.tolerance > 0)
    fake.state = snapshot([off, b], attached: [off])
    fake.onWait = { [unowned fake] in fake.state = snapshot([a]) }
    precondition(pending.isEmpty && fake.requests.count == 1)
    timer.fire()
    await advance()
    precondition(fake.requests.last == Request(id: a.id, enabled: true))
    precondition(!timer.isValid && checks.fallback == nil && pending.isEmpty)

    // A persistent outage exhausts both the device and verification budgets.
    fake.requests.removeAll()
    fake.onWait = nil
    fake.state = snapshot([off])
    checks.scheduleSafetyCheck()
    for _ in 0..<3 { await advance() }
    precondition(fake.requests.count == 2 && pending.isEmpty)
    let beforeFallback = fake.reads
    checks.fallback!.fire()
    await advance()
    precondition(fake.reads == beforeFallback + 1 && fake.requests.count == 2 && pending.isEmpty)
    let fallback = checks.fallback!
    fake.state = snapshot([a])
    center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    await advance()
    precondition(!fallback.isValid)
    precondition(checks.fallback == nil && pending.isEmpty)

    // The last hot-plug event leaves no usable output. The first enumeration fails.
    fake.requests.removeAll()
    fake.state = nil
    fake.onWait = { [unowned fake] in
        fake.state = fake.requests.isEmpty ? snapshot([off, b], attached: [off]) : snapshot([a])
    }
    for _ in 0..<10 { checks.scheduleSafetyCheck() }
    await advance()
    precondition(fake.requests == [Request(id: a.id, enabled: true)])
    precondition(checks.fallback == nil && pending.isEmpty)

    // Persistently failed reads must also return to idle between slow checks.
    fake.onWait = nil
    fake.state = nil
    let beforeFailure = fake.reads
    checks.scheduleSafetyCheck()
    for _ in 0..<3 { await advance() }
    precondition(fake.reads == beforeFailure + 6 && fake.requests.count == 1)
    precondition(pending.isEmpty && checks.fallback?.isValid == true)

    // A timer already in flight must not replace a newer check with a zero-retry pass.
    checks.fallback!.fire()
    checks.scheduleSafetyCheck()
    await advance()
    precondition(checks.fallback == nil && pending.count == 1)
    fake.state = snapshot([a])
    await advance()
    precondition(checks.fallback == nil && pending.isEmpty)
    print("Launch, hot-plug bursts, wake, toggle, missed callbacks and retry limits passed")
}
