import AVFoundation
import Speech

/// Carries captured audio to the analyzer. Capture may start before the analyzer's format is
/// known: buffers are held until `setTarget`, then converted as they arrive.
final class AudioPipeline: @unchecked Sendable {
    let stream: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let lock = NSLock()
    private var target: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var pending: [AVAudioPCMBuffer] = []
    private var inputEnded = false
    private var closed = false
    private var delivered = false

    /// False when no audio reached the analyzer, which then never finishes on its own.
    var hasDeliveredAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return delivered
    }

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
    }

    /// The caller keeps ownership of `buffer`; it may be reused after this returns.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !inputEnded, buffer.frameLength > 0 else { return }
        if target == nil {
            if let copy = Self.copy(buffer) { pending.append(copy) }
        } else {
            convert(buffer)
        }
    }

    func setTarget(_ format: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, target == nil else { return }
        target = format
        pending.forEach(convert)
        pending = []
        if inputEnded { end() }
    }

    /// No more audio will come: flush the converter and end the stream.
    func finishInput() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !inputEnded else { return }
        inputEnded = true
        if target != nil { end() }
    }

    /// Discard everything.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        pending = []
        converter = nil
        continuation.finish()
    }

    private func end() {
        drain()
        converter = nil
        continuation.finish()
    }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        guard let target else { return }
        if converter?.inputFormat != buffer.format {
            drain() // the input device changed: keep the tail of the old one
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.primeMethod = .none
            if buffer.format.channelCount > 2 {
                converter?.channelMap = [0]
            } else {
                converter?.downmix = buffer.format.channelCount > target.channelCount
            }
        }
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        var supplied = false
        run(converter, capacity: capacity) { status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
    }

    private func drain() {
        guard let converter else { return }
        run(converter, capacity: 4096) { status in
            status.pointee = .endOfStream
            return nil
        }
    }

    private func run(_ converter: AVAudioConverter, capacity: AVAudioFrameCount,
                     input: @escaping (UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?) {
        while true {
            // The analyzer keeps the buffer, so each output needs its own.
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in input(inputStatus) }
            if output.frameLength > 0 {
                delivered = true
                continuation.yield(AnalyzerInput(buffer: output))
            }
            if status != .haveData || output.frameLength == 0 { return }
        }
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let src = from.mData, let dst = to.mData else { return nil }
            memcpy(dst, src, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}
