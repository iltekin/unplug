import AppKit
import CoreGraphics

// Keep the C entry point outside the main actor. Only the event crosses queues.
func displayReconfigured(_ id: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags,
                         _ userInfo: UnsafeMutableRawPointer?) {
    guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
    Unmanaged<DisplayChecks>.fromOpaque(userInfo).takeUnretainedValue().displayChanged()
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let displayMenu = DisplayMenu(manager: DisplayManager())
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: NSLocalizedString("Displays", comment: "Menu header"))
        let menu = NSMenu()
        menu.delegate = displayMenu
        statusItem.menu = menu

        guard let checks = displayMenu.checks else { return }
        CGDisplayRegisterReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(checks).toOpaque())
        checks.observeWake(in: NSWorkspace.shared.notificationCenter)
        checks.observeScreenChanges(in: .default)
        checks.scheduleLaunchCheck()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let checks = displayMenu.checks else { return }
        CGDisplayRemoveReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(checks).toOpaque())
    }
}

extension DisplayChecks {
    func observeScreenChanges(in center: NotificationCenter) {
        center.addObserver(self, selector: #selector(displayChanged(_:)),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func observeWake(in center: NotificationCenter) {
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(displayChanged(_:)), name: name, object: nil)
        }
    }
}
