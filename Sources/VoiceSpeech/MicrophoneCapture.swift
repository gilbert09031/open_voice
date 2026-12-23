import AVFoundation
import VoiceCore

/// Owns the audio engine for one session and follows input device changes.
final class MicrophoneCapture: @unchecked Sendable {
    private let pipeline: AudioPipeline
    private let queue = DispatchQueue(label: "VoiceSpeech.capture", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var stopped = false

    static func requestPermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw SpeechError.microphoneDenied
        default: throw SpeechError.microphoneDenied
        }
    }

    init(pipeline: AudioPipeline) {
        self.pipeline = pipeline
    }

    deinit { tearDown() }

    func start() throws {
        try queue.sync { try startEngine() }
    }

    func stop() {
        queue.sync {
            stopped = true
            tearDown()
        }
    }

    private func startEngine() throws {
        guard AVCaptureDevice.default(for: .audio) != nil else {
            throw SpeechError.audioFailed("마이크를 찾을 수 없습니다")
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeechError.audioFailed("마이크를 찾을 수 없습니다")
        }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: nil) { [pipeline] buffer, _ in
            pipeline.append(buffer)
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            // Reconfiguring inside the notification can deadlock.
            self?.queue.async { self?.restart(retry: true) }
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            tearDown()
            throw SpeechError.audioFailed("마이크를 시작할 수 없습니다")
        }
    }

    /// A new engine picks up the new device's format; reusing the old input node can keep a stale one.
    private func restart(retry: Bool) {
        guard !stopped, engine?.isRunning != true else { return }
        tearDown()
        do {
            try startEngine()
        } catch {
            if retry {
                // The new device may not be ready yet.
                queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.restart(retry: false) }
            } else {
                pipeline.finishInput() // keep the text recognized so far
            }
        }
    }

    private func tearDown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}
