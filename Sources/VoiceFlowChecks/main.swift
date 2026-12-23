import Foundation
import VoiceCore
import VoiceFlow

var failures = 0

@MainActor func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL") \(name)")
    if !condition { failures += 1 }
}

/// Waits for asynchronous work; the deadline only matters when a check is going to fail.
@MainActor func until(_ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(3)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

/// Gives late callbacks a chance to run before asserting that they did nothing.
@MainActor func settle() async { try? await Task.sleep(for: .milliseconds(30)) }

@MainActor final class Rig {
    let speech = FakeSpeech()
    let polish = FakePolish()
    let inserter = FakeInserter()
    let panel = FakePanel()
    let hotkeys = FakeHotkeys()
    let settings = FakeSettings()
    let history = FakeHistory()
    let media = FakeMedia()
    let clock = FakeClock()
    var states: [DictationController.State] = []
    lazy var controller: DictationController = {
        let c = DictationController(speech: speech, polish: polish, inserter: inserter, panel: panel,
                                    hotkeys: hotkeys, settings: settings, history: history,
                                    media: media, delay: clock.delay)
        c.onStateChange = { [unowned self] in states.append($0) }
        return c
    }()

    func listen() async -> Bool {
        controller.toggle()
        return await until { controller.state == .listening }
    }
    func finishAndWait() async -> Bool {
        controller.toggle()
        return await until { controller.state == .idle }
    }
    /// Every session was finished or cancelled, Escape is free and no sleep is left.
    var isClean: Bool {
        speech.sessions.get().allSatisfy(\.isReleased) && polish.sessions.get().allSatisfy(\.isReleased)
            && hotkeys.escape == nil && clock.pending == 0
    }
}

@MainActor func happyPath() async {
    let r = Rig()
    r.controller.toggle()
    check("toggle shows the panel and sets Escape at once", r.panel.shows == 1 && r.hotkeys.escape != nil && r.controller.state == .starting)
    _ = await until { r.controller.state == .listening }
    check("no warm-up before speech", r.polish.session?.warmUps.get() == 0)
    r.speech.session?.onUpdate(TranscriptUpdate(volatile: "  "))
    await settle()
    check("blank transcript does not warm up", r.polish.session?.warmUps.get() == 0)
    let twelve = "가나 다라 마바 사아 자차 카타"
    r.speech.session?.onUpdate(TranscriptUpdate(volatile: twelve))
    _ = await until { r.panel.updates.last?.text == twelve }
    check("12 non-space characters do not warm up", r.polish.session?.warmUps.get() == 0)
    r.speech.session?.onUpdate(TranscriptUpdate(finalized: twelve, volatile: "파"))
    _ = await until { r.panel.updates.last?.text == twelve + "파" }
    check("13th character warms up (finalized + volatile)", r.polish.session?.warmUps.get() == 1)
    r.speech.session?.onUpdate(TranscriptUpdate(finalized: twelve, volatile: "파하 그리고 더"))
    _ = await until { r.panel.updates.last?.text == twelve + "파하 그리고 더" }
    check("warm-up only once", r.polish.session?.warmUps.get() == 1)
    let atStop = InsertTarget(pid: 7, bundleID: "b", appName: "B")
    r.inserter.target = atStop
    r.controller.toggle()
    r.inserter.target = InsertTarget(pid: 9, bundleID: "c", appName: "C")
    check("done", await until { r.controller.state == .idle })
    check("states in order", r.states == [.starting, .listening, .finishing, .polishing, .inserting, .idle])
    check("polished text inserted into the target captured at toggle",
          r.inserter.inserted.count == 1 && r.inserter.inserted[0].text == "다듬은 안녕하세요" && r.inserter.inserted[0].target == atStop)
    check("lastResult and history", r.controller.lastResult == "다듬은 안녕하세요" && r.history.entries.map(\.raw) == ["안녕하세요"])
    check("done panel without note hides after 1.2s", r.panel.phases.last == .done(text: "다듬은 안녕하세요", note: nil) && r.panel.hides == [1.2])
    check("Escape released once, nothing left", r.hotkeys.releases == 1 && r.isClean)

    // Next toggle while the done panel is still up.
    check("new utterance starts while done panel shows", await r.listen())
    check("old hide cannot close the new panel", r.panel.pendingHide == nil && r.panel.shows == 2 && r.panel.hides.count == 1)
    r.controller.cancel()
}

@MainActor func togglesDuringWork() async {
    let r = Rig()
    let start = Gate(), finish = Gate(), polish = Gate(), insert = Gate()
    r.speech.plan.with { $0.startGate = start; $0.finishGate = finish }
    r.polish.gate.with { $0 = polish }
    r.inserter.gate = insert
    r.controller.toggle()
    let atStop = r.inserter.target
    r.controller.toggle()
    r.inserter.target = nil
    r.controller.toggle()
    await settle()
    check("toggle during starting waits for start", r.controller.state == .starting)
    start.open()
    check("...then finishes at once", await until { r.controller.state == .finishing })
    r.controller.toggle()
    finish.open()
    _ = await until { r.controller.state == .polishing }
    r.controller.toggle()
    polish.open()
    _ = await until { r.controller.state == .inserting && !r.inserter.inserted.isEmpty }
    r.controller.toggle()
    r.hotkeys.escape?()
    check("Escape and toggle ignored while inserting", r.controller.state == .inserting && r.hotkeys.escape != nil)
    insert.open()
    _ = await until { r.controller.state == .idle }
    await settle()
    check("toggles during finishing/polishing/inserting ignored",
          r.speech.starts.get() == 1 && r.inserter.inserted.count == 1 && r.inserter.inserted[0].target == atStop && r.isClean)
}

@MainActor func cancels() async {
    do {
        let r = Rig()
        let start = Gate()
        r.speech.plan.with { $0.startGate = start }
        r.controller.toggle()
        _ = await until { r.speech.starts.get() == 1 }
        r.hotkeys.escape?()
        check("cancel while starting: idle, Escape released, panel hidden",
              r.controller.state == .idle && r.hotkeys.escape == nil && r.panel.hides == [0])
        start.open()
        check("start completing after cancel gets its session cancelled", await until { r.speech.session?.cancels.get() == 1 })
        await settle()
        check("...and nothing else happens", r.controller.state == .idle && r.inserter.inserted.isEmpty && r.clock.sleeps.get().isEmpty && r.isClean)
    }
    do {
        let r = Rig()
        _ = await r.listen()
        _ = await until { r.clock.pending == 1 }
        let session = r.speech.session!
        session.onUpdate(TranscriptUpdate(volatile: "늦은"))
        r.controller.cancel()
        r.controller.cancel()
        let updates = r.panel.updates.count
        session.onUpdate(TranscriptUpdate(volatile: "더 늦은"))
        check("cancel while listening cancels session", await until { session.cancels.get() == 1 && r.clock.pending == 0 })
        await settle()
        check("late transcript ignored, no warm-up", r.panel.updates.count == updates && r.polish.session?.warmUps.get() == 0)
        check("...released once, nothing pasted", r.hotkeys.releases == 1 && r.inserter.inserted.isEmpty && r.isClean)
    }
    for (name, phase) in [("finishing", DictationController.State.finishing), ("polishing", .polishing)] {
        let r = Rig()
        let gate = Gate()
        if phase == .finishing { r.speech.plan.with { $0.finishGate = gate } } else { r.polish.gate.with { $0 = gate } }
        _ = await r.listen()
        r.controller.toggle()
        _ = await until { r.controller.state == phase && (phase == .finishing ? r.speech.session!.finishes.get() == 1 : !r.polish.session!.polished.get().isEmpty) }
        r.hotkeys.escape?()
        let phases = r.panel.phases.count
        check("cancel while \(name): idle, processes cancelled",
              await until { r.controller.state == .idle && r.speech.session!.cancels.get() + r.speech.session!.finishes.get() > 0 && r.polish.session!.cancels.get() == 1 })
        gate.open()
        await settle()
        check("cancel while \(name): late result ignored",
              r.inserter.inserted.isEmpty && r.panel.phases.count == phases && r.isClean)
        let kept = phase == .polishing
        check("cancel while \(name): \(kept ? "words kept for the menu and history" : "nothing kept")",
              (r.controller.lastResult != nil) == kept && r.history.entries.count == (kept ? 1 : 0))
    }
    do {
        let r = Rig()
        r.controller.cancel()
        check("cancel while idle does nothing", r.panel.hides.isEmpty && r.hotkeys.releases == 0)
    }
}

@MainActor func errorsAndNotes() async {
    let startErrors: [(SpeechError, String)] = [
        (.microphoneDenied, "시스템 설정 > 개인정보 보호 및 보안 > 마이크"), (.localeUnsupported, "한국어"),
        (.modelUnavailable("x"), "모델"), (.audioFailed("x"), "마이크 소리"),
    ]
    for (error, fragment) in startErrors {
        let r = Rig()
        r.speech.plan.with { $0.startError = error }
        r.controller.toggle()
        _ = await until { r.controller.state == .idle }
        check("start error \(error): Korean message, cleaned up",
              r.panel.failure?.contains(fragment) == true && r.panel.hides == [6] && r.polish.session?.warmUps.get() == 0 && r.isClean)
    }
    do {
        let r = Rig()
        r.speech.plan.with { $0.finishError = .audioFailed("x") }
        _ = await r.listen()
        r.speech.session?.onUpdate(TranscriptUpdate(finalized: "들은 말"))
        _ = await r.finishAndWait()
        check("finish error keeps heard text on clipboard and lastResult, no paste",
              r.inserter.copied == ["들은 말"] && r.controller.lastResult == "들은 말" && r.inserter.inserted.isEmpty
              && r.panel.failure?.contains("복사") == true && r.isClean)
    }
    do {
        let r = Rig()
        r.speech.plan.with { $0.text = "  \n" }
        _ = await r.listen()
        _ = await r.finishAndWait()
        check("empty transcript: no polish or paste, short message, quick hide",
              r.polish.session?.polished.get() == [] && r.polish.session?.cancels.get() == 1 && r.polish.session?.warmUps.get() == 0
              && r.inserter.inserted.isEmpty && r.panel.failure == "들린 말이 없어요" && r.panel.hides == [1.5] && r.isClean)
    }
    do {
        let r = Rig()
        r.polish.note.with { $0 = "다듬기 실패" }
        _ = await r.listen()
        _ = await r.finishAndWait()
        check("polish fallback note shown for 6s", r.panel.doneNote == "다듬기 실패" && r.panel.hides == [6] && r.history.entries.first?.engine == .raw)
    }
    for note in [nil, "다듬기 실패"] as [String?] {
        let r = Rig()
        r.polish.note.with { $0 = note }
        r.inserter.outcome = .copiedOnly(reason: "손쉬운 사용 권한이 필요해요")
        _ = await r.listen()
        _ = await r.finishAndWait()
        check("copiedOnly (polish note: \(note != nil)) says text was copied",
              r.panel.doneNote?.contains("손쉬운 사용") == true && r.panel.doneNote?.contains("복사") == true
              && r.panel.hides == [6] && r.controller.lastResult != nil && r.history.entries.count == 1)
    }
}

@MainActor func snapshotAndLimit() async {
    let r = Rig()
    r.settings.settings.engine = .codex
    r.settings.settings.keepHistory = false
    _ = await r.listen()
    r.settings.settings.engine = .raw
    r.settings.settings.keepHistory = true
    check("one safety sleep of 5 minutes", await until { r.clock.sleeps.get().count == 1 } && r.clock.sleeps.get()[0].seconds == 300)
    r.clock.sleeps.get()[0].end(cancelled: false)
    check("limit ends listening and inserts", await until { r.controller.state == .idle && r.inserter.inserted.count == 1 })
    check("settings snapshot from utterance start", r.polish.session?.options.engine == .codex && r.history.entries.isEmpty && r.isClean)
    _ = await r.listen()
    _ = await until { r.clock.sleeps.get().count == 2 }
    _ = await r.finishAndWait()
    check("limit sleep cancelled when utterance ends", await until { r.clock.pending == 0 } && r.clock.sleeps.get()[1].state.get().cancelled)
}

@MainActor func mediaPausing() async {
    let both = ["pause", "resume"]
    do {
        let r = Rig()
        let start = Gate(), finish = Gate()
        r.speech.plan.with { $0.startGate = start; $0.finishGate = finish }
        r.controller.toggle()
        check("media paused once at start, before recording is ready", r.controller.state == .starting && r.media.calls == ["pause"])
        start.open()
        _ = await until { r.controller.state == .listening }
        check("media stays paused while listening", r.media.calls == ["pause"])
        r.controller.toggle()
        check("media resumed when finishing begins, before polishing",
              r.controller.state == .finishing && r.media.calls == both && r.polish.session?.polished.get() == [])
        finish.open()
        _ = await until { r.controller.state == .idle }
        check("media resumed only once", r.media.calls == both && r.inserter.inserted.count == 1)
        _ = await r.listen()
        r.controller.cancel()
        r.controller.cancel()
        check("media resumed on cancel, once", r.media.calls == both + both)
    }
    do {
        let r = Rig()
        let start = Gate()
        r.speech.plan.with { $0.startGate = start }
        r.controller.toggle()
        r.controller.cancel()
        check("media resumed on cancel while starting", r.media.calls == both)
        start.open()
        _ = await until { r.speech.session?.cancels.get() == 1 }
    }
    do {
        let r = Rig()
        r.speech.plan.with { $0.startError = .microphoneDenied }
        r.controller.toggle()
        _ = await until { r.controller.state == .idle }
        check("media resumed on start error", r.media.calls == both)
    }
    do {
        let r = Rig()
        r.speech.plan.with { $0.finishError = .audioFailed("x") }
        _ = await r.listen()
        _ = await r.finishAndWait()
        check("media resumed once on finish error", r.panel.failure != nil && r.media.calls == both)
    }
    do {
        let r = Rig()
        _ = await r.listen()
        _ = await until { r.clock.pending == 1 }
        r.clock.sleeps.get().first?.end(cancelled: false)
        _ = await until { r.controller.state == .idle }
        check("media resumed at the 5-minute limit", r.media.calls == both)
    }
    do {
        let r = Rig()
        _ = await r.listen()
        r.settings.settings.pauseMedia = false
        _ = await r.finishAndWait()
        check("media resumed although the setting was turned off meanwhile", r.media.calls == both)
        _ = await r.listen()
        _ = await r.finishAndWait()
        _ = await r.listen()
        r.controller.cancel()
        check("media untouched when the setting is off", r.media.calls == both)
    }
}

/// Synchronous on purpose: nothing can be delivered on the main thread until it returns.
func postWhileBlockingMain(_ session: FakeSpeechSession) {
    let posted = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        for i in 1...1000 { session.onUpdate(TranscriptUpdate(volatile: String(i))) }
        posted.signal()
    }
    _ = posted.wait(timeout: .now() + 3)
}

