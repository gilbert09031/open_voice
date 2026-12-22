import AVFoundation
import Speech
import VoiceCore

public final class AppleSpeechService: SpeechService {
    public init() {}

    public func start(_ input: AudioInput, onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) async throws -> any SpeechSession {
        let session = AppleSpeechSession(onUpdate: onUpdate)
        do {
            try await session.start(input)
            try Task.checkCancellation()
        } catch {
            await session.cancel()
            throw error
        }
        return session
    }
}

private actor AppleSpeechSession: SpeechSession {
    private let onUpdate: @Sendable (TranscriptUpdate) -> Void
    private let pipeline = AudioPipeline()
    private var capture: MicrophoneCapture?
    private var feeder: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var results: Task<Void, Never>?
    private let began = ContinuousClock().now
    private var finishing: Task<String, Error>?

    private var korean = WordTrack()
    private var english = WordTrack()
    private var lastUpdate = TranscriptUpdate()
    private var failed = false
    private var cancelled = false
    private var closed = false

    init(onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) {
        self.onUpdate = onUpdate
    }

    deinit {
        capture?.stop()
        feeder?.cancel()
        results?.cancel()
        pipeline.close()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }

    func start(_ input: AudioInput) async throws {
        // Capture first, so nothing is lost while the recognizer starts.
        switch input {
        case .microphone:
            try await MicrophoneCapture.requestPermission()
            try Task.checkCancellation()
            let capture = MicrophoneCapture(pipeline: pipeline)
            try capture.start()
            self.capture = capture
        case let .file(url, realtime):
            feeder = try Self.feed(url, realtime: realtime, into: pipeline)
        }

        guard SpeechTranscriber.isAvailable else {
            throw SpeechError.modelUnavailable("이 Mac에서는 음성 인식을 사용할 수 없습니다")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR")) else {
            throw SpeechError.localeUnsupported
        }
        let transcriber = Self.transcriber(locale)
        let englishTranscriber = await Self.englishTranscriber()
        let modules = [transcriber] + (englishTranscriber.map { [$0] } ?? [])
        let format: AVAudioFormat
        do {
            // Also reserves an already downloaded asset for this app, which takes milliseconds.
            if await AssetInventory.status(forModules: [transcriber]) != .installed,
               let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                throw SpeechError.modelUnavailable("음성 인식 모델을 사용할 수 없습니다")
            }
            format = best
        } catch let error as SpeechError {
            throw error
        } catch {
            throw SpeechError.modelUnavailable("음성 인식 모델을 설치하지 못했습니다")
        }
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: modules,
                                      options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        self.analyzer = analyzer
        results = Task { [weak self] in
            async let second: Void = { [weak self] () async -> Void in
                guard let englishTranscriber else { return }
                // Korean alone is still useful, so an English failure is ignored.
                do { for try await result in englishTranscriber.results { await self?.consume(result, english: true) } } catch {}
            }()
            do {
                for try await result in transcriber.results { await self?.consume(result, english: false) }
            } catch {
                await self?.recognitionFailed()
            }
            await second
        }
        pipeline.setTarget(format)
        do {
            try await analyzer.start(inputSequence: pipeline.stream)
        } catch {
            throw SpeechError.modelUnavailable("음성 인식을 시작하지 못했습니다")
        }
    }

    func finish() async throws -> String {
        if cancelled { return "" }
        if let finishing { return try await finishing.value }
        let task = Task { try await performFinish() }
        finishing = task
        return try await task.value
    }

    func cancel() async {
        if cancelled { return }
        cancelled = true
        closed = true
        capture?.stop()
        capture = nil
        feeder?.cancel()
        feeder = nil
        results?.cancel()
        results = nil
        pipeline.close()
        korean = WordTrack()
        english = WordTrack()
        if let analyzer {
            self.analyzer = nil
            await Self.bounded(seconds: 1) { await analyzer.cancelAndFinishNow() }
        }
    }

    private func performFinish() async throws -> String {
        capture?.stop()
        capture = nil
        await feeder?.value
        feeder = nil
        pipeline.finishInput()

        if !pipeline.hasDeliveredAudio {
            results?.cancel()
            if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        } else if let analyzer, let results {
            let completed = await Self.bounded(seconds: 5) {
                do {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                } catch {
                    await analyzer.cancelAndFinishNow()
                }
                await results.value
            }
            if !completed {
                results.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        }
        if cancelled { return "" }
        closed = true
        analyzer = nil
        results = nil
        pipeline.close()

        let text = currentUpdate().text.trimmingCharacters(in: .whitespacesAndNewlines)
        if failed && text.isEmpty { throw SpeechError.audioFailed("음성 인식에 실패했습니다") }
        return text
    }

    private func consume(_ result: SpeechTranscriber.Result, english isEnglish: Bool) {
        guard !closed else { return }
        var track = isEnglish ? english : korean
        let start = result.range.start.seconds, end = max(start, result.range.end.seconds)
        if result.isFinal {
            track.addFinal(Self.words(result.text, start, end), through: end)
        } else {
            track.addProvisional(String(result.text.characters), range: start...end, now: (ContinuousClock().now - began).inSeconds)
        }
        if isEnglish { english = track } else { korean = track }

        let update = currentUpdate()
        guard update != lastUpdate else { return }
        lastUpdate = update
        onUpdate(update)
    }

    private func currentUpdate() -> TranscriptUpdate {
        let koreanTail = korean.provisional
        let englishTail = BilingualMerge.liveEnglish(english.provisional, korean: koreanTail)
        let parts = BilingualMerge.split(korean: korean.final + koreanTail, english: english.final + englishTail)
        return TranscriptUpdate(finalized: parts.settled, volatile: parts.open)
    }

    private static func words(_ text: AttributedString, _ start: Double, _ end: Double) -> [SpokenWord] {
        text.runs.map { run in
            SpokenWord(String(text[run.range].characters), run.audioTimeRange?.start.seconds ?? start,
                       run.audioTimeRange?.end.seconds ?? end, run.transcriptionConfidence ?? 0)
        }
    }

    private static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                          attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    /// Nil when the English model cannot be used; dictation then works in Korean only.
    private static func englishTranscriber() async -> SpeechTranscriber? {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else { return nil }
        let transcriber = transcriber(locale)
        if await AssetInventory.status(forModules: [transcriber]) == .installed { return transcriber }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            return transcriber
        } catch {
            return nil
        }
    }

    private func recognitionFailed() {
        failed = true
    }

    private static func feed(_ url: URL, realtime: Bool, into pipeline: AudioPipeline) throws -> Task<Void, Never> {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw SpeechError.audioFailed("오디오 파일을 열 수 없습니다")
        }
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate / 10)) else {
            throw SpeechError.audioFailed("오디오 파일을 열 수 없습니다")
        }
        return Task.detached(priority: .userInitiated) {
            let clock = ContinuousClock()
            let began = clock.now
            while !Task.isCancelled, file.framePosition < file.length {
                do { try file.read(into: buffer) } catch { break }
                if buffer.frameLength == 0 { break }
                if realtime {
                    // Deliver each chunk when a microphone would: after it has been "spoken".
                    let elapsed = Duration.seconds(Double(file.framePosition) / format.sampleRate)
                    do { try await clock.sleep(until: began + elapsed) } catch { return }
                }
                pipeline.append(buffer)
            }
            pipeline.finishInput()
        }
    }

    /// Runs `operation`, giving up after `seconds` even if it never returns.
    @discardableResult
    private static func bounded(seconds: Double, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let timer = Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume(false)
            }
            Task {
                await operation()
                once.resume(true)
                timer.cancel()
            }
        }
    }
}

private extension Duration {
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
    func resume(_ value: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
