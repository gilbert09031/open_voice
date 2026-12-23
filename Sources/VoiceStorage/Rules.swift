import AppKit
import Carbon.HIToolbox
import VoiceCore

/// Glossary edits. Each returns nil when the change is not allowed.
@_spi(Checks) public enum Glossary {
    private static func clean(_ term: String, in list: [String], except: Int? = nil) -> String? {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        for (index, other) in list.enumerated() where index != except {
            if other.caseInsensitiveCompare(term) == .orderedSame { return nil }
        }
        return term
    }

    public static func adding(_ term: String, to list: [String]) -> [String]? {
        clean(term, in: list).map { list + [$0] }
    }

    public static func replacing(at index: Int, with term: String, in list: [String]) -> [String]? {
        guard list.indices.contains(index), let term = clean(term, in: list, except: index) else { return nil }
        var result = list
        result[index] = term
        return result
    }
}

@_spi(Checks) public enum HotkeyInput {
    public static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask = 0
        if flags.contains(.command) { mask |= cmdKey }
        if flags.contains(.shift) { mask |= shiftKey }
        if flags.contains(.option) { mask |= optionKey }
        if flags.contains(.control) { mask |= controlKey }
        return UInt32(mask)
    }

    /// Nil unless Command, Control or Option is held.
    public static func hotkey(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Hotkey? {
        guard !flags.intersection([.command, .control, .option]).isEmpty else { return nil }
        return Hotkey(keyCode: UInt32(keyCode), modifiers: carbonModifiers(flags))
    }
}
