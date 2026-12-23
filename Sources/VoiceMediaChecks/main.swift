import Foundation
import VoiceMedia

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

/// Gives a wrong extra script a chance to run before asserting that there was none.
@MainActor func settle() async { try? await Task.sleep(for: .milliseconds(50)) }

/// Behaves like the real script against a pretend player. Never touches real media.
final class FakePlayer: MediaScriptRunning, @unchecked Sendable {
    enum Fault { case beforeCommand, afterCommand, refused }

    private let condition = NSCondition()
    private var started: [MediaCommand] = []
    private var finished = 0
    private var held = false
    private var stops = 0
    private var app: String?
    private var playing: Bool
    private var faults: [Fault?] = []

    init(app: String? = "music 1", playing: Bool = true) {
        self.app = app
        self.playing = playing
    }

    func run(_ command: MediaCommand) -> MediaScriptResult {
        condition.lock()
        defer {
            finished += 1
            condition.unlock()
        }
        started.append(command)
        let fault = faults.isEmpty ? nil : faults.removeFirst()
        let stopsBefore = stops
        if fault == .beforeCommand { return MediaScriptResult(succeeded: false) }
        var output = ""
        switch command {
        case .pause:
            guard playing, let app else { break }
            output = app + "\n"
            if fault == .refused { return MediaScriptResult(output: output + "refused\n") }
            playing = false
        case .resume(let player):
            if !playing, app == player { playing = true }
        }
        while held, stops == stopsBefore { condition.wait() }
        return MediaScriptResult(output: output, succeeded: fault == nil && stops == stopsBefore)
    }

    func stop() { change { stops += 1 } }

    /// While held, a script has sent its command but does not end.
    func hold() { change { held = true } }
    func release() { change { held = false } }
    func fail(_ next: Fault?...) { change { faults = next } }
    func user(app: String? = "music 1", playing: Bool) { change { self.app = app; self.playing = playing } }

    var commands: [MediaCommand] { read { started } }
    var isPlaying: Bool { read { playing } }
    var stopCount: Int { read { stops } }
    func ran(_ count: Int) -> Bool { read { finished >= count } }

    private func change(_ body: () -> Void) {
        condition.lock()
        body()
        condition.broadcast()
        condition.unlock()
    }
    private func read<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }
}

let resumeMusic = MediaCommand.resume("music 1")

