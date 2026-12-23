import Foundation
import VoiceCore

/// Cleans dictation through the user's own logged-in `claude` (or `codex`) command line tool.
public final class CLIPolishService: PolishService {
    private let claudePath: @Sendable () -> String?
    private let codexPath: @Sendable () -> String?
    private let codexTimeout: TimeInterval?

    public init() {
        claudePath = { CLILocator.find("claude") }
        codexPath = { CLILocator.find("codex") }
        codexTimeout = nil
    }

    /// For checks: fixed executables, nil meaning "not installed".
    public init(claudeExecutable: URL?, codexExecutable: URL?, codexTimeout: TimeInterval? = nil) {
        let claude = claudeExecutable?.path, codex = codexExecutable?.path
        claudePath = { claude }
        codexPath = { codex }
        self.codexTimeout = codexTimeout
    }

    public func makeSession(_ options: PolishOptions) -> any PolishSession {
        CLIPolishSession(options: options, claudePath: claudePath, codexPath: codexPath, codexTimeout: codexTimeout)
    }
}

package enum Failure: Error {
    case notInstalled, notLoggedIn, limitReached, timedOut, failed, cancelled

    func note(_ engine: PolishEngine) -> String {
        let name = engine == .codex ? "Codex" : "Claude"
        switch self {
        case .notInstalled: return "\(name) CLI를 찾을 수 없어 원문을 사용했어요"
        case .notLoggedIn: return "\(name) 로그인이 필요해 원문을 사용했어요"
        case .limitReached: return "\(name) 사용 한도에 도달해 원문을 사용했어요"
        case .timedOut: return "\(name) 응답 시간이 초과되어 원문을 사용했어요"
        case .failed: return "\(name) 실행에 실패해 원문을 사용했어요"
        case .cancelled: return "교정을 취소해 원문을 사용했어요"
        }
    }

    package static func classify(_ message: String) -> Failure {
        let text = message.lowercased()
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        if has("not logged in|/login|log ?in again|codex login|authenticat|unauthorized|\\b401\\b|invalid api key|oauth token") {
            return .notLoggedIn
        }
        if has("usage limit|rate.?limit|limit reached|hit your .*limit|\\b429\\b|quota|too many requests") {
            return .limitReached
        }
        return .failed
    }
}

private enum Attempt {
    case text(String)
    case failure(Failure)
}

private final class CLIPolishSession: PolishSession, @unchecked Sendable {
    private let options: PolishOptions
    private let claudePath: @Sendable () -> String?
    private let codexPath: @Sendable () -> String?
    private let codexTimeout: TimeInterval?

    private let lock = NSLock()
    private var process: CLIProcess?
    private var cancelled = false
    private var polishing = false

    init(options: PolishOptions, claudePath: @escaping @Sendable () -> String?,
         codexPath: @escaping @Sendable () -> String?, codexTimeout: TimeInterval?) {
        self.options = options
        self.claudePath = claudePath
        self.codexPath = codexPath
        self.codexTimeout = codexTimeout
    }

    deinit { process?.terminate() }

    func warmUp() {
        guard options.engine != .raw else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !polishing, process == nil else { return }
        process = try? spawn(options.engine)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        process = nil
        lock.unlock()
        running?.terminate()
    }

    func polish(_ raw: String) async -> PolishResult {
        await withTaskCancellationHandler {
            await run(raw)
        } onCancel: {
            cancel()
        }
    }

    private func run(_ raw: String) async -> PolishResult {
        let start = DispatchTime.now()
        func result(_ text: String, _ engine: PolishEngine, _ note: String? = nil) -> PolishResult {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
            return PolishResult(text: text, engine: engine, note: note, elapsed: elapsed)
        }

        let unusable = lock.withLock {
            defer { polishing = true }
            return cancelled || polishing
        }
        if unusable { return result(raw, .raw, Failure.cancelled.note(options.engine)) }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let applied = SpokenCommands.apply(trimmed, commands: options.commands, symbols: options.symbols)
        let text = applied.text
        let unpolished = text == trimmed ? raw : text
        if options.engine == .raw || applied.hint == nil && PolishText.needsNoPolish(text) {
            take()?.terminate()
            return result(unpolished, .raw)
        }
        let request = PolishText.wrap(text, terms: Vocabulary.matches(in: text, glossary: options.glossary), hint: applied.hint)

        var engine = options.engine
        // Long dictation takes long to rewrite, so there is no limit unless one is asked for; Escape stops waiting.
        func deadline(_ limit: TimeInterval?) -> DispatchTime { limit.map { .now() + $0 } ?? .distantFuture }
        var attempt = await ask(engine, request, deadline: deadline(engine == .codex ? codexTimeout : options.timeout))
        var firstFailure: (Failure, PolishEngine)?
        if engine == .claude, options.codexFallback, case .failure(let failure) = attempt,
           failure != .timedOut, failure != .cancelled {
            firstFailure = (failure, engine)
            engine = .codex
            attempt = await ask(engine, request, deadline: deadline(codexTimeout))
        }

        switch attempt {
        case .failure(let failure):
            // The user chose Claude, so its reason is the useful one even if the fallback failed too.
            let (reason, source) = failure == .cancelled ? (failure, engine) : firstFailure ?? (failure, engine)
            return result(unpolished, .raw, reason.note(source))
        case .text(let answer):
            let cleaned = PolishText.unwrap(answer, raw: text)
            if let note = PolishText.rejection(of: cleaned, raw: text) { return result(unpolished, .raw, note) }
            guard SpokenCommands.survived(applied.protected, in: cleaned) else {
                return result(unpolished, .raw, "교정 결과에서 명령어가 바뀌어 원문을 사용했어요")
            }
            return result(cleaned, engine)
        }
    }

