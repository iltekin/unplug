import AppKit
import CoreGraphics
import Darwin
import IOKit
import IOKit.graphics
import OSLog
import ServiceManagement

let repositoryURL = URL(string: "https://github.com/iltekin/unplug")!

// A disconnected display disappears from the public online list. Only offer
// switching if we can both find it again and enable it.
struct PrivateDisplayAPI {
    typealias GetDisplayList = @convention(c) (
        UInt32, UnsafeMutablePointer<CGDirectDisplayID>, UnsafeMutablePointer<UInt32>
    ) -> CGError
    typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> CGError

    private let getDisplayList: GetDisplayList
    private let configureEnabled: ConfigureEnabled

    static let system: PrivateDisplayAPI? = {
        // Search the process's already linked frameworks, including CoreGraphics.
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        return PrivateDisplayAPI { dlsym(handle, $0) }
    }()

    init?(lookup: (String) -> UnsafeMutableRawPointer?) {
        guard let list = lookup("CGSGetDisplayList"),
              let configure = lookup("CGSConfigureDisplayEnabled") else { return nil }
        getDisplayList = unsafeBitCast(list, to: GetDisplayList.self)
        configureEnabled = unsafeBitCast(configure, to: ConfigureEnabled.self)
    }

    func allDisplayIDs() -> [CGDirectDisplayID]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard getDisplayList(UInt32(ids.count), &ids, &count) == .success, count < ids.count else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    func configure(_ id: CGDirectDisplayID, _ enabled: Bool,
                   begin: (UnsafeMutablePointer<CGDisplayConfigRef?>) -> CGError = CGBeginDisplayConfiguration,
                   cancel: (CGDisplayConfigRef) -> CGError = CGCancelDisplayConfiguration,
                   complete: (CGDisplayConfigRef, CGConfigureOption) -> CGError = CGCompleteDisplayConfiguration) -> Bool {
        var config: CGDisplayConfigRef?
        guard begin(&config) == .success, let config else { return false }
        guard configureEnabled(config, id, enabled) == .success else {
            _ = cancel(config)
            return false
        }
        // Completion consumes the configuration even when the commit fails.
        return complete(config, .forSession) == .success
    }
}

struct Display {
    let id: CGDirectDisplayID
    var name: String
    let online: Bool
    let active: Bool
    let asleep: Bool
    let mirrorSource: CGDirectDisplayID?
    let builtin: Bool
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32

    // Uyuyan ekran ve donanım aynasının ikincil ekranı çizime kapalıyken de açıktır.
    var isOn: Bool { online || active || asleep || mirrorSource != nil }

    func isSameDevice(as other: Display) -> Bool {
        id == other.id && builtin == other.builtin && vendor == other.vendor
            && model == other.model && serial == other.serial
    }
}

struct AttachedHardware {
    let vendor: UInt32
    let product: UInt32?
    var serial: UInt32 = 0
    var name: String? = nil

    private struct Model: Hashable {
        let vendor: UInt32
        let product: UInt32
    }

