import OSLog

@MainActor
final class DisplayManager {
    private let readSnapshot: @MainActor () throws(DisplayChangeError) -> DisplaySnapshot
    private let configure: @MainActor (DisplayID, Bool) throws(DisplayChangeError) -> Void
    private let waitForRefresh: @MainActor () async -> Void
    private let log: Logger

    init(readSnapshot: @escaping @MainActor () throws(DisplayChangeError) -> DisplaySnapshot,
         configure: @escaping @MainActor (DisplayID, Bool) throws(DisplayChangeError) -> Void,
         waitForRefresh: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) },
         log: Logger = Logger(subsystem: "com.iltekin.Unplug", category: "safety")) {
        self.readSnapshot = readSnapshot
        self.configure = configure
        self.waitForRefresh = waitForRefresh
        self.log = log
    }

    func snapshot() throws(DisplayChangeError) -> DisplaySnapshot {
        do {
            return try readSnapshot()
        } catch {
            log.error("\(error.diagnostic, privacy: .public)")
            throw error
        }
    }

    private func apply(_ id: DisplayID, _ enabled: Bool) throws(DisplayChangeError) {
        do {
            try configure(id, enabled)
        } catch {
            log.error("Display \(id), enable=\(enabled): \(error.diagnostic, privacy: .public)")
            throw error
        }
    }

    func setEnabled(_ display: Display, _ enabled: Bool) throws(DisplayChangeError) {
        let state = try snapshot()
        guard let current = state.displays.first(where: { $0.isSameDevice(as: display) }) else {
            throw .unavailable
        }
        guard current.isOn == display.isOn, current.isOn != enabled else { throw .changed }
        if let refusal = state.changeRefusal(for: current) { throw refusal }
        try apply(current.id, enabled)
    }

    private var recovering = false
    private var recoveryAttempts: [DisplayID: (display: Display, count: Int)] = [:]

    private func enableForRecovery(_ id: DisplayID) -> Bool {
        do {
            try apply(id, true)
            log.notice("Enable display \(id): accepted")
            return true
        } catch {
            return false
        }
    }

    // Başarısız sorgu boş ekran listesi değildir. Bir kez yeniden oku.
    private func recoverySnapshot() async -> DisplaySnapshot? {
        if let state = try? snapshot() { return state }
        await waitForRefresh()
        return try? snapshot()
    }

    /// Doğrulamada kullanılan son durumu menüyle paylaş.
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
}
