import Foundation
@_spi(Checks) import VoiceAgent
import VoiceCore

@MainActor final class FakePanel: AgentPanelPresenting {
    var onDecision: ((Bool) -> Void)?
    var phases: [PanelPhase] = []
    var hidden: TimeInterval?
    /// Answers questions at once when set.
    var answer: Bool?
    var questions: [String] = []
    var onQuestion: (() -> Void)?
    func show() { hidden = nil }
    func update(_ update: TranscriptUpdate) {}
    func setPhase(_ phase: PanelPhase) {
        phases.append(phase)
        guard case .confirm(let question) = phase else { return }
        questions.append(question)
        DispatchQueue.main.async {
            self.onQuestion?()
            if let answer = self.answer { self.onDecision?(answer) }
        }
    }
    func hide(after delay: TimeInterval) { hidden = delay }
}

@MainActor final class FakeHotkeys: HotkeyRegistering {
    var cancel: (@MainActor () -> Void)?
    func registerToggle(_ hotkey: Hotkey, handler: @escaping @MainActor () -> Void) throws {}
    func setCancelHandler(_ handler: (@MainActor () -> Void)?) { cancel = handler }
}

@MainActor final class FakeSettings: SettingsStoring {
    var settings = AppSettings()
    var onChange: ((AppSettings) -> Void)?
}

@MainActor final class FakeRuns: AgentRunStoring {
    var runs: [AgentRun] = []
    func add(_ run: AgentRun) { runs.insert(run, at: 0) }
    func clear() { runs = [] }
}

final class FakeSpeech: SpeechService, SpeechSession, @unchecked Sendable {
    var text = ""
    var cancelled = false
    func start(_ input: AudioInput, onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) async throws -> any SpeechSession {
        onUpdate(TranscriptUpdate(volatile: text))
        return self
    }
    func finish() async throws -> String { text }
    func cancel() async { cancelled = true }
}

/// Replays fixed replies.
final class Script: AgentBrainMaking, AgentBrain, @unchecked Sendable {
    var replies: [String]
    var received: [String] = []
    var stops = 0, warmUps = 0
    var onAsk: (@MainActor () -> Void)?
    /// Never answers until stopped.
    var hangs = false
    init(_ replies: [String]) { self.replies = replies }
    func make(_ model: AgentModel) -> any AgentBrain { self }
    func warmUp() { warmUps += 1 }
    func ask(_ message: String) async throws -> String {
        received.append(message)
        if let onAsk { await onAsk() }
        if hangs {
            try? await Task.sleep(for: .seconds(30))
            throw AgentError("중단했어요")
        }
        return replies.isEmpty ? #"{"action":"done","message":"끝"}"# : replies.removeFirst()
    }
    func stop() { stops += 1 }
}

/// A small notes app in memory.
@MainActor final class FakeNotes: ScreenControlling {
    struct Note: Equatable { var title: String, body: String }
    static let original = [Note(title: "회의록 12월 14일", body: "예산 확정"), Note(title: "회의록 12월 16일", body: "일정 미정"),
                           Note(title: "장보기 (지난주)", body: "빵")]
    var notes = FakeNotes.original
    var app = InsertTarget(pid: 100, bundleID: "test.notes", appName: "메모")
    var editing = false, index: Int?
    var title = "", body = ""
    var performed: [AgentAction] = []
    var insisted = 0, opened: [String] = [], reads = 0, finished = 0
    var stuck = false, opaque = false
    private var targets: [Int: () -> Void] = [:]

    func frontmost() -> InsertTarget? { app }

    func read(_ app: InsertTarget) async throws -> Screen {
        reads += 1
        targets = [:]
        if opaque { return Screen(app: app, text: "App: \(app.appName)") }
        var elements: [Int: ScreenElement] = [:], lines = ["App: \(app.appName)"]
        func add(_ element: ScreenElement, _ action: @escaping () -> Void = {}) {
            let id = elements.count + 1
            elements[id] = element
            targets[id] = action
            lines.append("[\(id)] \(element.role) \"\(element.label)\"" + (element.value.isEmpty ? "" : " value=\"\(element.value)\""))
        }
        if editing {
            add(ScreenElement(role: "textfield", label: "제목", value: title, isText: true))
            add(ScreenElement(role: "textarea", label: "본문", value: body, isText: true, isMultiline: true))
            add(ScreenElement(role: "button", label: "뒤로")) { self.editing = false }
            add(ScreenElement(role: "button", label: "저장")) {
                let note = Note(title: self.title, body: self.body)
                if let index = self.index { self.notes[index] = note } else { self.notes.append(note) }
                self.editing = false
            }
        } else {
            add(ScreenElement(role: "button", label: "새 메모")) { self.edit(nil) }
            for (index, note) in notes.enumerated() {
                add(ScreenElement(role: "button", label: "\(note.title) 열기")) { self.edit(index) }
                add(ScreenElement(role: "button", label: "\(note.title) 삭제")) { self.notes.remove(at: index) }
            }
        }
        return Screen(app: app, text: lines.joined(separator: "\n"), elements: elements)
    }

    private func edit(_ index: Int?) {
        self.index = index
        title = index.map { notes[$0].title } ?? ""
        body = index.map { notes[$0].body } ?? ""
        editing = true
    }

    func perform(_ action: AgentAction, on screen: Screen, insist: Bool) async throws {
        performed.append(action)
        if insist { insisted += 1 }
        if stuck { return }
        switch action {
        case .click(let id): targets[id]?()
        case .type(let id, let text, let append):
            if id == 1 { title = append ? title + text : text } else if id == 2 { body = append ? body + text : text }
        default: break
        }
    }

    func locate(app name: String) throws -> (bundleID: String?, url: URL) {
        (name == "카카오톡" ? "com.kakao.KakaoTalkMac" : "test.\(name)", URL(filePath: "/Applications/\(name).app"))
    }
    func open(_ url: URL) async throws { opened.append(url.lastPathComponent) }
    func finish() { finished += 1 }
}

@MainActor struct Bench {
    let panel = FakePanel(), hotkeys = FakeHotkeys(), settings = FakeSettings(), runs = FakeRuns(), speech = FakeSpeech(), app = FakeNotes()
    let controller: AgentController
    init(_ brains: any AgentBrainMaking, delay: AgentController.Delay? = { if $0 > 5 { try await Task.sleep(for: .seconds($0)) } }) {
        if let delay {
            controller = AgentController(speech: speech, brains: brains, screen: app, panel: panel, hotkeys: hotkeys,
                                         settings: settings, runs: runs, delay: delay)
        } else {
            controller = AgentController(speech: speech, brains: brains, screen: app, panel: panel, hotkeys: hotkeys,
                                         settings: settings, runs: runs)
        }
    }
}