    static func match(_ displays: [Display], to hardware: [AttachedHardware]) -> [CGDirectDisplayID: AttachedHardware] {
        let candidates = displays.filter { $0.id != 0 && $0.vendor != 0 && $0.model != 0 }
        let groups = Dictionary(grouping: candidates) { Model(vendor: $0.vendor, product: $0.model) }
        var matches: [CGDirectDisplayID: AttachedHardware] = [:]
        for (model, group) in groups {
            // Ürün kimliği olmayan bir kayıt aynı üreticinin her modeline ait olabilir.
            var available = hardware.filter { $0.vendor == model.vendor && $0.product == model.product }

            // Her iki listede de benzersiz olan seri numaralarını önce ayır.
            let bySerial = Dictionary(grouping: group, by: \.serial)
            for (serial, screens) in bySerial where serial != 0 && screens.count == 1 {
                let indices = available.indices.filter { available[$0].serial == serial }
                if indices.count == 1 {
                    matches[screens[0].id] = available.remove(at: indices[0])
                }
            }

            // Eksik/tekrarlanan seri numaralarında eski bir kimliği ayırt edemeyiz.
            // Kalan grubun tamamı bire bir eşleşmedikçe hiçbirini doğrulama.
            let remaining = group.filter { matches[$0.id] == nil }
            guard remaining.count == available.count else { continue }
            var tentative: [CGDirectDisplayID: AttachedHardware] = [:]
            // Seri numarası bilinmeyen ekranlar en son, boşta kalan bağlantıları alır.
            for display in remaining.sorted(by: { $0.serial > $1.serial }) {
                guard let index = available.firstIndex(where: { $0.serial == display.serial })
                        ?? available.firstIndex(where: { $0.serial == 0 || display.serial == 0 }) else { break }
                tentative[display.id] = available.remove(at: index)
            }
            if tentative.count == remaining.count {
                matches.merge(tentative) { current, _ in current }
            }
        }
        return matches
    }
}

enum DisplayChangeError: LocalizedError {
    case unavailable, changed, asleep, mirrored, builtin, lastDisplay, configuration

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return NSLocalizedString("Can't verify displays. Reopen the menu.", comment: "Display enumeration failed")
        case .changed:
            return NSLocalizedString("Displays changed. Reopen the menu.", comment: "Stale display action")
        case .asleep:
            return NSLocalizedString("Wake the displays to make changes.", comment: "Display sleep")
        case .mirrored:
            return NSLocalizedString("This display mirrors another display.", comment: "Mirrored display restriction")
        case .builtin:
            return NSLocalizedString("The built-in display can't be turned off", comment: "Built-in protection")
        case .lastDisplay:
            return NSLocalizedString("The last active display can't be turned off", comment: "Last display restriction")
        case .configuration:
            return NSLocalizedString("Couldn't switch the display. Try again.", comment: "Configuration failed")
        }
    }
}

struct DisplaySnapshot {
    let displays: [Display]
    let activeIDs: Set<CGDirectDisplayID>
    private let connections: [CGDirectDisplayID: AttachedHardware]
    let lidClosed: Bool?

    init(displays: [Display], activeIDs: Set<CGDirectDisplayID>, hardware: [AttachedHardware], lidClosed: Bool?) {
        self.displays = displays
        self.activeIDs = activeIDs
        self.connections = AttachedHardware.match(displays, to: hardware)
        self.lidClosed = lidClosed
    }

    var menuDisplays: [Display] {
        var external = displays.filter { !$0.builtin && isAttached($0) }
        for i in external.indices where external[i].name.isEmpty {
            let id = external[i].id
            external[i].name = connections[id]?.name
                ?? String(format: NSLocalizedString("Display %u", comment: "Fallback display name"), id)
        }
        // Yeniden bağlanınca ekran kimliği değişse de seri numarası sıralamayı korur.
        external.sort { ($0.name, $0.serial, $0.id) < ($1.name, $1.serial, $1.id) }
        let groups = Dictionary(grouping: external.indices) { external[$0].name }
        for indices in groups.values where indices.count > 1 {
            for (offset, i) in indices.enumerated() {
                external[i].name = "\(offset + 1) · \(external[i].name)"
            }
        }
        return external
    }

    private func isAttached(_ display: Display) -> Bool {
        guard display.id != 0, display.vendor != 0 else { return false }
        if display.builtin { return lidClosed == false }
        return connections[display.id] != nil
    }

    private func isUsable(_ display: Display) -> Bool {
        isAttached(display) && display.online && display.active && activeIDs.contains(display.id)
            && !display.asleep && display.mirrorSource == nil
    }

    var hasUsableDisplay: Bool {
        displays.contains(where: isUsable)
    }

    private var isSleeping: Bool {
        displays.contains { $0.asleep && !($0.builtin && lidClosed == true) }
    }