@MainActor func basics() async {
    do {
        let p = FakePlayer(playing: false), m = MediaController(runner: p)
        m.pause()
        _ = await until { p.ran(1) }
        m.resume()
        await settle()
        check("nothing playing: never started", p.commands == [.pause] && !p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        m.resume()
        await settle()
        check("resume without a pause runs no script", p.commands.isEmpty)
        m.pause()
        m.pause()
        _ = await until { p.ran(1) }
        m.pause()
        await settle()
        check("playing: paused by one script", p.commands == [.pause] && !p.isPlaying)
        m.resume()
        m.resume()
        _ = await until { p.ran(2) }
        m.resume()
        await settle()
        check("resumed by one script", p.commands == [.pause, resumeMusic] && p.isPlaying)
        m.pause()
        _ = await until { p.ran(3) }
        m.resume()
        _ = await until { p.ran(4) }
        check("works again", p.commands == [.pause, resumeMusic, .pause, resumeMusic] && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        m.pause()
        _ = await until { p.ran(1) }
        p.user(playing: true)
        m.resume()
        _ = await until { p.ran(2) }
        p.user(playing: false)
        m.resume()
        await settle()
        check("user resumed, then paused: not started again", p.commands.count == 2 && !p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        m.pause()
        _ = await until { p.ran(1) }
        p.user(app: "video 2", playing: false)
        m.resume()
        _ = await until { p.ran(2) }
        check("app changed: the other app is not started", p.commands == [.pause, resumeMusic] && !p.isPlaying)
    }
}

@MainActor func overlaps() async {
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.hold()
        let start = Date()
        m.pause()
        _ = await until { p.commands.count == 1 }
        m.resume()
        check("calls return at once", Date().timeIntervalSince(start) < 1)
        await settle()
        check("resume waits for the pause in flight", p.commands == [.pause])
        p.release()
        check("...and is not lost", await until { p.ran(2) } && p.commands == [.pause, resumeMusic] && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.hold()
        m.pause()
        _ = await until { p.commands.count == 1 }
        m.resume()
        m.pause()
        p.release()
        await settle()
        check("pause, resume, pause in flight: stays paused", p.commands == [.pause] && !p.isPlaying)
        m.resume()
        check("...and still resumes", await until { p.ran(2) } && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        m.pause()
        _ = await until { p.ran(1) }
        p.hold()
        m.resume()
        _ = await until { p.commands.count == 2 }
        m.pause()
        p.release()
        check("pause during a resume runs after it", await until { p.ran(3) } && p.commands == [.pause, resumeMusic, .pause] && !p.isPlaying)
        m.resume()
        check("...and still resumes", await until { p.ran(4) } && p.isPlaying)
    }
}

@MainActor func faults() async {
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(.beforeCommand)
        m.pause()
        _ = await until { p.ran(1) }
        m.resume()
        await settle()
        check("failed pause: left alone", p.commands == [.pause] && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(.refused)
        m.pause()
        _ = await until { p.ran(1) }
        p.user(playing: false)
        m.resume()
        await settle()
        check("refused pause: not ours to resume", p.commands == [.pause] && !p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(.afterCommand)
        m.pause()
        _ = await until { p.ran(1) }
        m.resume()
        check("pause timed out after stopping the player: resumed", await until { p.ran(2) } && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(nil, .beforeCommand)
        m.pause()
        _ = await until { p.ran(1) }
        m.resume()
        check("failed resume is tried once more", await until { p.ran(3) } && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(nil, .beforeCommand, .beforeCommand)
        m.pause()
        _ = await until { p.ran(1) }
        m.resume()
        _ = await until { p.ran(3) }
        await settle()
        m.resume()
        await settle()
        check("...then given up", p.commands.count == 3 && !p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.fail(nil, .afterCommand)
        m.pause()
        _ = await until { p.ran(1) }
        p.hold()
        m.resume()
        _ = await until { p.commands.count == 2 }
        p.user(playing: false)
        m.pause()
        p.release()
        _ = await until { p.ran(3) }
        m.resume()
        check("player kept over a failed resume and a new pause", await until { p.ran(4) } && p.commands.last == resumeMusic && p.isPlaying)
    }
}

@MainActor func quitting() async {
    /// Seconds the main thread was blocked.
    func quit(_ m: MediaController) -> TimeInterval {
        let start = Date()
        m.resumeBeforeQuit()
        return Date().timeIntervalSince(start)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        check("quit with nothing to do returns at once", quit(m) < 0.3 && p.commands.isEmpty)
        m.pause()
        _ = await until { p.ran(1) }
        let seconds = quit(m)
        check("quit resumes before returning", seconds < 0.5 && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.hold()
        m.pause()
        _ = await until { p.commands.count == 1 }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { p.release() }
        let seconds = quit(m)
        check("quit waits for a pause in flight, then resumes", seconds < 0.5 && p.stopCount == 0 && p.isPlaying)
    }
    do {
        let p = FakePlayer(), m = MediaController(runner: p)
        p.hold()
        m.pause()
        _ = await until { p.commands.count == 1 }
        let seconds = quit(m)
        check("quit kills a hanging pause, resumes, and gives up after 1 s",
              seconds > 0.9 && seconds < 1.5 && p.stopCount == 1 && p.commands == [.pause, resumeMusic] && p.isPlaying)
        p.release()
    }
}

/// The real process handling, with harmless scripts, and the real script with a player that cannot exist.
@MainActor func osascript() async {
    let write = "ObjC.import('Foundation'); function run(argv) { $.NSFileHandle.fileHandleWithStandardOutput.writeData($(argv.join('|') + '\\n').dataUsingEncoding(4));"
    func run(_ runner: OsascriptRunner, _ command: MediaCommand) async -> (MediaScriptResult, TimeInterval) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let start = Date()
                let result = runner.run(command)
                continuation.resume(returning: (result, Date().timeIntervalSince(start)))
            }
        }
    }
    let echo = await run(OsascriptRunner(script: write + "}", timeout: 10), .resume("a b 1"))
    check("arguments and output pass through", echo.0 == MediaScriptResult(output: "resume|a b 1\n"))
    let broken = await run(OsascriptRunner(script: "nonsense(", timeout: 10), .pause)
    check("broken script fails quietly", broken.0 == MediaScriptResult(succeeded: false))
    let sleeping = write + " $.NSThread.sleepForTimeInterval(20); }"
    let slow = await run(OsascriptRunner(script: sleeping, timeout: 2), .pause)
    check("hanging script is killed, its output kept", slow.0 == MediaScriptResult(output: "pause\n", succeeded: false) && slow.1 < 5)
    let stopped = OsascriptRunner(script: sleeping, timeout: 15)
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { stopped.stop() }
    let early = await run(stopped, .pause)
    check("stop() ends it early", !early.0.succeeded && early.1 < 5)
    let real = await run(OsascriptRunner(), .resume("local.voiceinput.nobody 0"))
    check("the real script loads and does nothing for an unknown player", real.0 == MediaScriptResult())
}

await basics()
await overlaps()
await faults()
await quitting()
await osascript()
print(failures == 0 ? "all checks passed" : "\(failures) checks failed")
exit(failures == 0 ? 0 : 1)
