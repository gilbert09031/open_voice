import Foundation

public enum MediaCommand: Sendable, Equatable {
    case pause
    /// Starts the given player only if it is still the current one and still stopped.
    case resume(String)

    var arguments: [String] {
        switch self {
        case .pause: return ["pause"]
        case .resume(let player): return ["resume", player]
        }
    }
}

public struct MediaScriptResult: Sendable, Equatable {
    /// What was printed, also when the script was killed half way.
    public var output: String
    public var succeeded: Bool
    public init(output: String = "", succeeded: Bool = true) {
        self.output = output
        self.succeeded = succeeded
    }

    /// The player is printed before the command is sent, so a killed script cannot leave one stopped and unknown.
    var pausedPlayer: String? {
        let lines = output.split(separator: "\n")
        guard let player = lines.first, !lines.contains("refused") else { return nil }
        return String(player)
    }
}

public protocol MediaScriptRunning: Sendable {
    /// Blocks until the script ended or was killed. Called from one background queue.
    func run(_ command: MediaCommand) -> MediaScriptResult
    /// Kills the script that is running now, if any. Called from any thread.
    func stop()
}

/// Ordinary apps cannot read Now Playing since macOS 15.4, but Apple's own osascript can.
public final class OsascriptRunner: MediaScriptRunning, @unchecked Sendable {
    private let script: String
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var current: Process?

    public init() {
        script = mediaScript
        timeout = 2
    }

    /// For checks.
    public init(script: String, timeout: TimeInterval) {
        self.script = script
        self.timeout = timeout
    }

    public func run(_ command: MediaCommand) -> MediaScriptResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script] + command.arguments
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return MediaScriptResult(succeeded: false) }
        lock.withLock { current = process }

        if ended.wait(timeout: .now() + timeout) == .timedOut {
            stop()
            ended.wait()
        }
        lock.withLock { current = nil }
        // At most two short lines, so they always fit in the pipe until now.
        let data = (try? output.fileHandleForReading.readToEnd()) ?? nil
        return MediaScriptResult(output: String(decoding: data ?? Data(), as: UTF8.self),
                                 succeeded: process.terminationReason == .exit && process.terminationStatus == 0)
    }

    public func stop() {
        lock.withLock {
            // SIGKILL: the app ignores SIGTERM and children inherit that.
            if let process = current, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

/// Both commands wait briefly until the player has followed, because the next script decides by its state.
/// The alarm ends the script by itself if the app is gone.
private let mediaScript = #"""
ObjC.import('Foundation');
ObjC.bindFunction('alarm', ['unsigned int', ['unsigned int']]);
$.alarm(3);
function print(line) {
  $.NSFileHandle.fileHandleWithStandardOutput.writeData($(line + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
}
function run(argv) {
  $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework').load;
  ObjC.bindFunction('MRMediaRemoteSendCommand', ['bool', ['int', 'id']]);
  const request = $.NSClassFromString('MRNowPlayingRequest');
  const settle = (playing, tries) => {
    for (let i = 0; i < tries && request.localIsPlaying !== playing; i++) $.NSThread.sleepForTimeInterval(0.02);
  };
  const path = request.localNowPlayingPlayerPath;
  if (path.isNil() || path.client.isNil()) return;
  const player = ObjC.unwrap(path.client.bundleIdentifier) + ' ' + path.client.processIdentifier;
  if (argv[0] === 'pause') {
    if (!request.localIsPlaying) return;
    print(player);
    if (!$.MRMediaRemoteSendCommand(1, $())) { print('refused'); return; }
    settle(false, 75);
  } else if (argv[0] === 'resume') {
    if (request.localIsPlaying || player !== argv[1]) return;
    $.MRMediaRemoteSendCommand(0, $());
    settle(true, 25);
  }
}
"""#