    // Çizilebilir ekran yokken bile uyku veya aynalama sırasında yedek ekranı açma.
    var shouldDeferRecovery: Bool {
        displays.contains { display in
            if display.builtin && lidClosed == true { return false }
            return display.asleep || display.mirrorSource != nil || (display.online && !display.active)
        }
    }

    func canRestore(_ display: Display) -> Bool {
        !display.isOn && !activeIDs.contains(display.id) && isAttached(display)
    }

    var hasRestorableDisplay: Bool {
        displays.contains(where: canRestore)
    }

    // CoreGraphics ve IOKit bir değişikliği farklı zamanlarda görebilir.
    func needsRetry(after toggle: Display?) -> Bool {
        !hasUsableDisplay || displays.contains { display in
            if let toggle, display.isSameDevice(as: toggle), display.isOn == toggle.isOn { return true }
            if display.builtin && lidClosed == true { return false }
            return display.active != activeIDs.contains(display.id)
                || (display.active && !isAttached(display))
                || (display.online && !display.active && display.mirrorSource == nil)
        }
    }

    func changeRefusal(for target: Display) -> DisplayChangeError? {
        if isSleeping { return .asleep }
        if target.mirrorSource != nil { return .mirrored }
        if !target.isOn { return canRestore(target) ? nil : .unavailable }
        guard !target.builtin else { return .builtin }
        guard isUsable(target) else { return .changed }

        let hasAlternative = displays.contains { $0.id != target.id && isUsable($0) }
        return hasAlternative ? nil : .lastDisplay
    }
}

final class DisplayManager {
    private let readSnapshot: () -> DisplaySnapshot?
    private let configure: (CGDirectDisplayID, Bool) -> Bool
    private let waitForRefresh: @MainActor () async -> Void
    private let log: Logger

    convenience init?(api: PrivateDisplayAPI? = PrivateDisplayAPI.system) {
        guard let api else { return nil }
        self.init(readSnapshot: { DisplayManager.systemSnapshot(api) },
                  configure: { api.configure($0, $1) })
    }

