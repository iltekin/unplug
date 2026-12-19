import Foundation
import OSLog

struct Request: Equatable {
    let id: DisplayID
    let enabled: Bool
}

@MainActor
final class FakeDisplays {
    var state: DisplaySnapshot?
    var reads = 0
    var requests: [Request] = []
    var failures: Set<UInt32> = []
    var configurationFailure: DisplayChangeError = .configuration(.configure, code: 1000)
    var onConfigure: (@MainActor () -> Void)?
    var waits = 0
    var onWait: (@MainActor () async -> Void)?
    var log = Logger(subsystem: "com.iltekin.Unplug.tests", category: "safety")

    lazy var manager = DisplayManager(
        readSnapshot: { [unowned self] () throws(DisplayChangeError) in
            self.reads += 1
            guard let state = self.state else { throw .discovery(.onlineCount, code: 1001) }
            return state
        },
        configure: { [unowned self] (id, enabled) throws(DisplayChangeError) in
            self.requests.append(Request(id: id, enabled: enabled))
            self.onConfigure?()
            if self.failures.contains(id) { throw self.configurationFailure }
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

func display(_ id: UInt32, builtin: Bool = false, active: Bool = true,
             online: Bool? = nil, asleep: Bool = false, mirrorSource: UInt32? = nil,
             vendor: UInt32 = 1, model: UInt32? = nil, serial: UInt32 = 1, name: String? = nil) -> Display {
    Display(id: id, name: name ?? "Display \(id)", online: online ?? active, active: active,
            asleep: asleep, mirrorSource: mirrorSource, builtin: builtin,
            vendor: vendor, model: model ?? id, serial: serial)
}

func snapshot(_ displays: [Display], lidClosed: Bool? = true,
              attached: [Display]? = nil, activeIDs: Set<UInt32>? = nil) -> DisplaySnapshot {
    let hardware = (attached ?? displays).filter { !$0.builtin }.map {
        AttachedHardware(vendor: $0.vendor, product: $0.model, serial: $0.serial)
    }
    return DisplaySnapshot(displays: displays, activeIDs: activeIDs ?? Set(displays.filter(\.active).map(\.id)),
                           hardware: hardware, lidClosed: lidClosed)
}

// Drain events posted by display callbacks before advancing the fake scheduler.
func drainDisplayEvents() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}
