import Foundation
import VoiceCore

/// Turns spoken symbols into written ones: "슬래시 사이드" → "/side", "해시태그 123" → "#123".
@_spi(Checks) public enum SpokenCommands {
    public struct Applied: Equatable, Sendable {
        public var text: String
        /// Pieces that must appear unchanged in the polished text.
        public var protected: [String] = []
        /// Extra instruction for the model when a symbol's name is left that only context can decide; else nil.
        public var hint: String?
    }

    /// What may follow a command without a space. Anything else makes it another word: "사이드바".
    private static let particles: Set<String> = [
        "은", "는", "이", "가", "을", "를", "의", "에", "도", "만", "로", "으로", "와", "과", "랑", "이랑", "나", "이나", "하고",
        "에서", "에게", "한테", "까지", "부터", "보다", "처럼", "마다", "대로", "밖에", "조차", "만큼", "같은", "같이",
        "에는", "에도", "에만", "에서는", "에서도", "에서만", "로는", "로도", "로만", "으로는", "으로도", "으로만", "까지만", "까지는", "부터는", "만으로",
        "라고", "이라고", "라는", "이라는", "라도", "이라도", "란", "이란", "야", "이야", "고", "이고", "인데", "인지", "인가",
        "요", "이요", "예요", "이에요", "입니다", "해", "해서", "해줘", "해주세요", "하자", "하면",
    ]

    public static func apply(_ text: String, commands: [SpokenCommand], symbols: [SpokenSymbol]) -> Applied {
        let source = Array(text)
        let folded = source.map { $0.lowercased() }
        // The recognizer sometimes writes the symbol itself, but apart from the next word: "# 123".
        let names = symbols
            .flatMap { symbol in
                (symbol.names + (symbol.names.isEmpty ? [] : [symbol.symbol])).map { (symbol: symbol.symbol, name: $0, key: key($0)) }
            }
            .filter { !$0.symbol.isEmpty && !$0.key.isEmpty }
            .sorted { $0.key.count > $1.key.count }
        let commands = commands
            .map { (written: $0.written, key: key($0.spoken)) }
            .filter { !$0.written.isEmpty && !$0.key.isEmpty }
            .sorted { $0.key.count > $1.key.count }

        /// The symbol name that is a whole word at `start`, and where it ends.
        func symbolName(at start: Int) -> (symbol: String, name: String, end: Int)? {
            guard start == 0 || !isWord(source[start - 1]) else { return nil }
            for item in names {
                if let end = match(item.key, in: folded, at: start), end == source.count || !isWord(source[end]) {
                    return (item.symbol, item.name, end)
                }
            }
            return nil
        }

        var output = ""
        var protected: [String] = []
        var undecided: [String] = []
        var index = 0
        while index < source.count {
            guard let found = symbolName(at: index) else {
                output.append(source[index])
                index += 1
                continue
            }
            var next = found.end
            while next < source.count, isGap(source[next]) { next += 1 }

            if let (written, stop) = registered(commands, symbol: found.symbol, in: source, folded, at: next) {
                output += written
                protected.append(written)
                index = stop
                continue
            }
            // "A / B" and "24 / 7" are not commands.
            if found.name == "/" {
                output.append(source[index])
                index = found.end
                continue
            }
            // A full stop separates two sentences ("네일 샵. PR 올려"), unless nothing was said before the name.
            let joins = output.allSatisfy(\.isWhitespace)
                || source[found.end..<next].allSatisfy { $0.isWhitespace || $0 == "," }
            if joins, next < source.count, isLatin(source[next]) {
                var stop = next
                while stop < source.count, isLatin(source[stop]) || connects(source, at: stop) { stop += 1 }
                let written = found.symbol + String(source[next..<stop])
                output += written
                protected.append(written)
                index = stop
                continue
            }
            // With nothing after it the name has nothing to be attached to.
            let entry = "\(found.name)(\(found.symbol))"
            if next < source.count, !undecided.contains(entry) { undecided.append(entry) }
            output += String(source[index..<found.end])
            index = found.end
        }

        if protected.count == 1, output.hasPrefix(protected[0]), output.dropFirst(protected[0].count).allSatisfy(isGap) {
            output = protected[0]
        }
        return Applied(text: output, protected: protected, hint: undecided.isEmpty ? nil : hint(undecided))
    }

    /// True when every piece is in `output` at least as often as it was written.
    public static func survived(_ protected: [String], in output: String) -> Bool {
        let output = Array(output)
        return Set(protected).allSatisfy { piece in
            count(Array(piece), in: output) >= protected.filter { $0 == piece }.count
        }
    }

    private static func hint(_ names: [String]) -> String {
        """
        기호를 말로 읽은 것일 수 있는 말: \(names.joined(separator: ", ")). 파일, 사람, 태그, 명령어를 가리키는 것이 분명할 때만 그 말을 기호로 바꾸어 다음 말에 붙여 쓴다. \
        파일 이름은 원래 영어 표기로, 번호는 숫자로 쓴다("골뱅이 리드미 파일" → "@README 파일", "해시태그 이십삼" → "#23"). \
        "골뱅이 무침", "네일 샵"처럼 보통 낱말이면 그대로 둔다.
        """
    }

    /// The longest registered command said at `start`, and where it ends.
    private static func registered(_ commands: [(written: String, key: [String])], symbol: String,
                                   in source: [Character], _ folded: [String], at start: Int) -> (String, Int)? {
        for command in commands where command.written.hasPrefix(symbol) {
            if let end = match(command.key, in: folded, at: start), endsCommand(source, at: end) {
                return (command.written, end)
            }
        }
        return nil
    }

    private static func endsCommand(_ text: [Character], at end: Int) -> Bool {
        guard end < text.count else { return true }
        guard isWord(text[end]) else { return !connects(text, at: end) }
        return particles.contains(String(text[end...].prefix(while: isWord)))
    }

    private static func key(_ text: String) -> [String] {
        text.filter { !$0.isWhitespace }.map { $0.lowercased() }
    }

    /// Compares without spaces; returns the index after the last matched character.
    private static func match(_ key: [String], in text: [String], at start: Int) -> Int? {
        var index = start
        for (position, part) in key.enumerated() {
            if position > 0 {
                while index < text.count, text[index].allSatisfy(\.isWhitespace) { index += 1 }
            }
            guard index < text.count, text[index] == part else { return nil }
            index += 1
        }
        return index
    }

    /// Occurrences of `piece` that are not part of a longer name: "/side" is not in "/side-chat".
    private static func count(_ piece: [Character], in text: [Character]) -> Int {
        guard !piece.isEmpty, text.count >= piece.count else { return 0 }
        return (0...(text.count - piece.count)).filter { start in
            let end = start + piece.count
            return text[start..<end].elementsEqual(piece)
                && (start == 0 || !isLatin(text[start - 1]))
                && (end == text.count || !isLatin(text[end]) && !connects(text, at: end))
        }.count
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// Space, or punctuation the recognizer adds at a pause.
    private static func isGap(_ character: Character) -> Bool { character.isWhitespace || ",.…·、。!?;:".contains(character) }

    private static func isLatin(_ character: Character) -> Bool { character.isASCII && isWord(character) }

    /// Joins two parts of one name, as in "README.md" or "code-review".
    private static func connects(_ text: [Character], at index: Int) -> Bool {
        "._-/".contains(text[index]) && index + 1 < text.count && isLatin(text[index + 1])
    }
}