    init(readSnapshot: @escaping () -> DisplaySnapshot?,
         configure: @escaping (CGDirectDisplayID, Bool) -> Bool,
         waitForRefresh: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) },
         log: Logger = Logger(subsystem: "com.iltekin.Unplug", category: "safety")) {
        self.readSnapshot = readSnapshot
        self.configure = configure
        self.waitForRefresh = waitForRefresh
        self.log = log
    }

    func snapshot() -> DisplaySnapshot? { readSnapshot() }

    func setEnabled(_ display: Display, _ enabled: Bool) throws {
        guard let state = readSnapshot() else { throw DisplayChangeError.unavailable }
        guard let current = state.displays.first(where: { $0.isSameDevice(as: display) }),
              current.isOn == display.isOn, current.isOn != enabled else { throw DisplayChangeError.changed }
        if let refusal = state.changeRefusal(for: current) { throw refusal }
        guard configure(current.id, enabled) else { throw DisplayChangeError.configuration }
    }

    private static let namesKey = "displayNames"          // [String(id): name]

    /// Kapalı ekranın adı sistemden okunamadığı için açıkken görülen adlar saklanır.
    private static var knownNames: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: namesKey) }
    }

    private static func systemSnapshot(_ api: PrivateDisplayAPI) -> DisplaySnapshot? {
        let cachedNames = knownNames
        var names = cachedNames
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                names[String(id)] = screen.localizedName
            }
        }
        if names != cachedNames { knownNames = names }

        guard let online = displayIDs(CGGetOnlineDisplayList), let all = api.allDisplayIDs(),
              let hardware = attachedHardware(), let active = displayIDs(CGGetActiveDisplayList) else { return nil }
        let onlineIDs = Set(online)
        let activeIDs = Set(active)
        // A screen missing from the private list might be impossible to find once offline.
        guard activeIDs.isSubset(of: onlineIDs), onlineIDs.isSubset(of: all) else { return nil }
        let ids = onlineIDs.union(all.filter { CGDisplayVendorNumber($0) != 0 })

        // Fişi çekilen ekranın kimliği listede kalabilir. Tüm kimlikleri birlikte eşleştir.
        let displays = ids.map { id in
            // Açık/kapalı durumu her zaman sistemden: macOS ekranı kendisi de geri açabilir
            // (örneğin fişi çekilip yeniden takılınca).
            let online = onlineIDs.contains(id)
            let active = CGDisplayIsActive(id) != 0
            let asleep = CGDisplayIsAsleep(id) != 0
            let source = CGDisplayMirrorsDisplay(id)
            let builtin = CGDisplayIsBuiltin(id) != 0
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            return Display(id: id, name: names[String(id)] ?? "", online: online, active: active, asleep: asleep,
                           mirrorSource: source == kCGNullDirectDisplay ? nil : source, builtin: builtin,
                           vendor: vendor, model: model, serial: CGDisplaySerialNumber(id))
        }
        return DisplaySnapshot(displays: displays, activeIDs: activeIDs,
                               hardware: hardware, lidClosed: isLidClosed())
    }

    static func displayIDs(
        _ list: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard list(0, nil, &count) == .success, count < UInt32.max else { return nil }
        // İki çağrı arasında liste büyürse kesilmiş sonucu da fark edebilmek için fazladan bir yer ayır.
        let capacity = count + 1
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
        guard list(capacity, &ids, &count) == .success, count == capacity - 1 else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    /// Kabloyla bağlı ekranların üretici/model kimlikleri. Apple Silicon'da her ekran çıkışının
    /// bir framebuffer'ı vardır ve yalnızca bağlı bir ekran varken "DisplayAttributes" taşır;
    /// Intel Mac'lerde bağlı her ekran için bir IODisplayConnect bulunur.
    private static func attachedHardware() -> [AttachedHardware]? {
        var result: [AttachedHardware] = []
        for serviceClass in ["IOMobileFramebuffer", "IODisplayConnect"] {
            var connections: [AttachedHardware] = []
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass), &iterator) == KERN_SUCCESS else { return nil }
            // Eşleşen servis yoksa başarılı sorgu boş bir tanıtıcı döndürebilir.
            guard iterator != 0 else { continue }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                if let attributes = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                   let product = attributes["ProductAttributes"] as? [String: Any],
                   let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value {
                    connections.append(AttachedHardware(vendor: vendor, product: (product["ProductID"] as? NSNumber)?.uint32Value,
                                                        serial: (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0,
                                                        name: product["ProductName"] as? String))
                } else if serviceClass == "IODisplayConnect",
                          let info = IODisplayCreateInfoDictionary(service, 0)?.takeRetainedValue() as? [String: Any],
                          let vendor = (info[kDisplayVendorID] as? NSNumber)?.uint32Value {
                    connections.append(AttachedHardware(vendor: vendor, product: (info[kDisplayProductID] as? NSNumber)?.uint32Value,
                                                        serial: (info[kDisplaySerialNumber] as? NSNumber)?.uint32Value ?? 0))
                }
            }
            guard IOIteratorIsValid(iterator) != 0 else { return nil }
            // Aynı fiziksel ekranı iki farklı servis sınıfından sayma.
            result += connections.filter { device in
                !result.contains { $0.vendor == device.vendor && $0.product == device.product }
            }
        }
        return result
    }

    private var recovering = false
    private var recoveryAttempts: [CGDirectDisplayID: (display: Display, count: Int)] = [:]

    private func enableForRecovery(_ id: CGDirectDisplayID) -> Bool {
        let accepted = configure(id, true)
        log.notice("Enable display \(id): \(accepted ? "accepted" : "failed", privacy: .public)")
        return accepted
    }

    // Başarısız sorgu boş ekran listesi değildir. Bir kez yeniden oku.
    @MainActor
    private func recoverySnapshot() async -> DisplaySnapshot? {
        if let state = readSnapshot() { return state }
        await waitForRefresh()
        return readSnapshot()
    }

    /// Doğrulamada kullanılan son durumu menüyle paylaş.
    @MainActor
    @discardableResult
    func restoreIfNoActiveDisplay(atLaunch: Bool = false) async -> DisplaySnapshot? {
        guard !recovering else { return nil }
        recovering = true
        defer { recovering = false }

        guard var state = await recoverySnapshot() else { return nil }
        if state.hasUsableDisplay {
            recoveryAttempts.removeAll()
            // Eski bir sürümde kapatılmış dahili ekranı açılışta geri aç.
            if atLaunch, !state.shouldDeferRecovery,
               let panel = state.displays.first(where: { $0.builtin && state.canRestore($0) }) {
                if enableForRecovery(panel.id) { await waitForRefresh() }
                return await recoverySnapshot()
            }
            return state
        }
        guard !state.shouldDeferRecovery else { return state }

        // Yalnızca güncel listede doğrulanan ekranları dene. Kaydedilmiş kimlik eski olabilir.
        // Ekran geri gelene veya bağlantı değişene kadar her adaya en fazla iki şans ver.
        let candidates = state.displays.filter(state.canRestore)
            .sorted { ($0.builtin ? 0 : 1, $0.id) < ($1.builtin ? 0 : 1, $1.id) }
        recoveryAttempts = recoveryAttempts.filter { _, attempt in
            candidates.contains { $0.isSameDevice(as: attempt.display) }
        }
        for candidate in candidates {
            let id = candidate.id
            let attempts = recoveryAttempts[id]?.count ?? 0
            guard attempts < 2,
                  state.displays.contains(where: { $0.isSameDevice(as: candidate) && state.canRestore($0) })
            else { continue }
            recoveryAttempts[id] = (candidate, attempts + 1)

            // Başarılı yapılandırma henüz görüntü geldiği anlamına gelmez.
            if enableForRecovery(id) { await waitForRefresh() }
            guard let current = await recoverySnapshot() else { return nil }
            if current.hasUsableDisplay {
                recoveryAttempts.removeAll()
                log.notice("Usable display confirmed after trying \(id)")
                return current
            }
            guard !current.shouldDeferRecovery else { return current }
            state = current
        }
        return state
    }

    private static func isLidClosed() -> Bool? {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else { return nil }
        defer { IOObjectRelease(rootDomain) }
        return IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }
}