@MainActor func ordering() async {
    let r = Rig()
    _ = await r.listen()
    let session = r.speech.session!
    let before = r.panel.updates.count
    // The main actor is blocked while another thread posts, so only the newest may arrive.
    postWhileBlockingMain(session)
    await settle()
    check("burst collapses to the newest update", r.panel.updates.dropFirst(before).map(\.text) == ["1000"])

    let start = r.panel.updates.count
    DispatchQueue.global().async {
        for i in 1...2000 { session.onUpdate(TranscriptUpdate(volatile: String(i))) }
    }
    _ = await until { r.panel.updates.last?.text == "2000" }
    await settle()
    let seen = r.panel.updates.dropFirst(start).compactMap { Int($0.text) }
    check("concurrent updates arrive in order, ending with the last", seen.last == 2000 && zip(seen, seen.dropFirst()).allSatisfy { $0 <= $1 })
    check("short updates never warmed up", r.polish.session?.warmUps.get() == 0)
    r.controller.cancel()
}

@MainActor func stress() async {
    do {
        let r = Rig()
        for _ in 0..<100 { r.controller.toggle() }
        _ = await until { r.controller.state == .idle }
        await settle()
        check("100 synchronous toggles: one balanced utterance", r.speech.starts.get() == 1 && r.inserter.inserted.count == 1 && r.isClean)
    }
    do {
        let r = Rig()
        for i in 0..<100 {
            r.controller.toggle()
            if i % 7 == 3 { r.controller.cancel() }
            if i % 3 == 0 { await Task.yield() }
            if i % 11 == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        r.controller.cancel()
        _ = await until { r.controller.state == .idle && r.speech.sessions.get().count == r.speech.starts.get() && r.isClean }
        await settle()
        check("100 toggles with cancels and yields: no unbalanced session (\(r.speech.starts.get()) starts)",
              r.controller.state == .idle && r.speech.sessions.get().count == r.speech.starts.get() && r.isClean
              && r.hotkeys.sets == r.hotkeys.releases && r.polish.sessions.get().allSatisfy { $0.warmUps.get() <= 1 })
    }
}

private struct Weak { weak var object: AnyObject? }

@MainActor func deallocation() async {
    var weaks: [Weak] = []
    func run(_ end: Int) async {
        let r = Rig()
        _ = await r.listen()
        r.speech.session?.onUpdate(TranscriptUpdate(volatile: "a"))
        _ = await until { r.panel.updates.last?.text == "a" }
        if end == 0 { _ = await r.finishAndWait() } else { r.controller.cancel() }
        _ = await until { r.clock.pending == 0 && r.speech.session!.isReleased }
        weaks.append(Weak(object: r.controller))
        weaks.append(Weak(object: r.speech.session))
        weaks.append(Weak(object: r.polish.session))
    }
    await run(0)
    await run(1)
    check("controller and sessions deallocated after finish and cancel", await until { weaks.allSatisfy { $0.object == nil } })
}

@MainActor func runAll() async {
    await happyPath()
    await togglesDuringWork()
    await cancels()
    await errorsAndNotes()
    await snapshotAndLimit()
    await mediaPausing()
    await ordering()
    await stress()
    await deallocation()
    print(failures == 0 ? "all checks passed" : "\(failures) checks failed")
    exit(failures == 0 ? 0 : 1)
}

await runAll()
