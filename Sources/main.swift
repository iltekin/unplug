import AppKit
import CoreGraphics
import IOKit
import IOKit.graphics
import OSLog
import ServiceManagement

let repositoryURL = URL(string: "https://github.com/iltekin/unplug")!

// Private CoreGraphics/SkyLight API: BetterDisplay'in "disconnect" özelliğinin kullandığı çağrı.
// Ekranı yazılımsal olarak bağlantıdan koparır; monitöre giden sinyal kesilir.
@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

// Kapatılmış ekranlar CGGetOnlineDisplayList'ten düşer; bu liste onları da içerir.
@_silgen_name("CGSGetDisplayList")
func CGSGetDisplayList(_ maxCount: UInt32, _ displays: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>) -> CGError

struct Display {
    let id: CGDirectDisplayID
    let name: String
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
    var name: String? = nil

    func matches(vendor: UInt32, model: UInt32) -> Bool {
        self.vendor == vendor && (product == nil || product == model)
    }

    // Menüde ad bulmak için üretici yeterli olabilir. Kapatmadan önce modeli de doğrula.
    func confirms(_ display: Display) -> Bool {
        vendor == display.vendor && product == display.model
    }
}

enum DisplayChangeError: LocalizedError {
    case unavailable, changed, asleep, mirrored, builtin, lastDisplay, configuration

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return NSLocalizedString("Can't verify displays. Reopen the menu.", comment: "Display enumeration failed")
        case .changed:
            return NSLocalizedString("Displays changed. Reopen the menu.", comment: "Stale display switch")
        case .asleep:
            return NSLocalizedString("Wake the displays to make changes.", comment: "Display sleep")
        case .mirrored:
            return NSLocalizedString("This display mirrors another display.", comment: "Mirror switch tooltip")
        case .builtin:
            return NSLocalizedString("The built-in display can't be turned off", comment: "Built-in protection")
        case .lastDisplay:
            return NSLocalizedString("The last active display can't be turned off", comment: "Locked switch tooltip")
        case .configuration:
            return NSLocalizedString("Couldn't switch the display. Try again.", comment: "Configuration failed")
        }
    }
}

struct DisplaySnapshot {
    let displays: [Display]
    let activeIDs: Set<CGDirectDisplayID>
    let hardware: [AttachedHardware]
    let lidClosed: Bool?

    private func isAttached(_ display: Display) -> Bool {
        guard display.id != 0, display.vendor != 0 else { return false }
        if display.builtin { return lidClosed == false }
        return hardware.contains { $0.confirms(display) }
    }

    private func isIndependentOutput(_ display: Display) -> Bool {
        display.online && display.active && activeIDs.contains(display.id)
            && !display.asleep && display.mirrorSource == nil
    }

    var hasUsableDisplay: Bool {
        displays.contains { isIndependentOutput($0) && isAttached($0) }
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

    func changeRefusal(for target: Display) -> DisplayChangeError? {
        if isSleeping { return .asleep }
        if target.mirrorSource != nil { return .mirrored }
        if !target.isOn { return canRestore(target) ? nil : .unavailable }
        guard !target.builtin else { return .builtin }
        guard isIndependentOutput(target), target.vendor != 0,
              let connection = hardware.firstIndex(where: { $0.confirms(target) }) else { return .changed }

        let hasAlternative = displays.contains { other in
            guard other.id != target.id, isIndependentOutput(other),
                  other.vendor != 0 else { return false }
            if other.builtin { return lidClosed == false }
            // Aynı model iki monitör için tek bir kablo bağlantısını iki kez sayma.
            return hardware.indices.contains { $0 != connection && hardware[$0].confirms(other) }
        }
        return hasAlternative ? nil : .lastDisplay
    }
}

final class DisplayManager {
    private let readSnapshot: () -> DisplaySnapshot?
    private let configure: (CGDirectDisplayID, Bool) -> Bool
    private let waitForRefresh: @MainActor () async -> Void
    private let log: Logger

    init(readSnapshot: @escaping () -> DisplaySnapshot? = DisplayManager.systemSnapshot,
         configure: @escaping (CGDirectDisplayID, Bool) -> Bool = DisplayManager.configureDisplay,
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

    private static func systemSnapshot() -> DisplaySnapshot? {
        let cachedNames = knownNames
        var names = cachedNames
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                names[String(id)] = screen.localizedName
            }
        }
        if names != cachedNames { knownNames = names }

        guard let online = displayIDs(CGGetOnlineDisplayList), let all = allDisplayIDs(),
              let hardware = attachedHardware(), let active = displayIDs(CGGetActiveDisplayList) else { return nil }
        let onlineIDs = Set(online)
        let activeIDs = Set(active)
        guard activeIDs.isSubset(of: onlineIDs) else { return nil }
        let ids = onlineIDs.union(all)

