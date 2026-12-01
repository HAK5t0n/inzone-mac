import AppKit
import InzoneKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mouse = InzoneMouse()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var pollTimer: Timer?
    private var notifiedLow = false
    private var releases: [FirmwareUpdates.Part: FirmwareRelease] = [:]
    private var updateTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        mouse.onChange = { [weak self] state in self?.render(state) }
        render(mouse.state)
        mouse.start()

        // The device pushes battery changes itself; this poll is only a fallback.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { [weak self] _ in
            self?.mouse.refresh()
        }
        pollTimer?.tolerance = 60

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.mouse.refresh() }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        checkForFirmware()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            self?.checkForFirmware()
        }
        updateTimer?.tolerance = 60 * 60
    }

    /// Asks Sony's update server what firmware the Windows hub would offer.
    private func checkForFirmware() {
        Task { @MainActor in
            for part in [FirmwareUpdates.Part.mouse, .dongle] {
                do {
                    releases[part] = try await FirmwareUpdates.latest(for: part)
                } catch {
                    NSLog("INZONE: firmware check for \(part) failed: \(error)")
                }
            }
            render(mouse.state)
        }
    }

    private func render(_ state: MouseState) {
        if ProcessInfo.processInfo.environment["INZONE_DEBUG"] != nil { print(state); fflush(stdout) }
        guard let button = statusItem.button else { return }

        let symbol: String
        let title: String
        switch (state.connected, state.battery) {
        case (false, _):
            symbol = "computermouse"; title = ""
        case (true, nil):
            symbol = "computermouse"; title = " –"
        case (true, let level?):
            symbol = state.charging ? "battery.100percent.bolt" : level.symbolName
            title = ""
        }
        button.image = symbol == "computermouse" ? statusImage([symbol]) : statusImage(["computermouse", symbol])
        button.title = title
        button.imagePosition = .imageLeading
        button.toolTip = "INZONE Mouse-A: \(statusText(state))"

        statusItem.menu = buildMenu(state)
        notifyIfLow(state)
    }

    /// Draws SF Symbols side by side as one template image, so it follows the menu bar's colour.
    private func statusImage(_ names: [String]) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let symbols = names.compactMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        }
        guard !symbols.isEmpty else { return nil }

        let spacing: CGFloat = 3
        let width = symbols.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(symbols.count - 1)
        let height = symbols.map(\.size.height).max() ?? 0
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for symbol in symbols {
                symbol.draw(in: NSRect(x: x, y: (height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
                x += symbol.size.width + spacing
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "INZONE Mouse battery"
        return image
    }

    private func statusText(_ state: MouseState) -> String {
        if !state.connected { return "Dongle not connected" }
        guard let level = state.battery else { return "Mouse off or out of range" }
        let source = state.wired ? ", on cable" : ""
        return "Battery \(level.label)" + (state.charging ? ", charging" : "") + source
    }

    private func buildMenu(_ state: MouseState) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(disabled("INZONE Mouse-A"))
        menu.addItem(disabled(statusText(state)))
        if let fw = state.mouseFirmware {
            menu.addItem(disabled("Mouse firmware \(fw)" + updateNote(.mouse, fw)))
        }
        if let fw = state.dongleFirmware {
            menu.addItem(disabled("Dongle firmware \(fw)" + updateNote(.dongle, fw)))
        }
        if let settings = state.settings, let profile = state.profile {
            menu.addItem(.separator())
            menu.addItem(disabled("Profile \(profile)"))
            menu.addItem(dpiMenu(settings.dpi))
            menu.addItem(reportRateMenu(settings.reportRate))
        }
        menu.addItem(.separator())
        menu.addItem(item("Refresh", #selector(refresh), key: "r"))

        let login = item("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(item("Quit", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
        return menu
    }

    private func updateNote(_ part: FirmwareUpdates.Part, _ installed: FirmwareVersion) -> String {
        guard let release = releases[part], release.applies(to: installed) else { return "" }
        return " (\(release.version) available)"
    }

    private static let dpiPresets = [400, 800, 1200, 1600, 2400, 3200, 6400]

    private func dpiMenu(_ current: Int) -> NSMenuItem {
        let parent = NSMenuItem(title: "DPI: \(current)", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for dpi in Set(Self.dpiPresets + [current]).sorted() {
            let item = item("\(dpi)", #selector(chooseDPI(_:)))
            item.tag = dpi
            item.state = dpi == current ? .on : .off
            menu.addItem(item)
        }
        parent.submenu = menu
        return parent
    }

    private func reportRateMenu(_ current: UInt8) -> NSMenuItem {
        let label = ReportRate(rawValue: current)?.label ?? "unknown"
        let parent = NSMenuItem(title: "Polling rate: \(label)", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for rate in ReportRate.allCases {
            let item = item(rate.label, #selector(chooseReportRate(_:)))
            item.tag = Int(rate.rawValue)
            item.state = rate.rawValue == current ? .on : .off
            menu.addItem(item)
        }
        parent.submenu = menu
        return parent
    }

    @objc private func chooseDPI(_ sender: NSMenuItem) { mouse.setDPI(sender.tag) }

    @objc private func chooseReportRate(_ sender: NSMenuItem) {
        if let rate = ReportRate(rawValue: UInt8(sender.tag)) { mouse.setReportRate(rate) }
    }

    private func notifyIfLow(_ state: MouseState) {
        guard let level = state.battery else { return }
        if level == .low && !state.charging {
            guard !notifiedLow else { return }
            notifiedLow = true
            let content = UNMutableNotificationContent()
            content.title = "INZONE Mouse battery low"
            content.body = "Plug in the USB-C cable soon."
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "low-battery", content: content, trigger: nil)
            )
        } else {
            notifiedLow = false
        }
    }

    @objc private func refresh() { mouse.refresh() }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSLog("Open at Login failed: \(error)")
        }
        render(mouse.state)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        return item
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
