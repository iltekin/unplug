import AppKit
import CoreGraphics
import Darwin
import IOKit
import IOKit.graphics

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

extension DisplayManager {
    convenience init?(api: PrivateDisplayAPI? = PrivateDisplayAPI.system) {
        guard let api else { return nil }
        self.init(readSnapshot: { SystemDisplays.snapshot(api) },
                  configure: { api.configure($0, $1) })
    }
}

@MainActor
enum SystemDisplays {
    private static let namesKey = "displayNames"          // [String(id): name]

    /// Kapalı ekranın adı sistemden okunamadığı için açıkken görülen adlar saklanır.
    private static var knownNames: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: namesKey) }
    }

    static func snapshot(_ api: PrivateDisplayAPI) -> DisplaySnapshot? {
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

    private static func isLidClosed() -> Bool? {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != 0 else { return nil }
        defer { IOObjectRelease(rootDomain) }
        return IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }
}