        // Kapalı ekran fişi çekilince de sistem listesinde kalır; kabloyla bağlı olmayanları gösterme.
        let displays = ids.compactMap { id -> Display? in
            // Açık/kapalı durumu her zaman sistemden: macOS ekranı kendisi de geri açabilir
            // (örneğin fişi çekilip yeniden takılınca).
            let online = onlineIDs.contains(id)
            let active = CGDisplayIsActive(id) != 0
            let asleep = CGDisplayIsAsleep(id) != 0
            let source = CGDisplayMirrorsDisplay(id)
            let builtin = CGDisplayIsBuiltin(id) != 0
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let attached = hardware.first { $0.matches(vendor: vendor, model: model) }
            guard online || active || builtin || attached != nil else { return nil }
            let name = names[String(id)] ?? attached?.name ?? String(format: NSLocalizedString("Display %u", comment: "Fallback display name"), id)
            return Display(id: id, name: name, online: online, active: active, asleep: asleep,
                           mirrorSource: source == kCGNullDirectDisplay ? nil : source, builtin: builtin,
                           vendor: vendor, model: model, serial: CGDisplaySerialNumber(id))
        }
        .sorted { ($0.builtin ? 0 : 1, $0.name) < ($1.builtin ? 0 : 1, $1.name) }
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

    /// Kapalılar dahil tüm ekranlar; üretici kimliği olmayan boş yer tutucular atlanır.
    private static func allDisplayIDs() -> [CGDirectDisplayID]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGSGetDisplayList(UInt32(ids.count), &ids, &count) == .success, count < ids.count else { return nil }
        return ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) != 0 }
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
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                if let attributes = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                   let product = attributes["ProductAttributes"] as? [String: Any],
                   let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value {
                    connections.append(AttachedHardware(vendor: vendor, product: (product["ProductID"] as? NSNumber)?.uint32Value,
                                                        name: product["ProductName"] as? String))
                } else if serviceClass == "IODisplayConnect",
                          let info = IODisplayCreateInfoDictionary(service, 0)?.takeRetainedValue() as? [String: Any],
                          let vendor = (info[kDisplayVendorID] as? NSNumber)?.uint32Value {
                    connections.append(AttachedHardware(vendor: vendor, product: (info[kDisplayProductID] as? NSNumber)?.uint32Value))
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

    /// Zamanlayıcı ve ekran değişikliği bildirimleri aynı kurtarmayı tekrar başlatmasın.
    @MainActor
    func restoreIfNoActiveDisplay(atLaunch: Bool = false) async {
        guard !recovering else { return }
        recovering = true
        defer { recovering = false }

        guard var state = await recoverySnapshot() else { return }
        if state.hasUsableDisplay {
            recoveryAttempts.removeAll()
            // Eski bir sürümde kapatılmış dahili ekranı açılışta geri aç.
            if atLaunch, !state.shouldDeferRecovery,
               let panel = state.displays.first(where: { $0.builtin && state.canRestore($0) }) {
                _ = enableForRecovery(panel.id)
            }
            return
        }
        guard !state.shouldDeferRecovery else { return }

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
            guard let current = await recoverySnapshot() else { return }
            if current.hasUsableDisplay {
                recoveryAttempts.removeAll()
                log.notice("Usable display confirmed after trying \(id)")
                return
            }
            guard !current.shouldDeferRecovery else { return }
            state = current
        }
    }

    private static func isLidClosed() -> Bool? {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else { return nil }
        defer { IOObjectRelease(rootDomain) }
        return IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    private static func configureDisplay(_ id: CGDirectDisplayID, _ enabled: Bool) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGSConfigureDisplayEnabled(config, id, enabled) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        // forSession: oturum kapanınca/yeniden başlatınca ekranlar kendiliğinden geri gelir.
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}

/// Menü pencereleri hiçbir zaman "key" olmadığı için NSSwitch orada hep pasif (gri) çizilir.
/// Bu yüzden açıkken yeşil görünen kendi anahtarımızı çiziyoruz.
final class ToggleSwitch: NSControl {
    var state: NSControl.StateValue = .off { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 42, height: 24) }
    // Menünün buzlu arka planı rengi soldurmasın.
    override var allowsVibrancy: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let isOn = state == .on
        let track = bounds.insetBy(dx: 1, dy: 1)
        let trackPath = NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2)
        (isOn ? NSColor.systemGreen : NSColor.tertiaryLabelColor).setFill()
        trackPath.fill()

        let knobSize = track.height - 4
        let knobX = isOn ? track.maxX - knobSize - 2 : track.minX + 2
        let knob = NSRect(x: knobX, y: track.minY + 2, width: knobSize, height: knobSize)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 1.5
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        state = state == .on ? .off : .on
        sendAction(action, to: target)
    }
}

