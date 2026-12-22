import AppKit
import AVFoundation
import VoiceCore
import VoiceFlow
import VoicePolish
import VoiceSpeech
import VoiceStorage
import VoiceUI

/// Developer flag `--simulate`: the real pipeline fed from a file, for checks and measurements.
/// Nothing is pasted, copied, saved or registered. Prints one JSON line per utterance on stdout,
/// and state changes on stderr so that a measurement can be timed.
@MainActor
final class Simulation: NSObject, NSApplicationDelegate {
    private let file: URL
    private let duration: TimeInterval
    private var repeats = 1
    private var idle: TimeInterval = 0

    init?(arguments: [String]) {
        var path: String?
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            guard let value = rest.popFirst() else { return nil }
            switch flag {
            case "--simulate": path = value
            case "--repeat": guard let n = Int(value), n > 0 else { return nil }; repeats = n
            case "--idle": guard let s = TimeInterval(value), s >= 0 else { return nil }; idle = s
            default: return nil
            }
        }
        guard let path, let audio = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        file = URL(fileURLWithPath: path)
        duration = Double(audio.length) / audio.processingFormat.sampleRate
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await run() }
    }

    private func run() async {
        let history = MemoryHistory()
        let panel = RecordingPanel()
        let activity = DictationActivity()
        var stored = SettingsStore().settings
        stored.keepHistory = true // into MemoryHistory, which is where the engine used is read from
        let controller = DictationController(
            speech: AppleSpeechService(), polish: CLIPolishService(), inserter: NoInserter(), panel: panel,
            hotkeys: NoHotkeys(), settings: MemorySettings(stored), history: history,
            input: .file(file, realtime: true))

        let clock = ContinuousClock()
        var reached: [DictationController.State: ContinuousClock.Instant] = [:]
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        controller.onStateChange = { state in
            reached[state] = clock.now
            activity.update(isIdle: state == .idle)
            log("\(state)")
            if state == .idle { end.yield() }
        }
        var endings = ended.makeAsyncIterator()

        for index in 0..<repeats {
            reached = [:]
            history.entries = []
            let began = clock.now
            let audioEnd = began + .seconds(duration)
            controller.toggle()
            let stopper = Task {
                try await Task.sleep(until: audioEnd + .milliseconds(50), clock: clock)
                if controller.state != .idle { controller.toggle() }
            }
            _ = await endings.next()
            stopper.cancel()

            report(history.entries.first, panel.last, audioEnd: audioEnd,
                   speechDone: reached[.polishing], final: reached[.inserting])
            // Let the panel go away as it would between two real utterances.
            if index < repeats - 1 { try? await Task.sleep(for: .seconds(panel.hideDelay + 0.5)) }
        }

        log("resting")
        try? await Task.sleep(for: .seconds(idle))
        exit(0)
    }

    private func report(_ entry: HistoryEntry?, _ phase: PanelPhase?, audioEnd: ContinuousClock.Instant,
                        speechDone: ContinuousClock.Instant?, final: ContinuousClock.Instant?) {
        func milliseconds(_ from: ContinuousClock.Instant?, _ to: ContinuousClock.Instant?) -> Any {
            guard let from, let to else { return NSNull() }
            return Int((to - from) / .milliseconds(1))
        }
        var note: String?
        switch phase {
        case .done(_, let text): note = text
        case .failed(let message): note = message
        default: break
        }
        let line: [String: Any] = [
            "raw": entry?.raw ?? "", "result": entry?.result ?? "", "engine": entry?.engine.rawValue ?? NSNull(),
            "note": note ?? NSNull(), "ms_end_to_final": milliseconds(audioEnd, final),
            "ms_speech_finish": milliseconds(audioEnd, speechDone), "ms_polish": milliseconds(speechDone, final),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        print(String(decoding: data, as: UTF8.self))
        fflush(stdout)
    }
}

private func log(_ message: String) {
    FileHandle.standardError.write(Data("sim: \(message)\n".utf8))
}

/// The real panel, remembering how the utterance ended.
@MainActor
private final class RecordingPanel: LivePanelPresenting {
    private let panel = LivePanel { _ in }
    private(set) var last: PanelPhase?
    private(set) var hideDelay: TimeInterval = 0

    func show() { last = nil; panel.show() }
    func update(_ update: TranscriptUpdate) { panel.update(update) }
    func setPhase(_ phase: PanelPhase) { last = phase; panel.setPhase(phase) }
    func hide(after delay: TimeInterval) { hideDelay = delay; panel.hide(after: delay) }
}

@MainActor
private final class NoInserter: TextInserting {
    var isTrusted: Bool { true }
    func requestTrust() {}
    func currentTarget() -> InsertTarget? { nil }
    func insert(_ text: String, into target: InsertTarget?) async -> InsertOutcome { .inserted }
    func copy(_ text: String) {}
}

@MainActor
private final class NoHotkeys: HotkeyRegistering {
    func registerToggle(_ hotkey: Hotkey, handler: @escaping @MainActor () -> Void) throws {}
    func setCancelHandler(_ handler: (@MainActor () -> Void)?) {}
}

@MainActor
private final class MemorySettings: SettingsStoring {
    var settings: AppSettings
    var onChange: ((AppSettings) -> Void)?
    init(_ settings: AppSettings) { self.settings = settings }
}

@MainActor
private final class MemoryHistory: HistoryStoring {
    var entries: [HistoryEntry] = []
    func add(_ entry: HistoryEntry) { entries.append(entry) }
    func clear() { entries = [] }
}
