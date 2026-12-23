import Foundation
import VoiceCore

/// Runs one short script at a time in the background; nothing exists between dictations.
@MainActor
public final class MediaController: MediaPausing {
    private let worker: MediaWorker

    public init(runner: any MediaScriptRunning = OsascriptRunner()) {
        worker = MediaWorker(runner: runner)
    }

    public func pause() { worker.setPaused(true) }
    public func resume() { worker.setPaused(false) }

    public func resumeBeforeQuit() {
        worker.setPaused(false)
        worker.waitUntilDone(limit: 1, interruptPauseAfter: 0.5)
    }
}

/// Moves the player towards the last requested state. The state is behind a lock instead of on the main actor
/// because quitting blocks the main thread while the queue finishes.
private final class MediaWorker: @unchecked Sendable {
    private let runner: any MediaScriptRunning
    private let queue = DispatchQueue(label: "VoiceMedia", qos: .userInitiated)
    private let condition = NSCondition()

    // Guarded by `condition`.
    private var wantsPause = false
    /// The pause script ran for the current request, whether or not anything was playing.
    private var pauseDone = false
    /// The player we stopped and still have to start again.
    private var stopped: String?
    private var failedResumes = 0
    private var isBusy = false
    private var running: MediaCommand?

    init(runner: any MediaScriptRunning) { self.runner = runner }

    func setPaused(_ paused: Bool) {
        condition.lock()
        defer { condition.unlock() }
        wantsPause = paused
        guard !isBusy, nextCommand() != nil else { return }
        isBusy = true
        queue.async { self.drain() }
    }

    /// Returns early when everything is done. A resume script still running at the limit outlives the app and finishes alone.
    func waitUntilDone(limit: TimeInterval, interruptPauseAfter: TimeInterval) {
        let start = Date()
        let deadline = start.addingTimeInterval(limit)
        let interruption = start.addingTimeInterval(interruptPauseAfter)
        var interrupted = false
        condition.lock()
        defer { condition.unlock() }
        while isBusy, Date() < deadline {
            if !interrupted, Date() >= interruption {
                interrupted = true
                if running == .pause { runner.stop() }
            }
            _ = condition.wait(until: interrupted ? deadline : interruption)
        }
    }

    private func drain() {
        condition.lock()
        while let command = nextCommand() {
            running = command
            condition.unlock()
            let result = runner.run(command)
            condition.lock()
            running = nil
            apply(result, of: command)
        }
        isBusy = false
        condition.broadcast()
        condition.unlock()
    }

    private func nextCommand() -> MediaCommand? {
        if wantsPause { return pauseDone ? nil : .pause }
        pauseDone = false
        return stopped.map { .resume($0) }
    }

    private func apply(_ result: MediaScriptResult, of command: MediaCommand) {
        switch command {
        case .pause:
            pauseDone = true
            failedResumes = 0
            // Without a new player, one left over from a failed resume is still ours.
            if let player = result.pausedPlayer { stopped = player }
        case .resume:
            if !result.succeeded {
                failedResumes += 1
                // Tried once more, then given up: starting music much later would surprise the user.
                if wantsPause || failedResumes < 2 { return }
            }
            stopped = nil
            failedResumes = 0
        }
    }
}
