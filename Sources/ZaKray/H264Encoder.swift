import Foundation
import VideoToolbox

// All mutable state belongs to the capture output's serial queue.
final class H264Encoder {
    typealias Transmit = (Data, Bool, @escaping (Bool) -> Void) -> Void
    private let session: VTCompressionSession
    private let queue: DispatchQueue
    private let transmit: Transmit
    private let onError: (String) -> Void
    private var stopped = false
    private var busy = false
    private var pending: (CVPixelBuffer, CMTime)?

    init(queue: DispatchQueue, transmit: @escaping Transmit, onError: @escaping (String) -> Void) throws {
        self.queue = queue
        self.transmit = transmit
        self.onError = onError
        var created: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let result = VTCompressionSessionCreate(allocator: nil, width: 1920, height: 1080,
            codecType: kCMVideoCodecType_H264, encoderSpecification: spec, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard result == noErr, let created else { throw EncodingError.status(result) }
        session = created
        do {
            let properties: [CFString: Any] = [
                kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: 60,
                kVTCompressionPropertyKey_AverageBitRate: 14_000_000,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 120,
                kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2
            ]
            try Self.check(VTSessionSetProperties(created, propertyDictionary: properties as CFDictionary))
            try Self.check(VTCompressionSessionPrepareToEncodeFrames(created))
        } catch {
            VTCompressionSessionInvalidate(created)
            throw error
        }
    }

    func offer(_ image: CVPixelBuffer, at pts: CMTime) {
        guard !stopped else { return }
        if busy {
            // Replace only raw input. Every encoded reference frame goes to the receiver.
            pending = (image, pts)
            return
        }
        busy = true
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] result, flags, sample in
            guard let self else { return }
            self.queue.async { [self] in
                guard !self.stopped else { return }
                do {
                    try Self.check(result)
                    if flags.contains(.frameDropped) {
                        self.advance()
                        return
                    }
                    guard let sample else { throw EncodingError.invalidFrame }
                    let (bytes, key) = try Self.annexB(sample)
                    self.transmit(bytes, key) { [weak self] delivered in
                        guard let self else { return }
                        self.queue.async {
                            guard !self.stopped else { return }
                            if delivered {
                                self.advance()
                            } else {
                                self.fail("Передача кадра прервана.")
                            }
                        }
                    }
                } catch {
                    self.fail(error.localizedDescription)
                }
            }
        }
        if status != noErr { fail(EncodingError.status(status).localizedDescription) }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pending = nil
        VTCompressionSessionInvalidate(session)
    }

    private func advance() {
        busy = false
        if let (image, pts) = pending {
            pending = nil
            offer(image, at: pts)
        }
    }

    private func fail(_ message: String) {
        stop()
        onError(message)
    }

    private static func check(_ result: OSStatus) throws {
        guard result == noErr else { throw EncodingError.status(result) }
    }

    private static func annexB(_ sample: CMSampleBuffer) throws -> (Data, Bool) {
        guard let format = sample.formatDescription, let block = sample.dataBuffer else {
            throw EncodingError.invalidFrame
        }
        var count = 0
        var prefixWidth: Int32 = 0
        try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
            parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &prefixWidth))
        guard (1...4).contains(prefixWidth) else { throw EncodingError.invalidFrame }

        let key = (sample.sampleAttachments.first?[.notSync] as? Bool) != true
        let startCode: [UInt8] = [0, 0, 0, 1]
        var payload = Data()
        let byteCount = CMBlockBufferGetDataLength(block)
        payload.reserveCapacity(byteCount + 256)
        if key {
            for index in 0..<count {
                var address: UnsafePointer<UInt8>?
                var size = 0
                try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &address, parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil))
                guard let address else { throw EncodingError.invalidFrame }
                payload.append(contentsOf: startCode)
                payload.append(address, count: size)
            }
        }

        var source = Data(count: byteCount)
        try source.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress, byteCount > 0 else { throw EncodingError.invalidFrame }
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: base))
        }
        var offset = 0
        while offset < byteCount {
            let end = offset + Int(prefixWidth)
            guard end <= byteCount else { throw EncodingError.invalidFrame }
            let size = source[offset..<end].reduce(0) { $0 * 256 + Int($1) }
            guard size > 0, size <= byteCount - end else { throw EncodingError.invalidFrame }
            payload.append(contentsOf: startCode)
            payload.append(source[end..<end + size])
            offset = end + size
        }
        return (payload, key)
    }
}

private enum EncodingError: LocalizedError {
    case status(OSStatus)
    case invalidFrame

    var errorDescription: String? {
        switch self {
        case .status(let code): return "Ошибка кодирования H.264 (VideoToolbox, \(code))."
        case .invalidFrame: return "Некорректный кадр H.264."
        }
    }
}
