import AppKit
import CoreGraphics
import IOKit
import IOKit.graphics
import OSLog
import ServiceManagement

let log = Logger(subsystem: "com.iltekin.Unplug", category: "safety")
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
    let active: Bool
    let builtin: Bool
}

final class DisplayManager {
    private let defaults = UserDefaults.standard
    private let namesKey = "displayNames"          // [String(id): name]
    private let disabledKey = "disabledDisplayUUIDs"  // [UUID] — kullanıcının kapattığı ekranlar
    private let identitiesKey = "disabledDisplayIdentities"  // [UUID: "üretici/model"]

    /// Kapatılan ekranın UUID'si ekran kapalıyken sistemden okunamıyor; kapatırken
    /// bilinen üretici/model kimliği ayrıca saklanır ki ekran kapatılmışken bile
    /// (tekrar yakma sırasında) hangi niyet kaydına ait olduğu bulunabilsin.
    private var disabledIdentities: [String: String] {
        get { defaults.dictionary(forKey: identitiesKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: identitiesKey) }
    }

    /// Bu uygulama çalışırken kapatılan ekranların kapalıyken bile bulunabilir kimliği.
    private var intentUUIDsByID: [CGDirectDisplayID: String] = [:]

    /// Kapalı ekranın adı sistemden okunamadığı için açıkken görülen adlar saklanır.
    private var knownNames: [String: String] {
        get { defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: namesKey) }
    }

    /// Kullanıcının (veya uygulamanın) bilerek kapattığı ekranların UUID'leri. Uyaklama
    /// ekranla yapılır; CGDirectDisplayID uykudan/uyanmadan ve yeniden takmadan sonra
    /// değişebildiği için güvenilmez. Yalnızca uyanmada kapalı durumu yeniden uygulamak
    /// için kullanılır; menüde gösterilen açık/kapalı durum her zaman sistemden okunur.
    private var disabledUUIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: disabledKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: disabledKey) }
    }

    private func uuidString(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid).map { $0 as String }
    }

    func displays() -> [Display] {
        var names = knownNames
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                names[String(id)] = screen.localizedName
            }
        }
        knownNames = names

        var ids = Set(onlineDisplayIDs()).union(allDisplayIDs())

        // Kapalı ekran fişi çekilince de sistem listesinde kalır; kabloyla bağlı olmayanları gösterme.
        let hardware = attachedHardware()
        ids = ids.filter { id in
            CGDisplayIsActive(id) != 0 || CGDisplayIsBuiltin(id) != 0 || hardware.contains { $0.matches(id) }
        }

        return ids.map { id in
            // Açık/kapalı durumu her zaman sistemden: macOS ekranı kendisi de geri açabilir
            // (örneğin fişi çekilip yeniden takılınca).
            let active = CGDisplayIsActive(id) != 0
            let name = names[String(id)] ?? hardware.first(where: { $0.matches(id) })?.name ?? String(format: NSLocalizedString("Display %u", comment: "Fallback display name"), id)
            return Display(id: id, name: name, active: active, builtin: CGDisplayIsBuiltin(id) != 0)
        }
        .sorted { ($0.builtin ? 0 : 1, $0.name) < ($1.builtin ? 0 : 1, $1.name) }
    }

    private func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Kapalılar dahil tüm ekranlar; üretici kimliği olmayan boş yer tutucular atlanır.
    private func allDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGSGetDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) != 0 }
    }

    private struct AttachedHardware {
        let vendor: UInt32
        let product: UInt32?
        var name: String? = nil

        func matches(_ id: CGDirectDisplayID) -> Bool {
            vendor == CGDisplayVendorNumber(id) && (product == nil || product == CGDisplayModelNumber(id))
        }
    }

    /// Kabloyla bağlı ekranların üretici/model kimlikleri. Apple Silicon'da her ekran çıkışının
    /// bir framebuffer'ı vardır ve yalnızca bağlı bir ekran varken "DisplayAttributes" taşır;
    /// Intel Mac'lerde bağlı her ekran için bir IODisplayConnect bulunur.
    private func attachedHardware() -> [AttachedHardware] {
        var result: [AttachedHardware] = []
        for serviceClass in ["IOMobileFramebuffer", "IODisplayConnect"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                if let attributes = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                   let product = attributes["ProductAttributes"] as? [String: Any],
                   let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value {
                    result.append(AttachedHardware(vendor: vendor, product: (product["ProductID"] as? NSNumber)?.uint32Value,
                                                   name: product["ProductName"] as? String))
                } else if serviceClass == "IODisplayConnect",
                          let info = IODisplayCreateInfoDictionary(service, 0)?.takeRetainedValue() as? [String: Any],
                          let vendor = (info[kDisplayVendorID] as? NSNumber)?.uint32Value {
                    result.append(AttachedHardware(vendor: vendor, product: (info[kDisplayProductID] as? NSNumber)?.uint32Value))
                }
            }
        }
        return result
    }

    private var lastSafetyState = ""

    /// Gerçekten görüntü veren ekran sayısı. Sistemin ekran listesi fişi çekilen ekranı bir süre
    /// açık göstermeye devam edebildiği için harici ekranlar ancak kablosu da bağlıysa sayılır.
    /// Üreticisi olmayan 1x1'lik sahte ekran da sayılmaz.
    private func activeDisplayCount() -> Int {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let active = ids.prefix(Int(count))
        let hardware = attachedHardware()
        let real = active.filter { id in
            CGDisplayVendorNumber(id) != 0
                && (CGDisplayIsBuiltin(id) != 0 || hardware.contains { $0.matches(id) })
        }

        let state = "active=\(Array(active)) real=\(real) attached=\(hardware.map { "\($0.vendor)/\($0.product.map(String.init) ?? "-")" })"
        if state != lastSafetyState {
            log.notice("Safety check: \(state, privacy: .public)")
            lastSafetyState = state
        }
        return real.count
    }

    private let builtinKey = "builtinDisplayID"

    /// Hiç ekran kalmayınca macOS dahili ekranı listelerden düşürebiliyor; kimliğini önceden sakla.
    private func rememberBuiltinDisplay() {
        if let id = (onlineDisplayIDs() + allDisplayIDs()).first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            defaults.set(Int(id), forKey: builtinKey)
        }
    }

    /// Örneğin dahili ekran kapalıyken harici ekranın fişi çekilirse hiç ekran kalmaz;
    /// bu durumda önce dahili ekranı, o da olmazsa listedeki diğer ekranları geri açar.
    /// Kilitleme ve ekran uyku sırasında da aktif liste geçici olarak boşalır; orada
    /// yardım çağrısı yapmak kullanıcının kapattığı ekranları geri yakardı (issue #3'ün
    /// gerçek sorumlusu burasıydı). Kablosu takılı ekran varsa ortada acil durum yoktur.
    func restoreIfNoActiveDisplay() {
        guard activeDisplayCount() == 0, attachedHardware().isEmpty else {
            rememberBuiltinDisplay()
            return
        }

        if let builtin = defaults.object(forKey: builtinKey) as? Int {
            let id = CGDirectDisplayID(builtin)
            log.notice("No active display left, turning on built-in display \(id): \(self.setEnabled(id, true) ? "ok" : "failed", privacy: .public)")
            return
        }

        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        _ = CGSGetDisplayList(UInt32(ids.count), &ids, &count)
        let candidates = ids.prefix(Int(count)).filter { CGDisplayIsActive($0) == 0 }
        log.notice("No active display left and built-in unknown, turning on \(Array(candidates), privacy: .public)")
        for id in candidates { setEnabled(id, true) }
    }

    /// Dahili ekran artık menüden kapatılamıyor; eski bir sürümle kapatılmış kaldıysa geri aç.
    /// Kapak kapalıyken dahili ekran zaten kapalıdır, o zaman dokunma.
    func turnOnBuiltinDisplayIfLidOpen() {
        rememberBuiltinDisplay()
        guard !isLidClosed(), let builtin = defaults.object(forKey: builtinKey) as? Int else { return }
        let id = CGDirectDisplayID(builtin)
        guard CGDisplayIsActive(id) == 0 else { return }
        log.notice("Built-in display \(id) was off, turning it on: \(self.setEnabled(id, true) ? "ok" : "failed", privacy: .public)")
    }

    private func isLidClosed() -> Bool {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else { return false }
        defer { IOObjectRelease(rootDomain) }
        let state = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
        return state ?? false
    }

    @discardableResult
    func setEnabled(_ display: Display, _ enabled: Bool) -> Bool {
        setEnabled(display.id, enabled)
    }

    private func identity(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))/\(CGDisplayModelNumber(id))"
    }

    private func forgetIntent(_ uuid: String) {
        disabledUUIDs.remove(uuid)
        disabledIdentities.removeValue(forKey: uuid)
    }

    @discardableResult
    func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Bool {
        // Ekran kapalıyken UUID okunamıyor; her iki durumda okunabilen üretici/model
        // kimliğini ve (varsa) UUID'ü emirden önce yakala.
        let uuid = uuidString(id)
        let identity = identity(id)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGSConfigureDisplayEnabled(config, id, enabled) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        // forSession: oturum kapanınca/yeniden başlatınca ekranlar kendiliğinden geri gelir.
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else { return false }
        // Niyeti yalnızca uygulamanın verdiği son emir günceller; sistemin kendi yaptığı
        // değişiklikler (uyuyan ekranı uyanmada kendiliğinden yakması gibi) niyeti bozmaz.
        var forgotten = ""
        if enabled {
            // Kullanıcı ekranı yaktı: niyet kaydını sil. Ekran kapalıyken UUID okunamadığı
            // için sırayla: bu oturumda kapatırken bilinen UUID, (ekran açıksa) kendi UUID'si,
            // kayıtlı üretici/model kimliği; hiçbiri tutmazsa yerleştirilemeyen eski bir kaydı
            // düşür — kullanıcının açık emri, sahiplenilemeyen hatıradan önce gelir.
            forgotten = "kept none"
            if let known = intentUUIDsByID.removeValue(forKey: id) {
                forgetIntent(known); forgotten = "dropped \(known)"
            } else if let uuid {
                forgetIntent(uuid); forgotten = "dropped \(uuid)"
            } else if let stale = disabledIdentities.first(where: { $0.value == identity })?.key {
                forgetIntent(stale); forgotten = "dropped \(stale) by identity"
            } else if let legacy = disabledUUIDs.first(where: { disabledIdentities[$0] == nil }) {
                forgetIntent(legacy); forgotten = "dropped unattributed \(legacy)"
            }
        } else if let uuid {
            disabledUUIDs.insert(uuid)
            disabledIdentities[uuid] = identity
            intentUUIDsByID[id] = uuid
        }
        log.notice("Display \(id) turned \(enabled ? "on" : "off", privacy: .public); uuid: \(uuid ?? "unknown", privacy: .public), identity: \(identity, privacy: .public); \(forgotten.isEmpty ? "intent remembered" : forgotten, privacy: .public)")
        return true
    }

    /// Uygulama açılırken niyeti sistem durumundan temizler: şu an açık olan hiçbir ekran
    /// "kapalı tutulacak" listesinde kalmaz. Kapalı ekranların UUID'si kapalıyken okunamadığı
    /// için listeye eklenemez; kapatırken zaten eklenmiş oldukları için buna gerek de yok.
    /// Oturum yeniden açıldığında ekranlar hepsi açık geldiğinden (forSession) niyet de
    /// kendiliğinden sıfırlanır.
    func syncIntentWithSystem() {
        var uuids = disabledUUIDs
        var identities = disabledIdentities
        for display in displays() where !display.builtin && display.active {
            guard let uuid = uuidString(display.id) else { continue }
            uuids.remove(uuid)
            identities.removeValue(forKey: uuid)
        }
        disabledUUIDs = uuids
        disabledIdentities = identities
        intentUUIDsByID = intentUUIDsByID.filter { uuids.contains($0.value) }
        log.notice("Rebuilt intended state at launch: \(uuids.count, privacy: .public) display(s) remembered as switched off")
    }

    /// Uyanma ve kilit açmada WindowServer bağlı tüm ekranları yeniden yakabiliyor;
    /// kullanıcının kapattıkları yanıyorsa yeniden kapatır. Son açık ekran asla kapatılmaz
    /// — kullanıcı ekransız kalmasın. Kapalı ekranların UUID'si kapalıyken okunamadığı için
    /// yanan ekranların UUID'si her zaman bulunabilir ve kayıtla birebir karşılaştırılabilir.
    func enforceDisabledDisplays(report: Bool = false) {
        let uuids = disabledUUIDs
        guard !uuids.isEmpty else { return }

        var targets: [CGDirectDisplayID] = []
        for id in onlineDisplayIDs() where CGDisplayIsActive(id) != 0 && CGDisplayIsBuiltin(id) == 0 {
            if let uuid = uuidString(id), uuids.contains(uuid) { targets.append(id) }
        }
        guard !targets.isEmpty else {
            if report {
                log.notice("Re-apply check: none of the \(uuids.count, privacy: .public) remembered displays were turned on")
            }
            return
        }

        var remaining = activeDisplayCount()
        for id in targets {
            guard remaining > 1 else {
                log.notice("Display \(id) is on but remembered as switched off, yet it is the last active one; leaving it on")
                break
            }
            log.notice("Display \(id) is on but remembered as switched off; turning it off again")
            if setEnabled(id, false) { remaining -= 1 }
        }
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
    let displayID: CGDirectDisplayID
    let toggle = ToggleSwitch()
    private let label: NSTextField
    var onChange: ((DisplayRowView) -> Void)?

    init(display: Display) {
        displayID = display.id
        label = NSTextField(labelWithString: display.name)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 32))

        let icon = NSImageView(image: NSImage(
            systemSymbolName: display.builtin ? "laptopcomputer" : "display",
            accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        toggle.state = display.active ? .on : .off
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
    private let manager = DisplayManager()
    private var statusItem: NSStatusItem!
    private var rows: [DisplayRowView] = []
    private var appNapBlocker: NSObjectProtocol?
    private var builtinActive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: NSLocalizedString("Displays", comment: "Menu header"))
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // Fiş çekme/takma gibi her ekran değişikliğinde ekransız kalıp kalmadığımızı kontrol et;
        // ekran yeniden yakıldığında da kullanıcının kapattığı ekranları yeniden kapat.
        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()
            delegate.scheduleSafetyCheck()
            delegate.scheduleIntentReapply()
        }, Unmanaged.passUnretained(self).toOpaque())
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(scheduleSafetyCheck),
            name: NSWorkspace.didWakeNotification, object: nil)
        // Uyanmada ve kilit açmada WindowServer tüm ekranları yeniden yakar (issue #3).
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(scheduleIntentReapply), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenUnlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        // Değişiklik bildirimi kaçarsa kullanıcı ekransız kalmasın diye ayrıca düzenli kontrol;
        // uyanma/kilit açma sonrası kısa bir süre bu kontrol kapalı durumu da yeniden uygular,
        // böylece sistem ekranları geç yaktıysa bile yakalanır.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.manager.restoreIfNoActiveDisplay()
            if Date() < self.enforceUntil { self.manager.enforceDisabledDisplays() }
        }
        // Penceresiz arka plan uygulaması App Nap'e girip bu kontrolü geciktirmesin.
        appNapBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Turns a display back on if none is left")
        manager.restoreIfNoActiveDisplay()
        manager.turnOnBuiltinDisplayIfLidOpen()
        // Kapatılıp öyle bırakılmış ekranlar uygulama yeniden açıldığında da kapalı kalsın.
        manager.syncIntentWithSystem()
        scheduleIntentReapply()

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
    private var intentReapply: DispatchWorkItem?

    /// Değişiklikler art arda geldiği için sistem durulunca tek sefer kontrol eder.
    @objc func scheduleSafetyCheck() {
        safetyCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.manager.restoreIfNoActiveDisplay() }
        safetyCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Uyanma/kilit açmada WindowServer monitörle el sıkışmayı bir süre daha sürdürdüğü için
    /// sistem durulana kadar bekler, sonra kapalı durumunu tek seferde yeniden uygular.
    /// Sonrasında bir süre daha 3 saniyelik düzenli kontrol de yeniden uygulamayı tekrarlar;
    /// ekranlar listedan geç yanıyorsa kaçmasın.
    private var enforceUntil = Date.distantPast

    @objc func scheduleIntentReapply() {
        enforceUntil = Date().addingTimeInterval(15)
        intentReapply?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.manager.enforceDisabledDisplays(report: true) }
        intentReapply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc private func screenUnlocked() {
        scheduleIntentReapply()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Dahili ekran kapatılamaz: kapalıyken harici ekranın fişi çekilirse kullanıcı ekransız kalır.
        let all = manager.displays()
        builtinActive = all.contains { $0.builtin && $0.active }
        let displays = all.filter { !$0.builtin }

        let header = NSMenuItem(title: NSLocalizedString("Displays", comment: "Menu header"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if displays.isEmpty {
            let empty = NSMenuItem(title: NSLocalizedString("No external displays", comment: "Empty menu state"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        rows = displays.map { display in
            let row = DisplayRowView(display: display)
            row.onChange = { [weak self] row in self?.switchChanged(row) }
            let item = NSMenuItem()
            item.view = row
            menu.addItem(item)
            return row
        }
        updateSwitchAvailability()

        menu.addItem(.separator())
        let about = NSMenuItem(title: NSLocalizedString("About", comment: "About menu item"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        about.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: NSLocalizedString("Quit", comment: "Quit menu item"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func switchChanged(_ row: DisplayRowView) {
        let enable = row.toggle.state == .on
        // Ekran düzeni değişince menü çubuğu yer değiştirir ama açık menü eski yerinde kalır;
        // bu yüzden değişiklikten önce menüyü kapat.
        statusItem.menu?.cancelTracking()
        guard let display = manager.displays().first(where: { $0.id == row.displayID }),
              manager.setEnabled(display, enable) else {
            row.toggle.state = enable ? .off : .on
            NSSound.beep()
            return
        }
        updateSwitchAvailability()
    }

    /// Son açık ekranı kapatmak kullanıcıyı ekransız bırakır; onun anahtarını kilitle.
    /// Sistem ekran durumunu gecikmeli güncellediği için anahtarların kendi durumuna bakılır.
    private func updateSwitchAvailability() {
        // Kapak kapalıyken dahili ekran açık sayılmaz; o zaman son harici ekran kilitlenir.
        let onCount = rows.filter { $0.toggle.state == .on }.count + (builtinActive ? 1 : 0)
        for row in rows {
            row.toggle.isEnabled = !(onCount <= 1 && row.toggle.state == .on)
            row.toolTip = row.toggle.isEnabled ? nil
                : NSLocalizedString("The last active display can't be turned off", comment: "Locked switch tooltip")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
