import Foundation
import VoiceCore

extension Notification.Name {
    static let voiceSettingsChanged = Notification.Name("VoiceInput.settingsChanged")
    static let voiceAgentRunsChanged = Notification.Name("VoiceInput.agentRunsChanged")
    static let voiceHistoryChanged = Notification.Name("VoiceInput.historyChanged")
}

@MainActor
public final class SettingsStore: SettingsStoring {
    private static let key = "settings"
    private let defaults: UserDefaults
    private var current: AppSettings

    public var onChange: ((AppSettings) -> Void)?

    public var settings: AppSettings {
        get { current }
        set {
            guard newValue != current else { return }
            current = newValue
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.key)
            }
            NotificationCenter.default.post(name: .voiceSettingsChanged, object: self)
            onChange?(newValue)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        current = Self.decode(defaults.data(forKey: Self.key))
    }

    /// Field by field, so one missing or damaged value never loses the others.
    private static func decode(_ data: Data?) -> AppSettings {
        var result = AppSettings()
        guard let data,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return result }

        func value<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
            guard let raw = object[name],
                  let data = try? JSONSerialization.data(withJSONObject: raw, options: .fragmentsAllowed)
            else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }

        if let v = value(Hotkey.self, "hotkey") { result.hotkey = v }
        if let v = value(PolishEngine.self, "engine") { result.engine = v }
        if let v = value(Bool.self, "codexFallback") { result.codexFallback = v }
        func list<T: Decodable>(_ type: T.Type, _ name: String) -> [T]? {
            (object[name] as? [Any])?.compactMap { item in
                guard JSONSerialization.isValidJSONObject(item),
                      let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
                return try? JSONDecoder().decode(T.self, from: data)
            }
        }
        if let v = object["glossary"] as? [Any] {
            result.glossary = v.compactMap { item in
                // Older versions saved only the spelling.
                if let text = item as? String { return AppSettings.defaultGlossary.first { $0.text == text } ?? GlossaryTerm(text) }
                guard JSONSerialization.isValidJSONObject(item),
                      let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
                return try? JSONDecoder().decode(GlossaryTerm.self, from: data)
            }
        }
        if let v = list(SpokenCommand.self, "commands") { result.commands = v }
        if let v = list(SpokenSymbol.self, "symbols") { result.symbols = v }
        if let v = value(Bool.self, "pauseMedia") { result.pauseMedia = v }
        if let v = value(Bool.self, "keepHistory") { result.keepHistory = v }
        if let v = value(Hotkey.self, "agentHotkey") { result.agentHotkey = v }
        if let v = value(AgentModel.self, "agentModel") { result.agentModel = v }
        if let v = object["agentBlockedApps"] as? [Any] { result.agentBlockedApps = v.compactMap { $0 as? String } }
        // Someone may already dictate with the key that is now the default for computer use.
        if result.agentHotkey == result.hotkey {
            result.agentHotkey = result.hotkey == .agentStandard ? .standard : .agentStandard
        }
        return result
    }
}
