import Foundation
import VoiceCore

/// Listens for one spoken command and carries it out step by step.
@MainActor
public final class AgentController {
    public enum State: Sendable, Equatable { case idle, starting, listening, finishing, working, confirming }
    public typealias Delay = @Sendable (TimeInterval) async throws -> Void

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((State) -> Void)?

    private static let listeningLimit: TimeInterval = 60
    private static let maxSteps = 25
    private static let settle: TimeInterval = 0.35

    /// A named function on purpose: as a closure in the default argument, `Task.sleep(for:)` crashed the Swift runtime.
    public nonisolated static func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
    }

    private let speech: any SpeechService
    private let brains: any AgentBrainMaking
    private let screen: any ScreenControlling
    private let panel: any AgentPanelPresenting
    private let hotkeys: any HotkeyRegistering
    private let settings: any SettingsStoring
    private let runs: any AgentRunStoring
    private let input: AudioInput
    private let delay: Delay

    /// Everything that belongs to one command. Dropping it ends the command.
    private final class Session {
        let brain: any AgentBrain
        let model: AgentModel
        let blocked: [String]
        let keepHistory: Bool
        var speech: (any SpeechSession)?
        var task: Task<Void, Never>?
        var limit: Task<Void, Never>?
        var finishRequested = false
        var warmedUp = false
        var command = ""
        var steps = 0
        var started = ContinuousClock.now
        var waited = Duration.zero
        var decision: CheckedContinuation<Bool, Never>?

        init(brain: any AgentBrain, settings: AppSettings) {
            self.brain = brain
            model = settings.agentModel
            blocked = settings.agentBlockedApps
            keepHistory = settings.keepHistory
        }
        var seconds: TimeInterval { (started.duration(to: .now) - waited) / .seconds(1) }
    }

    /// Late callbacks compare against this by identity and then do nothing.
    private var current: Session?

    public init(speech: any SpeechService, brains: any AgentBrainMaking, screen: any ScreenControlling,
                panel: any AgentPanelPresenting, hotkeys: any HotkeyRegistering, settings: any SettingsStoring,
                runs: any AgentRunStoring, input: AudioInput = .microphone,
                delay: @escaping Delay = AgentController.sleep) {
        self.speech = speech
        self.brains = brains
        self.screen = screen
        self.panel = panel
        self.hotkeys = hotkeys
        self.settings = settings
        self.runs = runs
        self.input = input
        self.delay = delay
        panel.onDecision = { [weak self] in self?.decide($0) }
    }

    /// Starts listening, or ends listening and starts working. Does nothing while working: Escape stops that.
    public func toggle() {
        switch state {
        case .idle: listen()
        case .starting: current?.finishRequested = true
        case .listening: if let current { finish(current) }
        case .finishing, .working, .confirming: break
        }
    }

    public func cancel() {
        guard let session = current else { return }
        if state == .working || state == .confirming { record(session, .stopped, "사용자가 중단") }
        current = nil
        session.task?.cancel()
        session.limit?.cancel()
        session.decision?.resume(returning: false)
        session.decision = nil
        session.brain.stop()
        if let speech = session.speech { Task { await speech.cancel() } }
        screen.finish()
        hotkeys.setCancelHandler(nil)
        panel.hide(after: 0)
        state = .idle
    }

    // MARK: Listening

    private func open() -> Session {
        let snapshot = settings.settings
        let session = Session(brain: brains.make(snapshot.agentModel), settings: snapshot)
        current = session
        panel.show()
        hotkeys.setCancelHandler { [weak self] in self?.cancel() }
        return session
    }

    private func listen() {
        let session = open()
        panel.setPhase(.listening)
        session.task = Task { [weak self, weak session, speech, input] in
            do {
                let started = try await speech.start(input) { update in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(update, session) } }
                }
                if let self, let session, self.current === session {
                    self.didStart(session, started)
                } else {
                    await started.cancel()
                }
            } catch {
                guard let self, let session, self.current === session else { return }
                self.end(session, .failed, error as? SpeechError == .microphoneDenied
                    ? "마이크 권한이 없어요. 시스템 설정에서 허용해 주세요." : "음성 인식을 시작하지 못했어요.", keep: false)
            }
        }
        state = .starting
    }

    private func didStart(_ session: Session, _ started: any SpeechSession) {
        session.speech = started
        session.limit = Task { [weak self, weak session, delay] in
            do { try await delay(Self.listeningLimit) } catch { return }
            guard let self, let session, self.current === session, self.state == .listening else { return }
            self.finish(session)
        }
        state = .listening
        if session.finishRequested, current === session { finish(session) }
    }

    private func receive(_ update: TranscriptUpdate, _ session: Session?) {
        guard let session, current === session, [.starting, .listening, .finishing].contains(state) else { return }
        // Only once something was said: an accidental tap must not start a process.
        if !session.warmedUp, update.text.count > 3 {
            session.warmedUp = true
            session.brain.warmUp()
        }
        panel.update(update)
    }

    private func finish(_ session: Session) {
        guard let speech = session.speech else { return }
        session.limit?.cancel()
        session.task = Task { [weak self] in
            let text = try? await speech.finish()
            if text == nil { await speech.cancel() }
            guard let self, self.current === session else { return }
            guard let text, !text.allSatisfy(\.isWhitespace) else {
                self.end(session, .failed, text == nil ? "음성 인식에 실패했어요. 다시 시도해 주세요." : "들린 말이 없어요", keep: false)
                return
            }
            await self.work(session, text)
        }
        state = .finishing
    }

    /// For checks: runs a command without speech.
    @_spi(Checks) public func run(_ command: String) async {
        guard state == .idle else { return }
        let session = open()
        let task = Task { await self.work(session, command) }
        session.task = task
        await task.value
    }

    // MARK: Working

    private func work(_ session: Session, _ command: String) async {
        session.command = command
        session.started = .now
        panel.update(TranscriptUpdate(finalized: command))
        panel.setPhase(.working(step: "화면을 읽는 중"))
        state = .working
        do {
            let message = try await carryOut(session)
            if current === session { end(session, .done, message) }
        } catch let error as AgentError {
            if current === session { end(session, .failed, error.message) }
        } catch {
            // Cancelled: `cancel()` has already cleaned up.
            if current === session { end(session, .stopped, "중단했어요") }
        }
    }

    private func carryOut(_ session: Session) async throws -> String {
        guard var app = screen.frontmost() else {
            throw AgentError("조작할 앱을 앞에 두고 다시 말씀해 주세요")
        }
        var view = try await look(app, session)
        var message = AgentPrompt.first(command: session.command, screen: view)
        var previous: (action: AgentAction, text: String)?
        var repeats = 0, invalid = 0

        while session.steps < Self.maxSteps {
            session.steps += 1
            panel.setPhase(.working(step: "다음 동작을 정하는 중"))
            let reply = try await session.brain.ask(message)
            try check(session)

            guard let action = AgentAction.parse(reply)?.withoutRepeat(on: view) else {
                invalid += 1
                if invalid == 3 { throw AgentError("모델의 답을 이해하지 못했어요") }
                message = "Result: your reply was not one valid JSON action. Reply with the JSON object only."
                continue
            }
            if case .done(let text) = action { return text }
            if case .fail(let text) = action { throw AgentError(text) }

            if let previous, previous.action == action, previous.text == view.text, action != .wait {
                repeats += 1
                // Scrolling a canvas works without changing what can be read.
                if repeats == (action.isScroll ? 10 : 3) { throw AgentError("같은 동작이 통하지 않아 멈췄어요") }
            } else {
                repeats = 0
            }
            previous = (action, view.text)

            // The answer was about the screen that was read. If the user has moved on, do nothing there.
            try requireFront(app)
            let did = AgentPrompt.summary(action, on: view)
            var result = "\(did): ok"
            do {
                try await perform(action, view, session, insist: repeats > 0)
            } catch let error as Stop {
                throw AgentError(error.message)
            } catch let error as AgentError {
                result = "\(did): failed, \(error.message)"
            }
            try check(session)
            try await delay(action == .wait ? 1 : Self.settle)
            try check(session)

            // An action may bring another app forward, such as a link opening the browser.
            guard let next = screen.frontmost() else { throw AgentError("앞에 있는 앱을 알 수 없어 멈췄어요") }
            app = next
            let before = view.text
            view = try await look(app, session)
            try check(session)
            if action.isScroll, result.hasSuffix(": ok"), view.text == before {
                result += ", but the list is the same: either this is the end, or the app draws its contents without listing them. "
                    + "Do not scroll again to check; reply done if the user only asked to scroll."
            }
            message = AgentPrompt.next(result: result, screen: view)
        }
        throw AgentError("\(Self.maxSteps)단계 안에 끝내지 못해 멈췄어요")
    }

    /// Ends the whole command instead of being reported to the model.
    private struct Stop: Error { var message: String }

    private func look(_ app: InsertTarget, _ session: Session) async throws -> Screen {
        if AgentPolicy.isBlocked(app.bundleID, session.blocked) { return .blocked(app) }
        return try await screen.read(app)
    }

    private func perform(_ action: AgentAction, _ view: Screen, _ session: Session, insist: Bool) async throws {
        if case .openApp(let name) = action {
            let (bundleID, url) = try screen.locate(app: name)
            if AgentPolicy.isBlocked(bundleID, session.blocked) {
                throw Stop(message: "\(name)은(는) 조작하지 않도록 설정된 앱이에요")
            }
            panel.setPhase(.working(step: AgentPolicy.describe(action, on: view)))
            try await screen.open(url)
            return
        }
        if view.isBlocked, action != .wait { throw Stop(message: "\(view.app.appName)은(는) 조작하지 않도록 설정된 앱이에요") }
        switch action {
        case .click(let id), .type(let id, _, _):
            guard view.elements[id] != nil else { throw AgentError("no element \(id) on the newest screen") }
        default: break
        }

        if let question = AgentPolicy.question(action, on: view) {
            guard await ask(question, session) else {
                try check(session)
                throw Stop(message: "허용하지 않아 멈췄어요")
            }
            try check(session)
            guard screen.frontmost()?.pid == view.app.pid else { throw Stop(message: "앱이 바뀌어 멈췄어요") }
        }
        panel.setPhase(.working(step: AgentPolicy.describe(action, on: view)))
        try await screen.perform(action, on: view, insist: insist)
    }

    private func ask(_ question: String, _ session: Session) async -> Bool {
        let asked = ContinuousClock.now
        panel.setPhase(.confirm(question: question))
        state = .confirming
        let allowed = await withCheckedContinuation { continuation in
            if current === session { session.decision = continuation } else { continuation.resume(returning: false) }
        }
        session.waited += asked.duration(to: .now)
        if current === session { state = .working }
        return allowed
    }

    private func decide(_ allowed: Bool) {
        guard let session = current, let decision = session.decision else { return }
        session.decision = nil
        decision.resume(returning: allowed)
    }

    private func requireFront(_ app: InsertTarget) throws {
        guard screen.frontmost()?.pid == app.pid else { throw AgentError("앱이 바뀌어 멈췄어요") }
    }

    private func check(_ session: Session) throws {
        if current !== session || Task.isCancelled { throw CancellationError() }
    }

    private func record(_ session: Session, _ outcome: AgentRun.Outcome, _ message: String) {
        guard session.keepHistory, !session.command.isEmpty else { return }
        runs.add(AgentRun(model: session.model, command: session.command, outcome: outcome, message: message,
                          steps: session.steps, seconds: session.seconds))
    }

    /// Changes state last, so that a re-entrant toggle is safe.
    private func end(_ session: Session, _ outcome: AgentRun.Outcome, _ message: String, keep: Bool = true) {
        if keep { record(session, outcome, message) }
        current = nil
        session.limit?.cancel()
        session.brain.stop()
        screen.finish()
        hotkeys.setCancelHandler(nil)
        panel.setPhase(outcome == .done ? .done(text: message, note: nil) : .failed(message: message))
        panel.hide(after: 6)
        state = .idle
    }
}
