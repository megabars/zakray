import AppKit
import AVFoundation
import OSLog
import ScreenCaptureKit

@MainActor
final class PreviewCapture {
    let view = NSView()
    private var session: Session?
    private var sendingID: UUID?

    init() {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
    }

    func start(displayID: CGDirectDisplayID, onFailure: @escaping (Error) -> Void) async throws {
        guard session == nil else { throw CaptureError.alreadyActive }
        try Task.checkCancellation()
        let current = Session()
        session = current
        let layer = current.layer
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.videoGravity = .resizeAspect
        view.layer?.addSublayer(layer)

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

            let output = PreviewOutput(renderer: layer.sampleBufferRenderer) { [weak current] error in
                guard let current, current.shutdown == nil else { return }
                current.failure = error
                if let callback = current.onFailure {
                    current.onFailure = nil
                    callback(error)
                }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            current.output = output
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

    func startSending(_ sender: LANSender, onError: @escaping (String) -> Void) {
        stopSending()
        guard let current = session, current.started, current.shutdown == nil, let output = current.output else {
            onError("Дисплей для передачи ещё не готов.")
            return
        }
        let id = UUID()
        sendingID = id
        output.startSending(sender) { [weak self] message in
            Task { @MainActor in
                guard let self, self.sendingID == id else { return }
                self.stopSending()
                onError(message)
            }
        }
    }

    func stopSending() {
        sendingID = nil
        session?.output?.stopSending()
    }

    func stop() async {
        guard let current = session else { return }
        stopSending()
        if let shutdown = current.shutdown {
            await shutdown.value
            return
        }
        current.startup?.cancel()
        current.onFailure = nil
        current.layer.removeFromSuperlayer()
        let shutdown = Task {
            // A stop during startCapture must wait until ScreenCaptureKit has finished starting.
            _ = await current.startup?.result
            if let stream = current.stream, let output = current.output {
                if current.started { try? await stream.stopCapture() }
                try? stream.removeStreamOutput(output, type: .screen)
            }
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
        let layer = AVSampleBufferDisplayLayer()
        var startup: Task<Void, Error>?
        var shutdown: Task<Void, Never>?
        var stream: SCStream?
        var output: PreviewOutput?
        var started = false
        var failure: Error?
        var onFailure: ((Error) -> Void)?
    }
}

private final class PreviewOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "local.zakray.prototype.frames", qos: .userInteractive)
    private let renderer: AVSampleBufferVideoRenderer
    private let onStop: @MainActor (Error) -> Void
    private var loggedFirstFrame = false
    private var latest: (image: CVPixelBuffer, pts: CMTime)?
    private var encoder: H264Encoder?

    init(renderer: AVSampleBufferVideoRenderer, onStop: @escaping @MainActor (Error) -> Void) {
        self.renderer = renderer
        self.onStop = onStop
    }

    func startSending(_ sender: LANSender, onError: @escaping (String) -> Void) {
        queue.async { [self] in
            do {
                let encoder = try H264Encoder(queue: queue, transmit: sender.send, onError: onError)
                self.encoder = encoder
                if let latest { encoder.offer(latest.image, at: latest.pts) }
            } catch {
                onError(error.localizedDescription)
            }
        }
    }

    func stopSending() {
        queue.async { [self] in
            encoder?.stop()
            encoder = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let image = sampleBuffer.imageBuffer,
              let frames = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = frames.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue
        else { return }

        // A static desktop can stop producing complete frames before the LAN peer is ready.
        latest = (image, sampleBuffer.presentationTimeStamp)
        encoder?.offer(image, at: sampleBuffer.presentationTimeStamp)
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        sampleBuffer.sampleAttachments[0][.displayImmediately] = true
        renderer.enqueue(sampleBuffer)
        if !loggedFirstFrame && status == SCFrameStatus.complete.rawValue {
            loggedFirstFrame = true
            let logger = Logger(subsystem: "local.zakray.prototype", category: "capture")
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            logger.notice("First complete frame \(width, privacy: .public) × \(height, privacy: .public)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in onStop(error) }
    }
}

private enum CaptureError: LocalizedError {
    case alreadyActive
    case displayUnavailable(CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case .alreadyActive: return "Предпросмотр уже запущен."
        case .displayUnavailable(let id): return "ScreenCaptureKit не обнаружил виртуальный дисплей \(id)."
        }
    }
}
