import OSLog

@MainActor
final class DisplayManager {
    private let readSnapshot: @MainActor () -> DisplaySnapshot?
    private let configure: @MainActor (DisplayID, Bool) -> Bool
    private let waitForRefresh: @MainActor () async -> Void
    private let log: Logger

    init(readSnapshot: @escaping @MainActor () -> DisplaySnapshot?,
         configure: @escaping @MainActor (DisplayID, Bool) -> Bool,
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

    private var recovering = false
    private var recoveryAttempts: [DisplayID: (display: Display, count: Int)] = [:]

    private func enableForRecovery(_ id: DisplayID) -> Bool {
        let accepted = configure(id, true)
        log.notice("Enable display \(id): \(accepted ? "accepted" : "failed", privacy: .public)")
        return accepted
    }

    // Başarısız sorgu boş ekran listesi değildir. Bir kez yeniden oku.
    private func recoverySnapshot() async -> DisplaySnapshot? {
        if let state = readSnapshot() { return state }
        await waitForRefresh()
        return readSnapshot()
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
