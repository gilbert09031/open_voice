import AppKit
import Carbon.HIToolbox
import VoiceCore

/// Glossary edits. Each returns nil when the change is not allowed.
@_spi(Checks) public enum Glossary {
    /// The recognizer's spacing and case are unreliable, so spellings that differ only there are the same.
    static func key(_ spelling: String) -> String {
        spelling.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }.lowercased()
    }

    static func index(of term: String, in list: [GlossaryTerm]) -> Int? {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        return list.firstIndex { $0.text.caseInsensitiveCompare(term) == .orderedSame }
    }

    private static func clean(_ term: String, in list: [GlossaryTerm], except: Int? = nil) -> String? {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        for (index, other) in list.enumerated() where index != except {
            if other.text.caseInsensitiveCompare(term) == .orderedSame { return nil }
        }
        return term
    }

    /// Trimmed, without blanks, repetitions and the term itself.
    private static func clean(_ heard: [String], for term: String) -> [String] {
        var seen: Set = ["", key(term)]
        return heard.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { seen.insert(key($0)).inserted }
    }

    /// Spellings typed into one field, separated by commas.
    public static func spellings(_ field: String) -> [String] {
        field.components(separatedBy: CharacterSet(charactersIn: ",，、\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    public static func adding(_ term: String, heard: [String] = [], to list: [GlossaryTerm]) -> [GlossaryTerm]? {
        clean(term, in: list).map { list + [GlossaryTerm($0, heard: clean(heard, for: $0))] }
    }

    /// - Parameter shown: the spellings the user started editing from; any that arrived since then are kept.
    public static func replacing(at index: Int, with term: String, heard: [String], shown: [String],
                                 in list: [GlossaryTerm]) -> [GlossaryTerm]? {
        guard list.indices.contains(index), let term = clean(term, in: list, except: index) else { return nil }
        let before = Set(shown.map(key))
        var result = list
        result[index].text = term
        result[index].heard = clean(heard + list[index].heard.filter { !before.contains(key($0)) }, for: term)
        return result
    }

    /// Adds found readings to the terms that are still there. A spelling that belongs to another term stays with it.
    public static func merging(_ readings: [String: [String]], into list: [GlossaryTerm]) -> [GlossaryTerm] {
        var result = list
        for index in result.indices {
            guard let found = readings[result[index].text] else { continue }
            var taken = Set<String>()
            for (other, term) in result.enumerated() where other != index { taken.formUnion(([term.text] + term.heard).map(key)) }
            result[index].heard = clean(result[index].heard + found.filter { !taken.contains(key($0)) }, for: result[index].text)
        }
        return result
    }

    public struct Correction: Equatable {
        public var list: [GlossaryTerm]
        /// What was done, for the user.
        public var note: String
    }

    public struct Refusal: Error, Equatable {
        public var message: String
    }

    /// Records that `wrong` in a transcript means `right`.
    public static func correcting(_ wrong: String, to right: String, in list: [GlossaryTerm]) -> Result<Correction, Refusal> {
        let wrong = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty, !right.isEmpty else { return .failure(Refusal(message: "두 표기를 모두 적어 주세요.")) }
        guard wrong != right else { return .failure(Refusal(message: "틀린 표기와 올바른 표기가 같습니다.")) }

        var list = list
        let target = index(of: right, in: list)
        if key(wrong) == key(right) {
            // Only case or spacing differs, which the term's own spelling already covers.
            if let target { list[target].text = right } else { list.append(GlossaryTerm(right)) }
            return .success(Correction(list: list, note: "'\(right)' 표기로 등록했습니다."))
        }
        // As a term of its own it is a correct word, not a mistake.
        if let own = list.indices.first(where: { $0 != target && key(list[$0].text) == key(wrong) }) {
            return .failure(Refusal(message: "'\(list[own].text)'은(는) 등록된 용어입니다. 잘못 등록했다면 용어 탭에서 먼저 지워 주세요."))
        }
        if let target, list[target].heard.contains(where: { key($0) == key(wrong) }) {
            return .failure(Refusal(message: "이미 '\(list[target].text)'의 틀린 표기로 등록되어 있습니다."))
        }
        // One spelling can only mean one term; the newest statement wins.
        var previous: String?
        for index in list.indices where index != target && list[index].heard.contains(where: { key($0) == key(wrong) }) {
            previous = previous ?? list[index].text
            list[index].heard.removeAll { key($0) == key(wrong) }
        }
        let name: String
        if let target {
            list[target].heard.append(wrong)
            name = list[target].text
        } else {
            list.append(GlossaryTerm(right, heard: [wrong]))
            name = right
        }
        let note = previous.map { "'\(wrong)'을(를) '\($0)'에서 '\(name)'(으)로 옮겼습니다." }
            ?? "'\(wrong)'을(를) '\(name)'의 틀린 표기로 등록했습니다."
        return .success(Correction(list: list, note: note))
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
