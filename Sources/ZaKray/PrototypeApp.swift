import AppKit
import CoreGraphics
import OSLog
import ScreenCaptureKit
import VirtualDisplayBridge

@MainActor
final class PrototypeApp: NSObject, NSApplicationDelegate {
    @MainActor private final class Attempt {
        let ip: String
        let sender = LANSender()
        let capture = DisplayCapture()
        var code: String?
        var monitor: SSDisplay?
        var startup: Task<Void, Never>?

        init(ip: String) { self.ip = ip }
    }

    private let panel = ConnectionPanel()
    private let log = Logger(subsystem: "local.zakray.prototype", category: "session")
    private var active: Attempt?
    private var teardown: Task<Void, Never>?
    private var terminating = false
    private var retryOnReturn = false
    private var permissionWatch: Task<Void, Never>?
    private var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        panel.address.target = self
        panel.address.action = #selector(connect)
        let buttons: [(NSButton, Selector)] = [
            (panel.connect, #selector(connect)), (panel.approve, #selector(approve)),
            (panel.cancel, #selector(cancel)), (panel.privacy, #selector(openPrivacy)),
            (panel.restart, #selector(relaunch)), (panel.retry, #selector(retryPermission)),
            (panel.arrangement, #selector(openArrangement))
        ]
        for (button, action) in buttons {
            button.target = self
            button.action = action
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 128),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "ZaKray"
        window.contentView = panel
        window.initialFirstResponder = panel.address
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func connect() {
        guard active == nil, teardown == nil, !terminating else { return }
        let ip = panel.address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { window.makeFirstResponder(panel.address); return }
        let attempt = Attempt(ip: ip)
        active = attempt
        panel.show(.connecting, "Подключение к " + ip + "…")
        attempt.sender.connect(ip: ip, onCode: { [weak self, weak attempt] code in
            guard let self, let attempt, self.active === attempt else { return }
            attempt.code = code
            self.panel.show(.pairing, "Сверьте код на ПК: " + code)
        }, onReady: { [weak self, weak attempt] in
            guard let self, let attempt, self.active === attempt else { return }
            UserDefaults.standard.set(ip, forKey: "receiverAddress")
            self.startDisplay(attempt)
        }, onEnd: { [weak self, weak attempt] reason in
            if let attempt { self?.finish(attempt, reason: reason) }
        })
    }

    @objc private func approve() {
        guard let attempt = active, let code = attempt.code else { return }
        panel.show(.connecting, "Код " + code + " · Ожидание подтверждения ПК…")
        attempt.sender.confirm(code: code)
    }

    private func startDisplay(_ attempt: Attempt) {
        permissionWatch?.cancel()
        permissionWatch = nil
        retryOnReturn = false
        panel.show(.preparing, "Подготовка дисплея…")
        attempt.startup = Task { [self, attempt] in
            do {
                try Task.checkCancellation()
                _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                try Task.checkCancellation()
                let monitor = try SSDisplay.create()
                attempt.monitor = monitor
                try await ExtendedDesktop.wait(for: monitor.displayID)
                try Task.checkCancellation()
                try await attempt.capture.start(displayID: monitor.displayID, sender: attempt.sender) {
                    [weak self, weak attempt] error in
                    if let attempt { self?.finish(attempt, reason: error.localizedDescription) }
                }
                guard active === attempt else { return }
                panel.show(.streaming, "Дисплей 1920 × 1080 подключён к " + attempt.ip)
            } catch {
                guard active === attempt else { return }
                let failure = error as NSError
                if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userDeclined.rawValue {
                    attempt.monitor?.invalidate()
                    attempt.monitor = nil
                    waitForPermission(attempt)
                } else {
                    finish(attempt, reason: error.localizedDescription)
                }
            }
        }
    }

    private func waitForPermission(_ attempt: Attempt) {
        panel.show(.permission, "Разрешите запись экрана для " + Bundle.main.bundleURL.path
                   + ". Если доступ уже включён, перезапустите приложение.")
        permissionWatch = Task { [weak self, weak attempt] in
            var previous = CGPreflightScreenCaptureAccess()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let attempt, self.active === attempt else { return }
                let granted = CGPreflightScreenCaptureAccess()
                if granted && !previous { self.retryPermission(); return }
                previous = granted
            }
        }
    }

    @objc private func retryPermission() {
        if panel.phase == .permission, let attempt = active { startDisplay(attempt) }
    }

    @objc private func openPrivacy() {
        retryOnReturn = true
        openSettings("com.apple.preference.security?Privacy_ScreenCapture")
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if retryOnReturn { retryPermission() }
    }

    @objc private func cancel() {
        if let attempt = active { finish(attempt, reason: "Соединение закрыто.") }
    }

    private func finish(_ attempt: Attempt, reason: String) {
        guard active === attempt else { return }
        active = nil
        retryOnReturn = false
        permissionWatch?.cancel()
        permissionWatch = nil
        attempt.sender.disconnect()
        attempt.startup?.cancel()
        panel.show(.closing, "Отключение…")
        teardown = Task { [self] in
            // A system permission dialog may still be open. The cancelled task
            // checks cancellation before creating a monitor when that dialog returns.
            if attempt.monitor != nil { await attempt.startup?.value }
            await attempt.capture.stop()
            attempt.monitor?.invalidate()
            attempt.monitor = nil
            log.notice("Session closed")
            panel.show(.idle, reason)
            teardown = nil
        }
    }

    @objc private func relaunch() {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for this instance to exit so Launch Services opens the same bundle afresh.
        helper.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
                            "zakray-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        do {
            try helper.run()
            NSApp.terminate(nil)
        } catch {
            panel.show(.permission, "Завершите приложение и откройте его снова из Finder.")
        }
    }

    @objc private func openArrangement() {
        openSettings("com.apple.Displays-Settings.extension")
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard active != nil || teardown != nil else { return .terminateNow }
        if terminating { return .terminateLater }
        terminating = true
        if let attempt = active { finish(attempt, reason: "") }
        Task {
            await teardown?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func installMenu() {
        let main = NSMenu()
        let app = main.addItem(withTitle: "ZaKray", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.addItem(withTitle: "Завершить ZaKray", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
        app.submenu = menu
        let editItem = main.addItem(withTitle: "Правка", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        let windowItem = main.addItem(withTitle: "Окно", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Окно")
        windowMenu.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Закрыть", action: #selector(NSWindow.performClose(_:)),
                           keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.mainMenu = main
    }
}
