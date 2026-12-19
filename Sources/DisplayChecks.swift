import Foundation

// Both cancellation and execution happen on the same actor as the menu.
@MainActor
final class ScheduledRefresh {
    private var action: (@MainActor () -> Void)?

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    var isCancelled: Bool { action == nil }

    func cancel() { action = nil }

    func perform() {
        let run = action
        action = nil
        run?()
    }
}

@MainActor
final class DisplayChecks: NSObject {
    private let manager: DisplayManager
    private let scheduleRefresh: @MainActor (ScheduledRefresh) -> Void
    var onVerified: (@MainActor (DisplaySnapshot?) -> Void)?

    private var safetyCheck: ScheduledRefresh?
    private(set) var verification: Task<Void, Never>?
    private(set) var fallback: Timer?
    private var launchPending = false
    private var toggled: Display?
    private var checkAgain = false

    init(manager: DisplayManager, scheduleRefresh: @escaping @MainActor (ScheduledRefresh) -> Void) {
        self.manager = manager
        self.scheduleRefresh = scheduleRefresh
    }

    // CoreGraphics and notification observers can call from any thread.
    @objc nonisolated func displayChanged(_ notification: Notification? = nil) {
        DispatchQueue.main.async { [weak self] in self?.scheduleSafetyCheck() }
    }

    func didToggle(_ display: Display) {
        toggled = display
        scheduleSafetyCheck()
    }

    func scheduleLaunchCheck() {
        launchPending = true
        scheduleSafetyCheck()
    }

    /// Değişiklikler art arda geldiği için sistem durulunca tek sefer kontrol eder.
    func scheduleSafetyCheck() {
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
        let work = ScheduledRefresh { [weak self] in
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
        let state = await manager.restoreIfNoActiveDisplay(atLaunch: launchPending)
        if state != nil || retries == 0 { launchPending = false }
        onVerified?(state)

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
            fallback = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] timer in
                let id = ObjectIdentifier(timer)
                DispatchQueue.main.async { [weak self] in
                    // A newer event may have cancelled this timer before the hop.
                    guard let self, let fallback, ObjectIdentifier(fallback) == id else { return }
                    self.fallback = nil
                    enqueueCheck(retries: 0)
                }
            }
            fallback?.tolerance = 10
        }
    }
}
