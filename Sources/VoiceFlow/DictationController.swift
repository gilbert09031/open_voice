import Foundation
import VoiceCore

/// Joins speech, polishing, insertion and the panel into one utterance at a time.
///
/// The presenter's `show()` must cancel any pending `hide(after:)`, otherwise the
/// previous utterance's hide would close the next utterance's panel.
@MainActor
public final class DictationController {
    public enum State: Sendable, Equatable { case idle, starting, listening, finishing, polishing, inserting }

    /// Suspends for the given seconds; throws when the surrounding task is cancelled.
    public typealias Delay = @Sendable (TimeInterval) async throws -> Void

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((State) -> Void)?
    public private(set) var lastResult: String?

    private static let listeningLimit: TimeInterval = 5 * 60
    private static let successHide: TimeInterval = 1.2
    private static let emptyHide: TimeInterval = 1.5
    private nonisolated static let noteHide: TimeInterval = 6
    /// Shorter transcripts are usually pasted as they are, so no process is started for them yet.
    private static let warmUpLength = 12

    private let speech: any SpeechService
    private let polish: any PolishService
    private let inserter: any TextInserting
    private let panel: any LivePanelPresenting
    private let hotkeys: any HotkeyRegistering
    private let settings: any SettingsStoring
    private let history: any HistoryStoring
    private let media: (any MediaPausing)?
    private let input: AudioInput
    private let delay: Delay

    /// Everything that belongs to one utterance. Dropping it ends the utterance.
    private final class Utterance {
        let polish: any PolishSession
        let keepHistory: Bool
        let mailbox = Mailbox()
        var speech: (any SpeechSession)?
        var target: InsertTarget?
        /// Set while polishing, which may take long.
        var raw: String?
        var finishRequested = false
        var warmedUp = false
        var pausedMedia = false
        var task: Task<Void, Never>?
        var limit: Task<Void, Never>?

        init(polish: any PolishSession, keepHistory: Bool) {
            self.polish = polish
            self.keepHistory = keepHistory
        }
    }

    /// Callbacks and tasks compare against this by identity, so a late one from an ended utterance does nothing.
    private var current: Utterance?

    public init(
        speech: any SpeechService,
        polish: any PolishService,
        inserter: any TextInserting,
        panel: any LivePanelPresenting,
        hotkeys: any HotkeyRegistering,
        settings: any SettingsStoring,
        history: any HistoryStoring,
        media: (any MediaPausing)? = nil,
        input: AudioInput = .microphone,
        delay: @escaping Delay = { try await Task.sleep(for: .seconds($0), tolerance: .seconds(1)) }
    ) {
        self.speech = speech
        self.polish = polish
        self.inserter = inserter
        self.panel = panel
        self.hotkeys = hotkeys
        self.settings = settings
        self.history = history
        self.media = media
        self.input = input
        self.delay = delay
    }

    public func toggle() {
        switch state {
        case .idle:
            start()
        case .starting:
            guard let utterance = current, !utterance.finishRequested else { return }
            utterance.finishRequested = true
            utterance.target = inserter.currentTarget()
        case .listening:
            guard let utterance = current else { return }
            utterance.target = inserter.currentTarget()
            finish(utterance)
        case .finishing, .polishing, .inserting:
            break
        }
    }

    public func cancel() {
        // Once insertion has begun the text may already be in the target app.
        guard let utterance = current, state != .inserting else { return }
        current = nil
        resumeMedia(for: utterance)
        if let raw = utterance.raw {
            // Giving up on polishing must not lose what was said.
            lastResult = raw
            if utterance.keepHistory { history.add(HistoryEntry(raw: raw, result: raw, engine: .raw)) }
        }
        utterance.task?.cancel()
        utterance.limit?.cancel()
        utterance.polish.cancel()
        if let session = utterance.speech {
            Task { await session.cancel() }
        }
        hotkeys.setCancelHandler(nil)
        panel.hide(after: 0)
        state = .idle
    }

    // MARK: Pipeline

    private func start() {
        let snapshot = settings.settings
        let utterance = Utterance(polish: polish.makeSession(snapshot.polishOptions), keepHistory: snapshot.keepHistory)
        current = utterance

        panel.show()
        panel.setPhase(.listening)
        panel.update(TranscriptUpdate())
        hotkeys.setCancelHandler { [weak self] in self?.cancel() }

        utterance.mailbox.deliver = { [weak self, weak utterance] update in
            guard let utterance else { return }
            self?.receive(update, for: utterance)
        }
        utterance.task = Task { [weak self, weak utterance, speech, input, mailbox = utterance.mailbox] in
            do {
                let session = try await speech.start(input) { mailbox.post($0) }
                if let self, let utterance, self.current === utterance {
                    self.didStart(utterance, session)
                } else {
                    await session.cancel()
                }
            } catch {
                guard let self, let utterance, self.current === utterance else { return }
                self.fail(utterance, message: Self.message(for: error))
            }
        }
        if snapshot.pauseMedia, let media {
            utterance.pausedMedia = true
            media.pause()
        }
        state = .starting
    }

    /// At most once per utterance, so playback the user changes later is left alone.
    private func resumeMedia(for utterance: Utterance) {
        guard utterance.pausedMedia else { return }
        utterance.pausedMedia = false
        media?.resume()
    }

