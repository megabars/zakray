import AppKit
import CoreGraphics
import OSLog
import ScreenCaptureKit
import VirtualDisplayBridge

@MainActor
final class PrototypeApp: NSObject, NSApplicationDelegate {
    private let capture = PreviewCapture()
    private lazy var connectionBar = ConnectionBar(capture: capture)
    private let log = Logger(subsystem: "local.zakray.prototype", category: "session")
    private var display: SSDisplay?
    private var sessionID = UUID()
    private var terminating = false
    private var waitingForAccess = false
    private var retryOnReturn = false
    private var permissionWatch: Task<Void, Never>?
    private var window: NSWindow!
    private let message = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let retry = NSButton(title: "Повторить", target: nil, action: nil)
    private let privacy = NSButton(title: "Разрешить запись экрана…", target: nil, action: nil)
    private let restart = NSButton(title: "Перезапустить", target: nil, action: nil)
    private let arrangement = NSButton(title: "Настройки дисплеев…", target: nil, action: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        let root = NSView()
        let preview = capture.view
        let stage = NSView()
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        stage.addSubview(preview)

        message.textColor = .white
        message.font = .systemFont(ofSize: 16, weight: .medium)
        message.alignment = .center
        stage.addSubview(message)

        retry.target = self
        retry.action = #selector(start)
        privacy.target = self
        privacy.action = #selector(openPrivacy)
        restart.target = self
        restart.action = #selector(relaunch)
        arrangement.target = self
        arrangement.action = #selector(openArrangement)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        let controls = NSStackView(views: [retry, privacy, restart, arrangement])
        controls.spacing = 8
        let footer = NSStackView(views: [hint, controls])
        footer.orientation = .horizontal
        footer.spacing = 12
        root.addSubview(stage)
        let panel = NSStackView(views: [connectionBar, footer])
        panel.orientation = .vertical
        panel.alignment = .leading
        panel.spacing = 7
        root.addSubview(panel)
        for view in [stage, preview, message, panel] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: root.topAnchor),
            stage.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.topAnchor.constraint(equalTo: stage.topAnchor),
            preview.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            message.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -48),
            panel.topAnchor.constraint(equalTo: stage.bottomAnchor, constant: 10),
            panel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            panel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            panel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 864, height: 530),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "ZaKray"
        window.contentMinSize = NSSize(width: 570, height: 330)
        window.contentView = root
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // The window exists on the physical desktop before the virtual screen appears.
        start()
    }

    @objc private func start() {
        guard !terminating, display == nil else { return }
        waitingForAccess = false
        retryOnReturn = false
        permissionWatch?.cancel()
        permissionWatch = nil
        let id = UUID()
        sessionID = id
        setStatus("Проверяем доступ к записи экрана…")

        Task { [self] in
            guard sessionID == id else { return }
            do {
                // Ask the API used by the preview. It may already have access even when
                // the separate CoreGraphics preflight still reports the previous state.
                _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard sessionID == id, !terminating else { return }
                setStatus("Подготовка предпросмотра…")
                let monitor = try SSDisplay.create()
                display = monitor
                log.notice("Virtual display created, ID \(monitor.displayID, privacy: .public)")
                try await ExtendedDesktop.wait(for: monitor.displayID)
                guard sessionID == id, !terminating else { return }
                try await capture.start(displayID: monitor.displayID) { [weak self] error in
                    Task { @MainActor in await self?.failed(error, session: id) }
                }
                guard sessionID == id else { return }
                setStatus("", details: "Перетащите окно Mac через край экрана в сторону ZaKray.")
                window.subtitle = "1920 × 1080"
            } catch {
                await failed(error, session: id)
            }
        }
    }

    private func failed(_ error: Error, session id: UUID) async {
        guard sessionID == id else { return }
        sessionID = UUID()
        connectionBar.finish()
        await capture.stop()
        display?.invalidate()
        display = nil
        log.error("Session ended: \(error.localizedDescription, privacy: .public)")
        let failure = error as NSError
        if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userDeclined.rawValue {
            waitingForAccess = true
            let path = Bundle.main.bundleURL.path
            setStatus("Разрешите запись экрана для этой копии приложения:\n\(path)",
                      details: "Если доступ уже включён, нажмите «Перезапустить».",
                      canRetry: true, needsPermission: true)
            // While Settings is in front, only poll the non-prompting permission check.
            permissionWatch = Task { [weak self] in
                var previous = CGPreflightScreenCaptureAccess()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.waitingForAccess else { return }
                    let granted = CGPreflightScreenCaptureAccess()
                    if granted && !previous {
                        self.permissionWatch = nil
                        self.start()
                        return
                    }
                    previous = granted
                }
            }
        } else {
            setStatus(error.localizedDescription, details: "Предпросмотр остановлен.", canRetry: true)
        }
    }

    private func setStatus(_ text: String, details: String = "", canRetry: Bool = false,
                           needsPermission: Bool = false) {
        message.stringValue = text
        message.isHidden = text.isEmpty
        hint.stringValue = details
        retry.isHidden = !canRetry
        privacy.isHidden = !needsPermission
        restart.isHidden = !needsPermission
        arrangement.isHidden = display == nil || !text.isEmpty
        connectionBar.isHidden = arrangement.isHidden
        window.subtitle = ""
    }

    @objc private func openPrivacy() {
        retryOnReturn = true
        openSettings("com.apple.preference.security?Privacy_ScreenCapture")
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if waitingForAccess && retryOnReturn { start() }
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
            hint.stringValue = "Завершите приложение и откройте его снова из Finder."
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
        if terminating { return .terminateLater }
        guard display != nil else { return .terminateNow }
        terminating = true
        sessionID = UUID()
        connectionBar.finish()
        Task {
            await capture.stop()
            display?.invalidate()
            display = nil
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
