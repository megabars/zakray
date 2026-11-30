import CryptoKit
import Foundation
import Network
import Security

/// One user-approved outgoing display session. All connection state lives on networkQueue.
final class LANSender {
    private static let maxPayload = 8 * 1024 * 1024
    private let networkQueue = DispatchQueue(label: "local.zakray.sender")
    private let completionQueue = DispatchQueue(label: "local.zakray.write-completions")
    private var current: Session?

    private final class Session {
        let connection: NWConnection
        let timer: DispatchSourceTimer
        let nonce: Data
        let onCode: (String) -> Void
        let onReady: () -> Void
        let onEnd: (String) -> Void
        var code: String?
        var macApproved = false
        var pcApproved = false
        var streaming = false
        var pendingWrite: ((Bool) -> Void)?
        var deadline: DispatchTime = .distantFuture
        var timeoutReason = ""

        init(_ connection: NWConnection, queue: DispatchQueue, nonce: Data,
             onCode: @escaping (String) -> Void, onReady: @escaping () -> Void,
             onEnd: @escaping (String) -> Void) {
            self.connection = connection
            self.timer = DispatchSource.makeTimerSource(queue: queue)
            self.nonce = nonce
            self.onCode = onCode
            self.onReady = onReady
            self.onEnd = onEnd
        }

        func setTimeout(_ seconds: Int, reason: String) {
            deadline = .now() + .seconds(seconds)
            timeoutReason = reason
            timer.schedule(deadline: deadline)
        }

        func clearTimeout() {
            deadline = .distantFuture
            timer.schedule(deadline: deadline)
        }
    }

