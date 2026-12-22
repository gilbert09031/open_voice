import Foundation

/// The model that decides the next action in computer use. Independent of `PolishEngine`.
public enum AgentModel: String, Codable, Sendable, CaseIterable {
    case claude, deepseek, codex
    public var title: String {
        switch self {
        case .claude: "Claude Haiku"
        case .deepseek: "DeepSeek Ultrafast"
        case .codex: "ChatGPT (GPT-6 Luna)"
        }
    }
}

public struct AgentRun: Codable, Sendable, Equatable, Identifiable {
    /// `done` is what the model reported, not proof that the result is right.
    public enum Outcome: String, Codable, Sendable { case done, failed, stopped }
    public var id: UUID
    public var date: Date
    public var model: AgentModel
    public var command: String
    public var outcome: Outcome
    public var message: String
    public var steps: Int
    /// Without the time spent waiting for the user's confirmation.
    public var seconds: TimeInterval
    public init(id: UUID = UUID(), date: Date = Date(), model: AgentModel, command: String,
                outcome: Outcome, message: String, steps: Int, seconds: TimeInterval) {
        self.id = id
        self.date = date
        self.model = model
        self.command = command
        self.outcome = outcome
        self.message = message
        self.steps = steps
        self.seconds = seconds
    }
}

@MainActor
public protocol AgentRunStoring: AnyObject {
    var runs: [AgentRun] { get }
    func add(_ run: AgentRun)
    func clear()
}

@MainActor
public protocol AgentPanelPresenting: LivePanelPresenting {
    /// Called with the user's answer to `.confirm`.
    var onDecision: ((Bool) -> Void)? { get set }
}

public extension AppSettings {
    /// Messengers: their contents would otherwise be sent to the chosen model. The user may remove these.
    static let defaultBlockedApps = [
        "com.kakao.KakaoTalkMac", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap",
        "com.hnc.Discord", "ru.keepcoder.Telegram", "jp.naver.line.mac", "net.whatsapp.WhatsApp",
    ]
}
