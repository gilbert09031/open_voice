import Foundation
import VoiceCore
import VoicePolish

/// One conversation with the model for one command.
public protocol AgentBrain: Sendable {
    /// Start whatever takes time to start. Idempotent, never blocks.
    func warmUp()
    /// Ask one at a time. Throws `AgentError`.
    func ask(_ message: String) async throws -> String
    /// Ends the conversation and any process. Safe to call more than once.
    func stop()
}

public protocol AgentBrainMaking: Sendable {
    /// Must not start anything yet.
    func make(_ model: AgentModel) -> any AgentBrain
}

/// The message is user-facing Korean.
public struct AgentError: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

public struct AgentBrains: AgentBrainMaking {
    public init() {}
    public func make(_ model: AgentModel) -> any AgentBrain {
        switch model {
        case .claude: CLIBrain(name: "Claude", start: ClaudeConversation.start)
        case .codex: CLIBrain(name: "ChatGPT", start: CodexConversation.start)
        case .deepseek: GatewayBrain()
        }
    }
}

private let stepTimeout: TimeInterval = 60

// MARK: Command line tools

private protocol CLIConversation: Sendable {
    var process: CLIProcess { get }
    func ask(_ message: String) async throws -> String
}

private final class CLIBrain: AgentBrain, @unchecked Sendable {
    /// Hands the process over as soon as it exists, so `stop()` can also kill one that is still starting.
    typealias Start = @Sendable (_ started: @Sendable (CLIProcess) -> Void) async throws -> any CLIConversation

    private let name: String
    private let start: Start
    private let lock = NSLock()
    private var conversation: Task<any CLIConversation, any Error>?
    private var process: CLIProcess?
    private var stopped = false

    init(name: String, start: @escaping Start) {
        self.name = name
        self.start = start
    }

    deinit { process?.terminate() }

    func warmUp() { _ = started() }

    private func started() -> Task<any CLIConversation, any Error>? {
        lock.withLock {
            guard !stopped else { return nil }
            if let conversation { return conversation }
            let task = Task { [start] in
                try await start { [weak self] process in
                    guard let self else { return process.terminate() }
                    let tooLate = self.lock.withLock {
                        if !self.stopped { self.process = process }
                        return self.stopped
                    }
                    if tooLate { process.terminate() }
                }
            }
            conversation = task
            return task
        }
    }

    func ask(_ message: String) async throws -> String {
        guard let task = started() else { throw AgentError("중단했어요") }
        do {
            return try await task.value.ask(message)
        } catch let failure as Failure {
            throw AgentError(Self.text(failure, name))
        }
    }

    func stop() {
        let running = lock.withLock {
            stopped = true
            defer { process = nil }
            return process
        }
        running?.terminate()
    }

    private static func text(_ failure: Failure, _ name: String) -> String {
        switch failure {
        case .notInstalled: "\(name) CLI를 찾을 수 없어요"
        case .notLoggedIn: "\(name) 로그인이 필요해요"
        case .limitReached: "\(name) 사용 한도에 도달했어요"
        case .timedOut: "\(name) 응답이 너무 오래 걸려 멈췄어요"
        case .failed: "\(name) 실행에 실패했어요"
        case .cancelled: "중단했어요"
        }
    }
}

private func spawn(_ name: String, _ arguments: [String], matcher: @escaping CLIProcess.Matcher) throws -> CLIProcess {
    guard let executable = CLILocator.find(name) else { throw Failure.notInstalled }
    do {
        return try CLIProcess(executable: executable, arguments: arguments,
                              environment: CLIEnvironment.make(executable: executable),
                              directory: CLIEnvironment.workingDirectory(), matcher: matcher)
    } catch {
        throw Failure.failed
    }
}

private func answer(_ reply: CLIProcess.Reply) throws -> String {
    switch reply {
    case .answer(let text, let isError):
        if isError { throw Failure.classify(text) }
        return text
    case .exited(_, let stdout, let stderr):
        throw Failure.classify(String(stderr.suffix(600)) + "\n" + String(stdout.suffix(600)))
    case .timedOut: throw Failure.timedOut
    case .cancelled: throw Failure.cancelled
    }
}

private func jsonLine(_ object: [String: Any]) -> Data {
    var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    data.append(0x0A)
    return data
}

private struct ClaudeConversation: CLIConversation {
    let process: CLIProcess