    /// UI callbacks are delivered on the main queue. onEnd runs once, including on explicit disconnect.
    func connect(ip: String, onCode: @escaping (String) -> Void, onReady: @escaping () -> Void,
                 onEnd: @escaping (String) -> Void) {
        networkQueue.async { [self] in
            if let previous = current { end(previous, reason: "Соединение закрыто.") }
            let address = NWEndpoint.Host(ip.trimmingCharacters(in: .whitespacesAndNewlines))
            switch address {
            case .ipv4, .ipv6: break
            default:
                DispatchQueue.main.async { onEnd("Введите IP-адрес компьютера с Windows.") }
                return
            }

            var random = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
                DispatchQueue.main.async { onEnd("Не удалось создать код для подключения.") }
                return
            }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3

            // The verify block runs during the handshake. The receiver owns an ephemeral
            // self-signed key. Authentication is completed by comparing the code out of band.
            // Only the protocol magic and a random nonce may be sent before that comparison.
            final class CertificateBox { var der: Data? }
            let certificate = CertificateBox()
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
                let reference = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(reference) as? [SecCertificate],
                      let leaf = chain.first else {
                    done(false)
                    return
                }
                certificate.der = SecCertificateCopyData(leaf) as Data
                done(true)
            }, networkQueue)

            let parameters = NWParameters(tls: tls, tcp: tcp)
            let connection = NWConnection(host: address, port: 49152, using: parameters)
            let session = Session(connection, queue: networkQueue, nonce: Data(random),
                                  onCode: onCode, onReady: onReady, onEnd: onEnd)
            current = session
            session.timer.setEventHandler { [weak self, weak session] in
                guard let session, DispatchTime.now() >= session.deadline else { return }
                self?.end(session, reason: session.timeoutReason)
            }
            session.setTimeout(15, reason: "Не удалось подключиться. Проверьте IP, сеть и приёмник Windows.")
            session.timer.resume()
            connection.stateUpdateHandler = { [weak self, weak session] state in
                guard let self, let session, self.current === session else { return }
                switch state {
                case .ready:
                    guard session.code == nil else { return }
                    guard let der = certificate.der else {
                        self.end(session, reason: "Приёмник не предоставил сертификат TLS.")
                        return
                    }
                    self.startPairing(session, leaf: der)
                case .failed(let error):
                    self.end(session, reason: error.localizedDescription)
                case .cancelled:
                    self.end(session, reason: "Соединение закрыто.")
                default: break
                }
            }
            connection.start(queue: networkQueue)
        }
    }

    private func startPairing(_ session: Session, leaf: Data) {
        let code = SHA256.hash(data: leaf + session.nonce).prefix(5)
            .map { String(format: "%02X", $0) }.joined()
        session.code = code
        session.setTimeout(90, reason: "Истекло время подтверждения подключения.")
        session.connection.send(content: Data("SS01".utf8) + session.nonce,
                                completion: .contentProcessed { [weak self, weak session] error in
            guard let self, let session, self.current === session else { return }
            if let error {
                self.end(session, reason: error.localizedDescription)
                return
            }
            DispatchQueue.main.async { session.onCode(code) }
            self.readDecision(session)
        })
    }

    private func readDecision(_ session: Session) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak session] bytes, _, eof, error in
            guard let self, let session, self.current === session else { return }
            guard error == nil, !eof, let decision = bytes?.first else {
                self.end(session, reason: error?.localizedDescription ?? "Приёмник закрыл соединение.")
                return
            }
            guard decision == 1 else {
                self.end(session, reason: decision == 0 ? "Приёмник отклонил подключение." : "Неизвестный ответ приёмника.")
                return
            }
            session.pcApproved = true
            self.beginIfApproved(session)
            // Following the decision the PC sends no application data. Keep one read
            // pending to observe a closed socket even when the desktop is completely still.
            session.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak session] _, _, _, error in
                guard let session else { return }
                self?.end(session, reason: error?.localizedDescription ?? "Приёмник завершил соединение.")
            }
        }
    }

    func confirm() { approve(expectedCode: nil) }

    func confirm(code: String) { approve(expectedCode: code) }

    private func approve(expectedCode: String?) {
        networkQueue.async { [self] in
            guard let session = current, let code = session.code,
                  expectedCode == nil || expectedCode == code else { return }
            session.macApproved = true
            beginIfApproved(session)
        }
    }

    private func beginIfApproved(_ session: Session) {
        guard session.macApproved, session.pcApproved, !session.streaming else { return }
        session.streaming = true
        session.clearTimeout()
        DispatchQueue.main.async { session.onReady() }
    }

    /// Submits at most one access unit. A successful completion means the local TLS
    /// stack processed this write. Completions always run on a dedicated serial queue.
    func send(accessUnit: Data, isKey: Bool, completion: @escaping (Bool) -> Void) {
        // Check capacity synchronously, so callers cannot queue unbounded frame buffers
        // on networkQueue when capture runs faster than the receiver.
        networkQueue.sync {
            guard let session = current, session.streaming, session.pendingWrite == nil,
                  !accessUnit.isEmpty, accessUnit.count < Self.maxPayload else {
                completionQueue.async { completion(false) }
                return
            }
            var length = UInt32(accessUnit.count + 1).bigEndian
            var packet = Data(capacity: 5 + accessUnit.count)
            withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
            packet.append(isKey ? 1 : 0)
            packet.append(accessUnit)
            session.pendingWrite = completion
            session.setTimeout(15, reason: "Приёмник перестал принимать кадры.")
            session.connection.send(content: packet, completion: .contentProcessed { [weak self, weak session] error in
                guard let self, let session, self.current === session else { return }
                if let error {
                    self.end(session, reason: error.localizedDescription)
                    return
                }
                let callback = session.pendingWrite
                session.pendingWrite = nil
                session.clearTimeout()
                self.completionQueue.async { callback?(true) }
            })
        }
    }

    func disconnect() {
        networkQueue.async { [self] in
            if let session = current { end(session, reason: "Соединение закрыто.") }
        }
    }

    private func end(_ session: Session, reason: String) {
        guard current === session else { return }
        current = nil
        session.timer.cancel()
        session.connection.stateUpdateHandler = nil
        session.connection.cancel()
        if let callback = session.pendingWrite {
            session.pendingWrite = nil
            completionQueue.async { callback(false) }
        }
        DispatchQueue.main.async { session.onEnd(reason) }
    }
}
