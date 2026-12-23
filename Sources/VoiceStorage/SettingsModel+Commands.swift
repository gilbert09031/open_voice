import Foundation
import VoiceCore

/// Command and symbol edits. Each returns nil when the change is not allowed.
@_spi(Checks) public enum CommandRules {
    /// Spacing and case do not matter when a command is recognized, so they do not make two names different either.
    private static func key(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.lowercased()
    }

    private static func clean(_ command: SpokenCommand, in list: [SpokenCommand], symbols: [SpokenSymbol], except: Int? = nil) -> SpokenCommand? {
        let spoken = command.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        var written = command.written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, !written.isEmpty else { return nil }
        for (index, other) in list.enumerated() where index != except {
            if key(other.spoken) == key(spoken) { return nil }
        }
        let symbol = symbols.map(\.symbol).first { !$0.isEmpty && written.hasPrefix($0) } ?? "/"
        if !written.hasPrefix(symbol) { written = symbol + written }
        guard written.count > symbol.count, !written.contains(where: \.isWhitespace) else { return nil }
        return SpokenCommand(spoken: spoken, written: written)
    }

    public static func adding(_ command: SpokenCommand, to list: [SpokenCommand], symbols: [SpokenSymbol]) -> [SpokenCommand]? {
        clean(command, in: list, symbols: symbols).map { list + [$0] }
    }

    public static func replacing(at index: Int, with command: SpokenCommand, in list: [SpokenCommand], symbols: [SpokenSymbol]) -> [SpokenCommand]? {
        guard list.indices.contains(index), let command = clean(command, in: list, symbols: symbols, except: index) else { return nil }
        var result = list
        result[index] = command
        return result
    }

    /// `names` is comma separated. An empty list is allowed: the symbol is then never recognized.
    public static func naming(_ symbol: String, _ names: String, in list: [SpokenSymbol]) -> [SpokenSymbol]? {
        guard let index = list.firstIndex(where: { $0.symbol == symbol }) else { return nil }
        let taken = Set(list.indices.filter { $0 != index }.flatMap { list[$0].names.map(key) })
        var seen = Set<String>()
        var result: [String] = []
        for part in names.split(separator: ",") {
            let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if taken.contains(key(name)) { return nil }
            if seen.insert(key(name)).inserted { result.append(name) }
        }
        var changed = list
        changed[index].names = result
        return changed
    }
}

extension SettingsModel {
    func addCommand(spoken: String, written: String) -> Bool {
        let current = store.settings
        guard let list = CommandRules.adding(SpokenCommand(spoken: spoken, written: written),
                                             to: current.commands, symbols: current.symbols) else { return false }
        change { $0.commands = list }
        return true
    }

    func replaceCommand(_ old: SpokenCommand, spoken: String, written: String) -> Bool {
        let current = store.settings
        guard let index = current.commands.firstIndex(of: old),
              let list = CommandRules.replacing(at: index, with: SpokenCommand(spoken: spoken, written: written),
                                                in: current.commands, symbols: current.symbols) else { return false }
        change { $0.commands = list }
        return true
    }

    func removeCommand(_ command: SpokenCommand) {
        change { $0.commands.removeAll { $0 == command } }
    }

    func nameSymbol(_ symbol: String, _ names: String) -> Bool {
        guard let list = CommandRules.naming(symbol, names, in: store.settings.symbols) else { return false }
        change { $0.symbols = list }
        return true
    }
}
