import AppKit

@MainActor
final class ConnectionPanel: NSView {
    enum Phase { case idle, connecting, pairing, preparing, permission, streaming, closing }

    private(set) var phase: Phase = .idle
    let address = NSTextField(string: UserDefaults.standard.string(forKey: "receiverAddress") ?? "")
    let connect = NSButton(title: "Подключиться", target: nil, action: nil)
    let approve = NSButton(title: "Код совпадает", target: nil, action: nil)
    let cancel = NSButton(title: "Отменить", target: nil, action: nil)
    let arrangement = NSButton(title: "Настройки дисплеев…", target: nil, action: nil)
    let privacy = NSButton(title: "Разрешить запись экрана…", target: nil, action: nil)
    let retry = NSButton(title: "Повторить", target: nil, action: nil)
    let restart = NSButton(title: "Перезапустить", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let input = NSStackView()
    private let actions = NSStackView()

    init() {
        super.init(frame: .zero)
        address.placeholderString = "IP-адрес компьютера Windows"
        address.setAccessibilityLabel("IP-адрес компьютера Windows")
        address.widthAnchor.constraint(equalToConstant: 242).isActive = true
        input.addArrangedSubview(address)
        input.addArrangedSubview(connect)
        for button in [approve, arrangement, privacy, retry, restart, cancel] {
            actions.addArrangedSubview(button)
        }
        let stack = NSStackView(views: [input, status, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.widthAnchor.constraint(lessThanOrEqualToConstant: 474)
        ])
        show(.idle)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func show(_ phase: Phase, _ text: String = "") {
        self.phase = phase
        input.isHidden = phase != .idle
        status.stringValue = text
        status.isHidden = text.isEmpty
        actions.isHidden = phase == .idle || phase == .closing
        approve.isHidden = phase != .pairing
        arrangement.isHidden = phase != .streaming
        privacy.isHidden = phase != .permission
        restart.isHidden = phase != .permission
        retry.isHidden = phase != .permission
        cancel.title = phase == .streaming ? "Отключить" : "Отменить"
    }
}
