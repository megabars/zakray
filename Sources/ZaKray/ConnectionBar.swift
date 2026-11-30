import AppKit

/// Controls one outbound session. A failed or cancelled connection leaves the local display active.
@MainActor
final class ConnectionBar: NSStackView {
    private let address = NSTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let connectButton = NSButton(title: "Подключиться", target: nil, action: nil)
    private let approveButton = NSButton(title: "Код совпадает", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Отменить", target: nil, action: nil)
    private let capture: PreviewCapture
    private var sender: LANSender?
    private var code: String?

    init(capture: PreviewCapture) {
        self.capture = capture
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        address.placeholderString = "IP компьютера"
        address.stringValue = UserDefaults.standard.string(forKey: "receiverAddress") ?? ""
        address.target = self
        address.action = #selector(connect)
        address.setAccessibilityLabel("IP компьютера Windows")
        address.widthAnchor.constraint(equalToConstant: 160).isActive = true
        connectButton.target = self
        connectButton.action = #selector(connect)
        approveButton.target = self
        approveButton.action = #selector(approve)
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        status.font = .systemFont(ofSize: 12)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for item in [address, connectButton, status, approveButton, cancelButton] {
            addArrangedSubview(item)
        }
        showIdle("")
    }

    required init?(coder: NSCoder) { fatalError("Use init(capture:)") }

    @objc private func connect() {
        guard sender == nil else { return }
        let ip = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else {
            window?.makeFirstResponder(address)
            return
        }

        let attempt = LANSender()
        sender = attempt
        address.isHidden = true
        connectButton.isHidden = true
        cancelButton.isHidden = false
        cancelButton.title = "Отменить"
        status.stringValue = "Подключение к " + ip + "…"
        attempt.connect(ip: ip, onCode: { [weak self, weak attempt] value in
            guard let self, let attempt, self.sender === attempt else { return }
            self.code = value
            self.status.stringValue = "Сверьте код на ПК: " + value
            self.approveButton.isHidden = false
        }, onReady: { [weak self, weak attempt] in
            guard let self, let attempt, self.sender === attempt else { return }
            UserDefaults.standard.set(ip, forKey: "receiverAddress")
            self.approveButton.isHidden = true
            self.cancelButton.title = "Отключить"
            self.status.stringValue = "Передача на " + ip
            self.capture.startSending(attempt) { [weak self, weak attempt] reason in
                guard let self, let attempt, self.sender === attempt else { return }
                self.finish(reason)
            }
        }, onEnd: { [weak self, weak attempt] reason in
            guard let self, let attempt, self.sender === attempt else { return }
            self.finish(reason)
        })
    }

    @objc private func approve() {
        guard let code, let sender else { return }
        approveButton.isHidden = true
        status.stringValue = "Код " + code + " · Ожидание подтверждения ПК…"
        sender.confirm(code: code)
    }

    @objc private func cancel() { finish("Соединение закрыто.") }

    func finish(_ reason: String = "") {
        let active = sender
        sender = nil
        code = nil
        capture.stopSending()
        active?.disconnect()
        showIdle(reason)
    }

    private func showIdle(_ reason: String) {
        address.isHidden = false
        connectButton.isHidden = false
        approveButton.isHidden = true
        cancelButton.isHidden = true
        status.stringValue = reason
    }
}
