import Foundation
import VoiceCore
import VoiceFlow

/// A point where a fake suspends until the check opens it. Ignores task cancellation on purpose.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func with<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

final class FakeSpeechSession: SpeechSession, @unchecked Sendable {
    let text: String
    let error: SpeechError?
    let finishGate: Gate?
    let onUpdate: @Sendable (TranscriptUpdate) -> Void
    let finishes = Locked(0)
    let cancels = Locked(0)

    init(text: String, error: SpeechError?, finishGate: Gate?, onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) {
        self.text = text
        self.error = error
        self.finishGate = finishGate
        self.onUpdate = onUpdate
    }

    func finish() async throws -> String {
        finishes.with { $0 += 1 }
        await finishGate?.wait()
        if let error { throw error }
        return text
    }

    func cancel() async { cancels.with { $0 += 1 } }

    var isReleased: Bool { finishes.get() > 0 || cancels.get() > 0 }
}

final class FakeSpeech: SpeechService, @unchecked Sendable {
    struct Plan {
        var text = "안녕하세요"
        var startError: SpeechError?
        var finishError: SpeechError?
        var startGate: Gate?
        var finishGate: Gate?
    }
    let plan = Locked(Plan())
    let sessions = Locked<[FakeSpeechSession]>([])
    let starts = Locked(0)

    func start(_ input: AudioInput, onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) async throws -> any SpeechSession {
        let plan = plan.get()
        starts.with { $0 += 1 }
        await plan.startGate?.wait()
        if let error = plan.startError { throw error }
        let session = FakeSpeechSession(text: plan.text, error: plan.finishError, finishGate: plan.finishGate, onUpdate: onUpdate)
        sessions.with { $0.append(session) }
        return session
    }

    var session: FakeSpeechSession? { sessions.get().last }
}

final class FakePolishSession: PolishSession, @unchecked Sendable {
    let options: PolishOptions
    let note: String?
    let gate: Gate?
    let warmUps = Locked(0)
    let polished = Locked<[String]>([])
    let cancels = Locked(0)

    init(options: PolishOptions, note: String?, gate: Gate?) {
        self.options = options
        self.note = note
        self.gate = gate
    }

    func warmUp() { warmUps.with { $0 += 1 } }

    func polish(_ raw: String) async -> PolishResult {
        polished.with { $0.append(raw) }
        await gate?.wait()
        if let note { return PolishResult(text: raw, engine: .raw, note: note) }
        return PolishResult(text: "다듬은 " + raw, engine: .claude)
    }

    func cancel() { cancels.with { $0 += 1 } }

    var isReleased: Bool { !polished.get().isEmpty || cancels.get() > 0 }
}

final class FakePolish: PolishService, @unchecked Sendable {
    let note = Locked<String?>(nil)
    let gate = Locked<Gate?>(nil)
    let sessions = Locked<[FakePolishSession]>([])

    func makeSession(_ options: PolishOptions) -> any PolishSession {
        let session = FakePolishSession(options: options, note: note.get(), gate: gate.get())
        sessions.with { $0.append(session) }
        return session
    }

    var session: FakePolishSession? { sessions.get().last }
}

@MainActor final class FakeInserter: TextInserting {
    var isTrusted = true
    var target: InsertTarget? = InsertTarget(pid: 1, bundleID: "a", appName: "A")
    var outcome = InsertOutcome.inserted
    var gate: Gate?
    var inserted: [(text: String, target: InsertTarget?)] = []
    var copied: [String] = []

    func requestTrust() {}
    func currentTarget() -> InsertTarget? { target }
    func insert(_ text: String, into target: InsertTarget?) async -> InsertOutcome {
        inserted.append((text, target))
        await gate?.wait()
        return outcome
    }
    func copy(_ text: String) { copied.append(text) }
}

/// Models the presenter rule the controller relies on: `show()` drops a pending hide.
@MainActor final class FakePanel: LivePanelPresenting {
    var shows = 0
    var updates: [TranscriptUpdate] = []
    var phases: [PanelPhase] = []
    var hides: [TimeInterval] = []
    var pendingHide: TimeInterval?

    func show() { shows += 1; pendingHide = nil }
    func update(_ update: TranscriptUpdate) { updates.append(update) }
    func setPhase(_ phase: PanelPhase) { phases.append(phase) }
    func hide(after delay: TimeInterval) { hides.append(delay); pendingHide = delay }

    var failure: String? {
        if case .failed(let message) = phases.last { return message }
        return nil
    }
    var doneNote: String? {
        if case .done(_, let note) = phases.last { return note }
        return nil
    }
}

@MainActor final class FakeHotkeys: HotkeyRegistering {
    var escape: (@MainActor () -> Void)?
    var sets = 0
    var releases = 0

    func registerToggle(_ hotkey: Hotkey, handler: @escaping @MainActor () -> Void) throws {}
    func setCancelHandler(_ handler: (@MainActor () -> Void)?) {
        if handler == nil { releases += 1 } else { sets += 1 }
        escape = handler
    }
}

@MainActor final class FakeSettings: SettingsStoring {
    var settings = AppSettings()
    var onChange: ((AppSettings) -> Void)?
}

@MainActor final class FakeHistory: HistoryStoring {
    var entries: [HistoryEntry] = []
    func add(_ entry: HistoryEntry) { entries.append(entry) }
    func clear() { entries = [] }
}

@MainActor final class FakeMedia: MediaPausing {
    var calls: [String] = []
    func pause() { calls.append("pause") }
    func resume() { calls.append("resume") }
    func resumeBeforeQuit() { calls.append("quit") }
}

/// Replaces the safety-limit sleep: each call waits until fired or cancelled.
final class FakeClock: @unchecked Sendable {
    final class Sleep: @unchecked Sendable {
        let seconds: TimeInterval
        let state = Locked<(done: Bool, cancelled: Bool, waiter: CheckedContinuation<Void, Error>?)>((false, false, nil))
        init(_ seconds: TimeInterval) { self.seconds = seconds }

        func end(cancelled: Bool) {
            let waiter = state.with { s -> CheckedContinuation<Void, Error>? in
                guard !s.done else { return nil }
                s.done = true
                s.cancelled = cancelled
                defer { s.waiter = nil }
                return s.waiter
            }
            if cancelled { waiter?.resume(throwing: CancellationError()) } else { waiter?.resume() }
        }

        func wait() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let early = state.with { s -> Bool? in
                        if s.done { return s.cancelled }
                        s.waiter = continuation
                        return nil
                    }
                    if let cancelled = early {
                        if cancelled { continuation.resume(throwing: CancellationError()) } else { continuation.resume() }
                    }
                }
            } onCancel: { end(cancelled: true) }
        }
    }

    let sleeps = Locked<[Sleep]>([])

    var delay: DictationController.Delay {
        { [self] seconds in
            let sleep = Sleep(seconds)
            sleeps.with { $0.append(sleep) }
            try await sleep.wait()
        }
    }

    var pending: Int { sleeps.get().filter { !$0.state.get().done }.count }
}
