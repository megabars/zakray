import CoreGraphics
import Foundation
import OSLog

enum ExtendedDesktop {
    private static let log = Logger(subsystem: "local.zakray.prototype", category: "display")

    /// Registration and topology changes are delivered by WindowServer after creation.
    /// Keep the main run loop free while it publishes the new display and its geometry.
    @MainActor
    static func wait(for id: CGDirectDisplayID) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        var stableSamples = 0
        var nextConfiguration = clock.now + .milliseconds(500)
        var lastStatus = ""
        var lastError = CGError.success
        repeat {
            try Task.checkCancellation()
            let online = onlineDisplays()
            if online.contains(id) {
                let peers = online.filter { $0 != id }
                let followers = peers.filter { CGDisplayMirrorsDisplay($0) == id }
                let source = CGDisplayMirrorsDisplay(id)
                let active = CGDisplayIsActive(id) != 0
                let bounds = CGDisplayBounds(id)
                let separate = peers.contains { CGDisplayIsActive($0) != 0 } &&
                    peers.filter { CGDisplayIsActive($0) != 0 }.allSatisfy {
                        bounds.intersection(CGDisplayBounds($0)).isEmpty
                    }
                let state = "ID \(id), active \(active), source \(source), followers \(followers), bounds \(bounds), separate \(separate)"
                if state != lastStatus {
                    log.notice("Display topology: \(state, privacy: .public)")
                    lastStatus = state
                }
                if active && source == kCGNullDirectDisplay && followers.isEmpty &&
                    separate && bounds.size == CGSize(width: 1920, height: 1080) {
                    stableSamples += 1
                    if stableSamples >= 2 { return }
                } else {
                    stableSamples = 0
                    if clock.now >= nextConfiguration {
                        // Only disconnect mirror links involving the virtual display.
                        let targets = source == kCGNullDirectDisplay ? followers : [id]
                        if !targets.isEmpty {
                            lastError = unmirror(targets)
                            nextConfiguration = clock.now + .seconds(1)
                        }
                    }
                }
            } else {
                stableSamples = 0
            }
            try await Task.sleep(for: .milliseconds(150))
        } while clock.now < deadline
        log.error("Extended desktop timed out: \(lastStatus, privacy: .public), CGError \(lastError.rawValue)")
        throw NSError(domain: "ZaKray.VirtualDisplay", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "macOS не предоставила ZaKray отдельную область рабочего стола 1920 × 1080. Повторите подключение дисплея."
        ])
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        var status = CGGetOnlineDisplayList(0, nil, &count)
        guard status == .success else { return [] }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        status = CGGetOnlineDisplayList(count, &ids, &count)
        guard status == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func unmirror(_ targets: [CGDirectDisplayID]) -> CGError {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success, let config else { return begin }
        for target in targets {
            let status = CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay)
            guard status == .success else {
                CGCancelDisplayConfiguration(config)
                return status
            }
        }
        return CGCompleteDisplayConfiguration(config, .forSession)
    }
}