    private func take() -> CLIProcess? {
        lock.lock()
        defer { lock.unlock() }
        let value = process
        process = nil
        return value
    }

    /// One request. The process is gone when this returns.
    private func ask(_ engine: PolishEngine, _ request: String, deadline: DispatchTime) async -> Attempt {
        var mayRestart = true
        while true {
            let running: CLIProcess
            let warmed: Bool
            do {
                (running, warmed) = try claim(engine)
            } catch let failure as SpawnFailure {
                return .failure(failure.reason)
            } catch {
                return .failure(.failed)
            }

            running.send(input(engine, request), closeInput: engine == .codex)
            let reply = await running.waitForReply(until: deadline)
            running.terminate()
            release(running)

            switch reply {
            case .answer(let answer, let isError):
                return isError ? .failure(.classify(answer)) : .text(answer)
            case .timedOut:
                return .failure(.timedOut)
            case .cancelled:
                return .failure(.cancelled)
            case .exited(let status, let stdout, let stderr):
                if engine == .codex, status == 0, !stdout.isEmpty { return .text(stdout) }
                if warmed, mayRestart, DispatchTime.now() < deadline {
                    mayRestart = false
                    continue
                }
                // codex reports errors on stderr, mixed with its progress log; only its tail is relevant.
                return .failure(.classify(String(stderr.suffix(600)) + "\n" + String(stdout.suffix(600))))
            }
        }
    }

    private struct SpawnFailure: Error { let reason: Failure }

    /// Hands out the warmed process or starts one. `warmed` is true when it was started earlier.
    private func claim(_ engine: PolishEngine) throws -> (CLIProcess, warmed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw SpawnFailure(reason: .cancelled) }
        // A warmed process always belongs to the chosen engine; the fallback starts after it is released.
        if let process { return (process, true) }
        let started = try spawn(engine)
        process = started
        return (started, false)
    }

    private func release(_ finished: CLIProcess) {
        lock.lock()
        defer { lock.unlock() }
        if process === finished { process = nil }
    }

    private func spawn(_ engine: PolishEngine) throws -> CLIProcess {
        let codex = engine == .codex
        guard let executable = codex ? codexPath() : claudePath() else { throw SpawnFailure(reason: .notInstalled) }
        let arguments: [String]
        if codex {
            arguments = ["exec", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                         "-s", "read-only", "-m", "gpt-6-luna", "-c", "model_reasoning_effort=low", "-"]
        } else {
            arguments = ["-p", "--safe-mode", "--model", "haiku", "--effort", "low", "--tools", "",
                         "--no-session-persistence",
                         "--disable-slash-commands", "--strict-mcp-config", "--system-prompt", PolishText.systemPrompt,
                         "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        }
        do {
            return try CLIProcess(executable: executable, arguments: arguments,
                                  environment: CLIEnvironment.make(executable: executable),
                                  directory: CLIEnvironment.workingDirectory(),
                                  matcher: codex ? nil : Self.claudeResult)
        } catch let error as POSIXError {
            throw SpawnFailure(reason: error.code == .ENOENT || error.code == .EACCES ? .notInstalled : .failed)
        }
    }

    private func input(_ engine: PolishEngine, _ request: String) -> Data {
        if engine == .codex {
            return Data((PolishText.systemPrompt + "\n\n" + request + "\n").utf8)
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": request]]
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        data.append(0x0A)
        return data
    }

    private static let claudeResult: CLIProcess.Matcher = { line in
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "result" else { return nil }
        let text = object["result"] as? String ?? (object["subtype"] as? String ?? "")
        return (text, object["is_error"] as? Bool ?? true)
    }
}