    private func didStart(_ utterance: Utterance, _ session: any SpeechSession) {
        utterance.speech = session
        utterance.limit = Task { [weak self, weak utterance, delay] in
            do { try await delay(Self.listeningLimit) } catch { return }
            guard !Task.isCancelled, let self, let utterance,
                  self.current === utterance, self.state == .listening else { return }
            self.toggle()
        }
        state = .listening
        // `onStateChange` may have cancelled or toggled already.
        if utterance.finishRequested, current === utterance, state == .listening {
            finish(utterance)
        }
    }

    private func receive(_ update: TranscriptUpdate, for utterance: Utterance) {
        guard current === utterance, state == .starting || state == .listening || state == .finishing else { return }
        warmUp(utterance, ifSpoken: update.text)
        panel.update(update)
    }

    private func warmUp(_ utterance: Utterance, ifSpoken text: String) {
        guard !utterance.warmedUp,
              text.lazy.filter({ !$0.isWhitespace }).count > Self.warmUpLength else { return }
        utterance.warmedUp = true
        utterance.polish.warmUp()
    }

    private func finish(_ utterance: Utterance) {
        guard let session = utterance.speech else { return }
        utterance.limit?.cancel()
        utterance.task = Task { [weak self] in
            await self?.run(utterance, session)
        }
        resumeMedia(for: utterance)
        state = .finishing
    }

    private func run(_ utterance: Utterance, _ session: any SpeechSession) async {
        guard current === utterance else { return }

        let raw: String
        do {
            raw = try await session.finish()
        } catch {
            await session.cancel()
            guard current === utterance else { return }
            salvage(utterance, after: error)
            return
        }
        guard current === utterance else { return }

        if raw.isBlank {
            fail(utterance, message: "들린 말이 없어요", hideAfter: Self.emptyHide)
            return
        }

        utterance.raw = raw
        panel.update(TranscriptUpdate(finalized: raw))
        panel.setPhase(.polishing)
        state = .polishing
        guard current === utterance else { return }

        let result = await utterance.polish.polish(raw)
        guard current === utterance else { return }

        let text = result.text.isBlank ? raw : result.text
        lastResult = text
        var counted = settings.settings
        counted.countUses(in: text)
        settings.settings = counted
        state = .inserting
        let outcome = await inserter.insert(text, into: utterance.target)

        if utterance.keepHistory {
            history.add(HistoryEntry(raw: raw, result: text, engine: result.engine))
        }
        var note = result.note
        if case .copiedOnly(let reason) = outcome {
            // The paste failing matters more than why polishing fell back.
            note = reason.contains("복사") ? reason : "\(reason) (클립보드에 복사했어요)"
        }
        panel.setPhase(.done(text: text, note: note))
        end(hideAfter: note == nil ? Self.successHide : Self.noteHide)
    }

    /// The recognizer failed at the end: keep what was already heard on the clipboard instead of pasting a partial text.
    private func salvage(_ utterance: Utterance, after error: Error) {
        var message = Self.message(for: error)
        let heard = utterance.mailbox.latest.text
        if !heard.isBlank {
            lastResult = heard
            inserter.copy(heard)
            if utterance.keepHistory {
                history.add(HistoryEntry(raw: heard, result: heard, engine: .raw))
            }
            message += " 인식된 부분은 클립보드에 복사했어요."
        }
        fail(utterance, message: message)
    }

    private func fail(_ utterance: Utterance, message: String, hideAfter: TimeInterval = noteHide) {
        resumeMedia(for: utterance)
        utterance.polish.cancel()
        panel.setPhase(.failed(message: message))
        end(hideAfter: hideAfter)
    }

    /// Common end of an utterance that was not cancelled. Changes state last so that a re-entrant toggle is safe.
    private func end(hideAfter: TimeInterval) {
        current?.limit?.cancel()
        current = nil
        hotkeys.setCancelHandler(nil)
        panel.hide(after: hideAfter)
        state = .idle
    }

    private static func message(for error: Error) -> String {
        switch error as? SpeechError {
        case .microphoneDenied:
            return "마이크 권한이 없어요. 시스템 설정 > 개인정보 보호 및 보안 > 마이크에서 허용해 주세요."
        case .localeUnsupported:
            return "이 Mac에서는 한국어 음성 인식을 사용할 수 없어요."
        case .modelUnavailable:
            return "한국어 음성 인식 모델을 준비하지 못했어요. 인터넷 연결을 확인하고 다시 시도해 주세요."
        case .audioFailed:
            return "마이크 소리를 가져오지 못했어요. 입력 장치를 확인해 주세요."
        case nil:
            return "음성 인식에 실패했어요. 다시 시도해 주세요."
        }
    }
}

/// Moves transcript updates to the main thread in order, keeping at most one delivery queued.
private final class Mailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var newest = TranscriptUpdate()
    private var scheduled = false
    /// Set and called on the main thread only.
    var deliver: (@MainActor (TranscriptUpdate) -> Void)?

    var latest: TranscriptUpdate {
        lock.withLock { newest }
    }

    func post(_ update: TranscriptUpdate) {
        let schedule = lock.withLock {
            newest = update
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        DispatchQueue.main.async {
            let update = self.lock.withLock {
                self.scheduled = false
                return self.newest
            }
            MainActor.assumeIsolated { self.deliver?(update) }
        }
    }
}

private extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
