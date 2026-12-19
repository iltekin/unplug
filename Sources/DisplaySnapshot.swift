import Foundation

typealias DisplayID = UInt32

struct Display {
    let id: DisplayID
    var name: String
    let online: Bool
    let active: Bool
    let asleep: Bool
    let mirrorSource: DisplayID?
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

    static func match(_ displays: [Display], to hardware: [AttachedHardware]) -> [DisplayID: AttachedHardware] {
        let candidates = displays.filter { $0.id != 0 && $0.vendor != 0 && $0.model != 0 }
        let groups = Dictionary(grouping: candidates) { Model(vendor: $0.vendor, product: $0.model) }
        var matches: [DisplayID: AttachedHardware] = [:]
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
            var tentative: [DisplayID: AttachedHardware] = [:]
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
    let activeIDs: Set<DisplayID>
    private let connections: [DisplayID: AttachedHardware]
    let lidClosed: Bool?

    init(displays: [Display], activeIDs: Set<DisplayID>, hardware: [AttachedHardware], lidClosed: Bool?) {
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
