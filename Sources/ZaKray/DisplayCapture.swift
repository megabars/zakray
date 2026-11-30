import Foundation
import CoreMedia
import OSLog
import ScreenCaptureKit

@MainActor
final class DisplayCapture {
    private var session: Session?

    func start(displayID: CGDirectDisplayID, sender: LANSender, onFailure: @escaping (Error) -> Void) async throws {
        guard session == nil else { throw CaptureError.alreadyActive }
        try Task.checkCancellation()
        let current = Session()
        session = current

        let startup = Task { [current] in
            let display = try await Self.findDisplay(displayID)
            try Task.checkCancellation()
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = CGDisplayPixelsWide(displayID)
            config.height = CGDisplayPixelsHigh(displayID)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 3
            config.showsCursor = true
            config.capturesAudio = false

            let output = try CaptureOutput(sender: sender) { [weak current] error in
                guard let current, current.shutdown == nil else { return }
                current.failure = error
                if let callback = current.onFailure {
                    current.onFailure = nil
                    callback(error)
                }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            current.output = output
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            current.stream = stream
            try await stream.startCapture()
            current.started = true
        }
        current.startup = startup
        do {
            try await withTaskCancellationHandler {
                try await startup.value
            } onCancel: {
                startup.cancel()
            }
            try Task.checkCancellation()
            guard current.shutdown == nil else { throw CancellationError() }
            if let error = current.failure { throw error }
            current.onFailure = onFailure
            current.startup = nil
        } catch {
            if session === current { await stop() }
            throw error
        }
    }

    func stop() async {
        guard let current = session else { return }
        if let shutdown = current.shutdown {
            await shutdown.value
            return
        }
        current.startup?.cancel()
        current.onFailure = nil
        let shutdown = Task {
            // A stop during startCapture must wait until ScreenCaptureKit has finished starting.
            _ = await current.startup?.result
            if let stream = current.stream, let output = current.output {
                if current.started { try? await stream.stopCapture() }
                try? stream.removeStreamOutput(output, type: .screen)
            }
            current.output?.stop()
            session = nil
        }
        current.shutdown = shutdown
        await shutdown.value
    }

    private static func findDisplay(_ id: CGDirectDisplayID) async throws -> SCDisplay {
        // WindowServer can publish the display before ScreenCaptureKit enumerates it.
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == id }) { return display }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw CaptureError.displayUnavailable(id)
    }

    @MainActor private final class Session {
        var startup: Task<Void, Error>?
        var shutdown: Task<Void, Never>?
        var stream: SCStream?
        var output: CaptureOutput?
        var started = false
        var failure: Error?
        var onFailure: ((Error) -> Void)?
    }
}

private final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "local.zakray.prototype.frames", qos: .userInteractive)
    private let onFailure: @MainActor (Error) -> Void
    private let encoder: H264Encoder
    private var loggedFirstFrame = false

    init(sender: LANSender, onFailure: @escaping @MainActor (Error) -> Void) throws {
        self.onFailure = onFailure
        // The encoder must accept the first screen sample even on a completely still desktop.
        encoder = try H264Encoder(queue: queue, transmit: sender.send) { message in
            Task { @MainActor in onFailure(CaptureError.encoder(message)) }
        }
    }

    func stop() {
        queue.sync { encoder.stop() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let image = sampleBuffer.imageBuffer,
              let frames = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = frames.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue
        else { return }

        encoder.offer(image, at: sampleBuffer.presentationTimeStamp)
        if !loggedFirstFrame && status == SCFrameStatus.complete.rawValue {
            loggedFirstFrame = true
            let logger = Logger(subsystem: "local.zakray.prototype", category: "capture")
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            logger.notice("First complete frame \(width, privacy: .public) × \(height, privacy: .public)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in onFailure(error) }
    }
}

private enum CaptureError: LocalizedError {
    case alreadyActive
    case encoder(String)
    case displayUnavailable(CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case .alreadyActive: return "Захват дисплея уже запущен."
        case .encoder(let message): return message
        case .displayUnavailable(let id): return "ScreenCaptureKit не обнаружил виртуальный дисплей \(id)."
        }
    }
}