/// Menüde tek bir monitör satırı: solda ad, sağda açma/kapama anahtarı.
final class DisplayRowView: NSView {
    let display: Display
    let toggle = ToggleSwitch()
    private let label: NSTextField
    var onChange: ((DisplayRowView) -> Void)?

    init(display: Display) {
        self.display = display
        label = NSTextField(labelWithString: display.name)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 32))

        let icon = NSImageView(image: NSImage(
            systemSymbolName: display.builtin ? "laptopcomputer" : "display",
            accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        toggle.state = display.isOn ? .on : .off
        toggle.target = self
        toggle.action = #selector(switchChanged)

        for view in [icon, label, toggle] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func switchChanged() { onChange?(self) }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let manager: DisplayManager
    private let scheduleRefresh: (DispatchWorkItem) -> Void
    private weak var openMenu: NSMenu?
    private var statusItem: NSStatusItem!
    private var appNapBlocker: NSObjectProtocol?

    init(manager: DisplayManager = DisplayManager(),
         scheduleRefresh: @escaping (DispatchWorkItem) -> Void = {
             DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: $0)
         }) {
        self.manager = manager
        self.scheduleRefresh = scheduleRefresh
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: NSLocalizedString("Displays", comment: "Menu header"))
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // Fiş çekme/takma gibi her ekran değişikliğinde ekransız kalıp kalmadığımızı kontrol et.
        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
            Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue().scheduleSafetyCheck()
        }, Unmanaged.passUnretained(self).toOpaque())
        observeWake(in: NSWorkspace.shared.notificationCenter)
        // Değişiklik bildirimi kaçarsa kullanıcı ekransız kalmasın diye ayrıca düzenli kontrol.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.manager.restoreIfNoActiveDisplay() }
        }
        // Penceresiz arka plan uygulaması App Nap'e girip bu kontrolü geciktirmesin.
        appNapBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Turns a display back on if none is left")
        Task { await manager.restoreIfNoActiveDisplay(atLaunch: true) }

        // Bilgisayar her açıldığında Unplug da açılsın.
        if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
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

    func observeWake(in center: NotificationCenter) {
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(scheduleSafetyCheck), name: name, object: nil)
        }
    }

    /// Değişiklikler art arda geldiği için sistem durulunca tek sefer kontrol eder.
    @objc func scheduleSafetyCheck() {
        safetyCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            if let menu = self?.openMenu { self?.populateMenu(menu) }
            Task { @MainActor in await self?.manager.restoreIfNoActiveDisplay() }
        }
        safetyCheck = work
        scheduleRefresh(work)
    }

    func menuWillOpen(_ menu: NSMenu) { openMenu = menu }
    func menuDidClose(_ menu: NSMenu) { openMenu = nil }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func populateMenu(_ menu: NSMenu, error: Error? = nil, retry: Bool = true) {
        menu.removeAllItems()
        let state = manager.snapshot()
        let title = error?.localizedDescription ?? (state == nil ? DisplayChangeError.unavailable.localizedDescription
            : NSLocalizedString("Displays", comment: "Menu header"))
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if state == nil && retry {
            scheduleRefresh(DispatchWorkItem { [weak self, weak menu, weak header] in
                guard let menu, let header, menu.items.first === header else { return }
                self?.populateMenu(menu, retry: false)
            })
        }

        // Dahili ekran menüden kapatılamaz.
        let displays = state?.displays.filter { !$0.builtin } ?? []
        if state != nil && displays.isEmpty {
            let text = NSLocalizedString("No external displays", comment: "Empty menu state")
            let empty = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        for display in displays {
            let row = DisplayRowView(display: display)
            if let refusal = state?.changeRefusal(for: display) {
                row.toggle.isEnabled = false
                row.toolTip = refusal.localizedDescription
            }
            row.onChange = { [weak self, weak menu] row in
                guard let menu else { return }
                self?.switchChanged(row, in: menu)
            }
            let item = NSMenuItem()
            item.view = row
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let about = NSMenuItem(title: NSLocalizedString("About", comment: "About menu item"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        about.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: NSLocalizedString("Quit", comment: "Quit menu item"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func switchChanged(_ row: DisplayRowView, in menu: NSMenu) {
        do {
            try manager.setEnabled(row.display, row.toggle.state == .on)
            menu.cancelTracking()
        } catch {
            row.toggle.state = row.display.isOn ? .on : .off
            populateMenu(menu, error: error)
        }
    }
}

#if TESTING
await runDisplayTests()
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