    static let start: CLIBrain.Start = { started in
        // `--tools ""` and the empty MCP configuration leave the model nothing to act with but its reply.
        let process = try spawn("claude", [
            "-p", "--safe-mode", "--model", "haiku", "--effort", "low", "--tools", "",
            "--no-session-persistence", "--disable-slash-commands", "--strict-mcp-config",
            "--system-prompt", AgentPrompt.system,
            "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        ]) { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "result" else { return nil }
            return (object["result"] as? String ?? (object["subtype"] as? String ?? ""), object["is_error"] as? Bool ?? true)
        }
        started(process)
        return ClaudeConversation(process: process)
    }

    func ask(_ message: String) async throws -> String {
        let line = jsonLine(["type": "user", "message": ["role": "user", "content": message]])
        return try answer(await process.ask(line, until: .now() + stepTimeout))
    }
}

/// `codex app-server`: JSON-RPC over stdio, one ephemeral thread.
private struct CodexConversation: CLIConversation {
    let process: CLIProcess
    let lines: CodexLines
    let thread: String

    /// Codex can run commands on its own. Text on the screen must never reach such a tool, so all are switched off.
    private static let features = [
        "shell_tool", "unified_exec", "apps", "plugins", "multi_agent", "browser_use", "computer_use",
        "image_generation", "code_mode_host", "hooks", "memories", "view_image", "tool_suggest", "goals",
    ]

    static let start: CLIBrain.Start = { started in
        var arguments = ["app-server", "-c", "web_search=\"disabled\""]
        for feature in features { arguments += ["--disable", feature] }
        for server in CodexConfig.serverNames() { arguments += ["-c", "mcp_servers.\(server).enabled=false"] }
        let lines = CodexLines()
        let process = try spawn("codex", arguments) { lines.read($0) }
        started(process)

        func call(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            let id = lines.expectResponse()
            let reply = try answer(await process.ask(jsonLine(["id": id, "method": method, "params": params]),
                                                     until: .now() + stepTimeout))
            return (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] ?? [:]
        }
        _ = try await call("initialize", ["clientInfo": ["name": "voiceinput", "version": "1.0"]])
        process.send(jsonLine(["method": "initialized"]), closeInput: false)
        let opened = try await call("thread/start", [
            "model": "gpt-6-luna", "ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never",
            "cwd": CLIEnvironment.workingDirectory(), "baseInstructions": AgentPrompt.system,
        ])
        guard let thread = (opened["thread"] as? [String: Any])?["id"] as? String else { throw Failure.failed }
        // Refuse to go on if any tool server survived the switches above.
        let servers = try await call("mcpServerStatus/list", [:])
        guard let list = servers["data"] as? [[String: Any]],
              list.allSatisfy({ ($0["tools"] as? [String: Any])?.isEmpty ?? true }) else {
            throw AgentError("ChatGPT CLI의 외부 도구를 끄지 못해 실행하지 않았어요")
        }
        return CodexConversation(process: process, lines: lines, thread: thread)
    }

    func ask(_ message: String) async throws -> String {
        let id = lines.expectTurn()
        let request = jsonLine(["id": id, "method": "turn/start", "params": [
            "threadId": thread, "effort": "low", "input": [["type": "text", "text": message]],
        ]])
        return try answer(await process.ask(request, until: .now() + stepTimeout))
    }
}

/// Turns the server's lines into the one answer that is being waited for.
@_spi(Checks) public final class CodexLines: @unchecked Sendable {
    private static let harmless: Set<String> = ["userMessage", "agentMessage", "reasoning"]
    private let lock = NSLock()
    private var id = 0
    private var isTurn = false
    private var text = ""

    public init() {}

    public func expectResponse() -> Int { expect(turn: false) }
    public func expectTurn() -> Int { expect(turn: true) }

    private func expect(turn: Bool) -> Int {
        lock.withLock {
            id += 1
            isTurn = turn
            text = ""
            return id
        }
    }

