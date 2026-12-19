import AppKit
import ServiceManagement

private let repositoryURL = URL(string: "https://github.com/iltekin/unplug")!

protocol LoginService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginService {}

@MainActor
final class DisplayMenu: NSObject, NSMenuDelegate {
    private let manager: DisplayManager?
    private let loginService: LoginService
    private let presentLoginAlert: @MainActor (NSAlert) -> Void
    private let presentDisplayAlert: @MainActor (NSAlert) -> Void
    private let scheduleRefresh: @MainActor (ScheduledRefresh) -> Void
    private weak var openMenu: NSMenu?
    private var pendingMenuError: DisplayChangeError?
    let checks: DisplayChecks?

    init(manager: DisplayManager?,
         loginService: LoginService = SMAppService.mainApp,
         presentLoginAlert: @escaping @MainActor (NSAlert) -> Void = { alert in
             NSApp.activate(ignoringOtherApps: true)
             if alert.runModal() == .alertFirstButtonReturn {
                 SMAppService.openSystemSettingsLoginItems()
             }
         },
         presentDisplayAlert: @escaping @MainActor (NSAlert) -> Void = { alert in
             NSApp.activate(ignoringOtherApps: true)
             alert.runModal()
         },
         scheduleRefresh: @escaping @MainActor (ScheduledRefresh) -> Void = {
             work in DispatchQueue.main.asyncAfter(deadline: .now() + 1) { work.perform() }
         }) {
        self.manager = manager
        self.loginService = loginService
        self.presentLoginAlert = presentLoginAlert
        self.presentDisplayAlert = presentDisplayAlert
        self.scheduleRefresh = scheduleRefresh
        self.checks = manager.map { DisplayChecks(manager: $0, scheduleRefresh: scheduleRefresh) }
        super.init()
        checks?.onVerified = { [weak self] state, unconfirmed in
            guard let self else { return }
            if !unconfirmed.isEmpty {
                report(.unconfirmed, displays: unconfirmed, menu: openMenu, state: state)
            } else if let menu = openMenu {
                populateMenu(menu, state: state, retry: false)
            }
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

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        pendingMenuError = nil
    }

    func menuDidClose(_ menu: NSMenu) { openMenu = nil }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu, state: try? manager?.snapshot(), error: pendingMenuError)
    }

    private func populateMenu(_ menu: NSMenu, state: DisplaySnapshot?, error: DisplayChangeError? = nil, retry: Bool = true) {
        // AppKit must not re-enable a protected display just because it has an action.
        menu.autoenablesItems = false
        menu.removeAllItems()
        let title: String
        if manager == nil {
            title = NSLocalizedString("Unplug can't switch displays on this version of macOS.", comment: "Required display functions are missing")
        } else if state == nil {
            title = DisplayChangeError.discoveryMessage
        } else {
            title = error?.localizedDescription ?? NSLocalizedString("Displays", comment: "Menu header")
        }
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if let manager, state == nil && retry {
            scheduleRefresh(ScheduledRefresh { [weak self, weak menu, weak header] in
                guard let self, let menu, let header, menu.items.first === header else { return }
                populateMenu(menu, state: try? manager.snapshot(), retry: false)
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
            pendingMenuError = nil
            checks?.didToggle(display)
        } catch {
            if case .configuration = error { checks?.scheduleSafetyCheck() }
            report(error, displays: [display], menu: menu, state: try? manager.snapshot())
        }
    }

    private func report(_ error: DisplayChangeError, displays: [Display], menu: NSMenu?, state: DisplaySnapshot?) {
        if let menu { populateMenu(menu, state: state, error: error) }
        let names = ListFormatter.localizedString(byJoining: displays.map(\.name))
        let format = error == .unconfirmed
            ? NSLocalizedString("Couldn't confirm the change to %@", comment: "Unverified display names")
            : NSLocalizedString("Couldn't switch %@", comment: "Display name")
        let title = String(format: format, names)
        let detail = error.recoverySuggestion ?? error.localizedDescription
        // A delayed check may finish while the user is already reading the menu.
        if error == .unconfirmed, openMenu != nil {
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: "\(title). \(detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
            return
        }

        pendingMenuError = error
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: NSLocalizedString("OK", comment: "Dismiss display warning"))
        presentDisplayAlert(alert)
    }
}