protocol LoginService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginService {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let manager: DisplayManager?
    private let loginService: LoginService
    private let presentLoginAlert: @MainActor (NSAlert) -> Void
    private let scheduleRefresh: (DispatchWorkItem) -> Void
    private weak var openMenu: NSMenu?
    private var pendingMenuError: Error?
    private var statusItem: NSStatusItem!

    init(manager: DisplayManager? = DisplayManager(),
         loginService: LoginService = SMAppService.mainApp,
         presentLoginAlert: @escaping @MainActor (NSAlert) -> Void = { alert in
             NSApp.activate(ignoringOtherApps: true)
             if alert.runModal() == .alertFirstButtonReturn {
                 SMAppService.openSystemSettingsLoginItems()
             }
         },
         scheduleRefresh: @escaping (DispatchWorkItem) -> Void = {
             DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: $0)
         }) {
        self.manager = manager
        self.loginService = loginService
        self.presentLoginAlert = presentLoginAlert
        self.scheduleRefresh = scheduleRefresh
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: NSLocalizedString("Displays", comment: "Menu header"))
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        guard manager != nil else { return }
        // Fiş çekme/takma gibi her ekran değişikliğinde ekransız kalıp kalmadığımızı kontrol et.
        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async { delegate.scheduleSafetyCheck() }
        }, Unmanaged.passUnretained(self).toOpaque())
        observeWake(in: NSWorkspace.shared.notificationCenter)
        observeScreenChanges(in: .default)
        scheduleLaunchCheck()
    }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(
            string: NSLocalizedString("Turn displays on and off from the menu bar.", comment: "About panel description") + "\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        credits.append(NSAttributedString(
            string: repositoryURL.absoluteString,
            attributes: [.font: NSFont.systemFont(ofSize: 11), .link: repositoryURL]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))

        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    private var safetyCheck: DispatchWorkItem?
    private(set) var verification: Task<Void, Never>?
    private(set) var fallback: Timer?
    private var launchPending = false
    private var toggled: Display?
    private var checkAgain = false

    func scheduleLaunchCheck() {
        launchPending = true
        scheduleSafetyCheck()
    }

    func observeScreenChanges(in center: NotificationCenter) {
        center.addObserver(self, selector: #selector(scheduleSafetyCheck),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func observeWake(in center: NotificationCenter) {
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(scheduleSafetyCheck), name: name, object: nil)
        }
    }

    /// Değişiklikler art arda geldiği için sistem durulunca tek sefer kontrol eder.
    @objc func scheduleSafetyCheck() {
        guard manager != nil else { return }
        fallback?.invalidate()
        fallback = nil
        if verification != nil {
            checkAgain = true
            return
        }
        enqueueCheck(retries: 2)
    }

    private func enqueueCheck(retries: Int) {
        safetyCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            safetyCheck = nil
            verification = Task { await self.verifyDisplays(retries: retries) }
        }
        safetyCheck = work
        scheduleRefresh(work)
    }

    private func verifyDisplays(retries: Int) async {
        let process = ProcessInfo.processInfo
        let activity = process.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                             reason: "Verify display availability")
        defer {
            process.endActivity(activity)
            verification = nil
        }
        let state = await manager?.restoreIfNoActiveDisplay(atLaunch: launchPending)
        if state != nil || retries == 0 { launchPending = false }
        if let menu = openMenu { populateMenu(menu, state: state, retry: false) }

        // Kurtarma sürerken gelen bildirimleri kaybetme.
        if checkAgain {
            checkAgain = false
            enqueueCheck(retries: 2)
            return
        }
        let unsettled = state?.needsRetry(after: toggled) ?? true
        if retries > 0 && unsettled {
            enqueueCheck(retries: retries - 1)
            return
        }
        toggled = nil
        // Etkin görünen ekranın kablosu sessizce çekilirse kapalı ekranı kurtar.
        if unsettled || state?.hasRestorableDisplay == true {
            fallback = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.fallback = nil
                    self?.enqueueCheck(retries: 0)
                }
            }
            fallback?.tolerance = 10
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        pendingMenuError = nil
    }

    func menuDidClose(_ menu: NSMenu) { openMenu = nil }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu, state: manager?.snapshot(), error: pendingMenuError)
    }

    private func populateMenu(_ menu: NSMenu, state: DisplaySnapshot?, error: Error? = nil, retry: Bool = true) {
        // AppKit must not re-enable a protected display just because it has an action.
        menu.autoenablesItems = false
        menu.removeAllItems()
        let title: String
        if manager == nil {
            title = NSLocalizedString("Unplug can't switch displays on this version of macOS.", comment: "Required display functions are missing")
        } else {
            title = error?.localizedDescription ?? (state == nil ? DisplayChangeError.unavailable.localizedDescription
                : NSLocalizedString("Displays", comment: "Menu header"))
        }
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if let manager, state == nil && retry {
            scheduleRefresh(DispatchWorkItem { [weak self, weak menu, weak header] in
                guard let self, let menu, let header, menu.items.first === header else { return }
                populateMenu(menu, state: manager.snapshot(), retry: false)
            })
        }

        // Dahili ekran menüden kapatılamaz.
        let displays = state?.menuDisplays ?? []
        if state != nil && displays.isEmpty {
            let text = NSLocalizedString("No external displays", comment: "Empty menu state")
            let empty = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        for display in displays {
            // Only checked items have an accessibility mark. Name the off state explicitly.
            let title = display.isOn ? display.name
                : String(format: NSLocalizedString("%@ (Off)", comment: "Disconnected display name"), display.name)
            let item = NSMenuItem(title: title, action: #selector(toggleDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = display
            item.state = display.isOn ? .on : .off
            menu.addItem(item)

            if let refusal = state?.changeRefusal(for: display) {
                let reason = refusal.localizedDescription
                item.isEnabled = false
                item.setAccessibilityLabel("\(title). \(reason)")
                if #available(macOS 14.4, *) {
                    item.subtitle = reason
                } else {
                    let explanation = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
                    explanation.indentationLevel = 1
                    explanation.isEnabled = false
                    menu.addItem(explanation)
                }
            }
        }

        menu.addItem(.separator())
        let login = NSMenuItem(title: "", action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        login.target = self
        updateLoginItem(login, status: loginService.status)
        menu.addItem(login)

        let about = NSMenuItem(title: NSLocalizedString("About", comment: "About menu item"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        about.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: NSLocalizedString("Quit", comment: "Quit menu item"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func updateLoginItem(_ item: NSMenuItem, status: SMAppService.Status) {
        item.representedObject = status
        item.state = status == .enabled ? .on : .off
        item.isEnabled = true
        switch status {
        // A fresh app can report .notFound until the user first registers it.
        case .enabled, .notRegistered, .notFound:
            item.title = NSLocalizedString("Launch at Login", comment: "Login item toggle")
        case .requiresApproval:
            item.title = NSLocalizedString("Launch at Login (Approval Required)…", comment: "Show approval instructions")
        @unknown default:
            item.title = NSLocalizedString("Launch at Login (Unavailable)", comment: "Login service unavailable")
            item.isEnabled = false
        }
    }

    @objc private func toggleLaunchAtLogin(_ item: NSMenuItem) {
        // A change in System Settings while the menu was open must never reverse the user's choice.
        let status = loginService.status
        guard item.isEnabled, item.representedObject as? SMAppService.Status == status else {
            updateLoginItem(item, status: status)
            return
        }

        var failure: Error?
        do {
            switch status {
            case .enabled: try loginService.unregister()
            case .notRegistered, .notFound: try loginService.register()
            case .requiresApproval: break
            @unknown default: return
            }
        } catch {
            failure = error
        }

        let current = loginService.status
        updateLoginItem(item, status: current)
        let changed = status == .enabled ? (current == .notRegistered || current == .notFound) : current == .enabled
        guard failure != nil || !changed else { return }

        let alert = NSAlert()
        if current == .requiresApproval {
            alert.messageText = NSLocalizedString("Launch at Login needs your approval", comment: "Login approval title")
            alert.informativeText = NSLocalizedString("To launch Unplug when you log in, allow it in Login Items in System Settings.", comment: "Login approval instructions")
        } else {
            alert.alertStyle = .warning
            alert.messageText = NSLocalizedString("Couldn't change Launch at Login", comment: "Login item error")
            alert.informativeText = failure?.localizedDescription
                ?? NSLocalizedString("Check Unplug in Login Items in System Settings.", comment: "Unconfirmed login item change")
        }
        alert.addButton(withTitle: NSLocalizedString("Open Login Items", comment: "Open System Settings"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Dismiss login alert"))
        presentLoginAlert(alert)
    }

    @objc private func toggleDisplay(_ item: NSMenuItem) {
        guard let manager, item.isEnabled, let menu = item.menu, let display = item.representedObject as? Display else { return }
        do {
            try manager.setEnabled(display, !display.isOn)
            toggled = display
            scheduleSafetyCheck()
        } catch {
            // Native menu actions close the menu. Keep the error for the next opening too.
            pendingMenuError = error
            populateMenu(menu, state: manager.snapshot(), error: error)
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: error.localizedDescription, .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
    }
}

#if TESTING
await runDisplayTests()
#else
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