    public func read(_ line: Data) -> (String, Bool)? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        return lock.withLock {
            guard let method = object["method"] as? String else {
                guard object["id"] as? Int == id else { return nil }
                if let error = object["error"] { return ("\(error)", true) }
                guard !isTurn, let result = object["result"],
                      let data = try? JSONSerialization.data(withJSONObject: result) else { return nil }
                return (String(decoding: data, as: UTF8.self), false)
            }
            // The server asking for something (an approval, input) means a tool is in play.
            if object["id"] != nil { return ("tool request \(method)", true) }
            guard isTurn else { return nil }
            let params = object["params"] as? [String: Any] ?? [:]
            switch method {
            case "item/started", "item/completed":
                let item = params["item"] as? [String: Any] ?? [:]
                let type = item["type"] as? String ?? ""
                guard Self.harmless.contains(type) else { return ("tool use \(type)", true) }
                if method == "item/completed", type == "agentMessage" { text = item["text"] as? String ?? "" }
                return nil
            case "turn/completed":
                let turn = params["turn"] as? [String: Any] ?? [:]
                guard turn["status"] as? String == "completed" else { return ("\(turn["error"] ?? "turn failed")", true) }
                return (text, false)
            default:
                return nil
            }
        }
    }
}

@_spi(Checks) public enum CodexConfig {
    static func serverNames() -> [String] {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
        return serverNames(in: (try? String(contentsOf: home.appending(path: "config.toml"), encoding: .utf8)) ?? "")
    }

    /// Bare and quoted names in `[mcp_servers.name]` and `[mcp_servers.name.env]`.
    public static func serverNames(in toml: String) -> [String] {
        let pattern = #/(?m)^\s*\[\s*mcp_servers\.("[^"\n]+"|[A-Za-z0-9_-]+)/#
        return Set(toml.matches(of: pattern).map { String($0.output.1) }).sorted()
    }
}

// MARK: OpenGateway

/// DeepSeek through the OpenGateway account already set up in OpenCode. The key is read for each run and never stored.
private final class GatewayBrain: AgentBrain, @unchecked Sendable {
    private struct Account { var url: URL, key: String }
    private static let model = "deepseek/deepseek-v4.1-flash-ultrafast"

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = stepTimeout
        return URLSession(configuration: configuration)
    }()
    private let lock = NSLock()
    private var messages: [[String: String]] = [["role": "system", "content": AgentPrompt.system]]

    func warmUp() {}
    func stop() { session.invalidateAndCancel() }

    func ask(_ message: String) async throws -> String {
        let account = try Self.account()
        let history = lock.withLock {
            // Only the newest screen matters, and old ones would be paid for at every step.
            for index in messages.indices where messages[index]["role"] == "user" {
                messages[index]["content"] = AgentPrompt.withoutScreen(messages[index]["content"] ?? "")
            }
            messages.append(["role": "user", "content": message])
            return messages
        }
        var request = URLRequest(url: account.url.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(account.key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": Self.model, "messages": history, "max_tokens": 2000, "thinking": ["type": "disabled"],
        ] as [String: Any])

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if (error as? URLError)?.code == .cancelled || error is CancellationError { throw AgentError("중단했어요") }
            throw AgentError("OpenGateway에 연결하지 못했어요")
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 401, 403: throw AgentError("OpenGateway 키가 거부됐어요. OpenCode 설정을 확인해 주세요")
        case 402: throw AgentError("OpenGateway 잔액을 확인해 주세요")
        case 429, 529: throw AgentError("DeepSeek가 지금 붐벼요. 잠시 뒤 다시 시도해 주세요")
        case let code: throw AgentError("OpenGateway 오류예요 (\(code))")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first,
              let text = (choice["message"] as? [String: Any])?["content"] as? String else {
            throw AgentError("DeepSeek 답을 읽지 못했어요")
        }
        lock.withLock { messages.append(["role": "assistant", "content": text]) }
        return text
    }

    private static func account() throws -> Account {
        let missing = AgentError("OpenCode에서 OpenGateway 연결을 찾지 못했어요")
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let data = try? Data(contentsOf: home.appending(path: ".config/opencode/opencode.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let provider = (root["provider"] as? [String: Any])?["opengateway"] as? [String: Any],
              let options = provider["options"] as? [String: Any],
              let base = options["baseURL"] as? String, let url = URL(string: base), url.scheme == "https",
              var key = options["apiKey"] as? String else { throw missing }
        // OpenCode also accepts {env:NAME} and {file:path}.
        if key.hasPrefix("{env:"), key.hasSuffix("}") {
            key = ProcessInfo.processInfo.environment[String(key.dropFirst(5).dropLast())] ?? ""
        } else if key.hasPrefix("{file:"), key.hasSuffix("}") {
            let path = NSString(string: String(key.dropFirst(6).dropLast())).expandingTildeInPath
            key = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !key.isEmpty else { throw missing }
        return Account(url: url, key: key)
    }
}
