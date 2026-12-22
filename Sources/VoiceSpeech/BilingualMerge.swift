import Foundation
import NaturalLanguage

/// One recognised word. `text` keeps the recogniser's own leading space.
@_spi(Checks) public struct SpokenWord: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public var confidence: Double
    /// False while the recogniser may still change the word.
    public var isFinal = true
    public init(_ text: String, _ start: Double, _ end: Double, _ confidence: Double) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

/// Korean and English recognisers hear the same audio. The Korean text is the base; stretches the English one is sure of
/// replace whatever the Korean one made of them.
@_spi(Checks) public enum BilingualMerge {
    /// Single English words inside Korean sentences are left to the Korean recogniser and the polishing step.
    static let minimumWords = 3

    public static func merge(korean: [SpokenWord], english: [SpokenWord]) -> String {
        let parts = split(korean: korean, english: english)
        return parts.settled + parts.open
    }

    /// `settled` ends at the first word that may still change.
    public static func split(korean: [SpokenWord], english: [SpokenWord]) -> (settled: String, open: String) {
        var pieces: [(end: Double, text: String, english: Bool, final: Bool)] = []
        var base = korean
        for stretch in stretches(english) {
            let from = max(stretch[0].start, stretch[0].end - 0.6), to = stretch[stretch.count - 1].end
            // Recognisers stretch a word over the silence or foreign speech before it, so both tests are needed.
            base.removeAll { $0.end <= to + 0.15 && ($0.start + $0.end) / 2 >= from }
            pieces.append((to, stretch.map(\.text).joined(), true, stretch.allSatisfy(\.isFinal)))
        }
        pieces += base.map { ($0.end, $0.text, false, $0.isFinal) }
        let ordered = pieces.enumerated().sorted { ($0.element.end, $0.offset) < ($1.element.end, $1.offset) }.map(\.element)

        var settled = "", open = "", isOpen = false
        var last: Character?, wasEnglish = false
        for piece in ordered {
            var text = piece.text
            if let last, !last.isWhitespace, piece.english || wasEnglish, text.first?.isWhitespace == false { text = " " + text }
            isOpen = isOpen || !piece.final
            if isOpen { open += text } else { settled += text }
            last = text.last ?? last
            wasEnglish = piece.english
        }
        return (settled, open)
    }

    /// Runs of confident words, tolerating single doubtful words inside.
    static func stretches(_ words: [SpokenWord]) -> [[SpokenWord]] {
        var result: [[SpokenWord]] = []
        var run: [SpokenWord] = []
        func close() {
            while let last = run.last, last.confidence < 0.5 { run.removeLast() }
            if run.count >= minimumWords, run.map(\.confidence).reduce(0, +) / Double(run.count) >= 0.8 { result.append(run) }
            run = []
        }
        for word in words {
            if word.confidence >= 0.5 {
                run.append(word)
            } else if let last = run.last, last.confidence >= 0.5 {
                run.append(word)
            } else {
                close()
            }
        }
        close()
        return result
    }

    /// The provisional English words worth showing. Noise made of the Korean before them arrives earlier, so
    /// each burst of words is judged on its own.
    static func liveEnglish(_ english: [SpokenWord], korean: [SpokenWord]) -> [SpokenWord] {
        var bursts: [[SpokenWord]] = []
        for word in english {
            if let last = bursts.last?.last, word.end - last.end <= 1.2 { bursts[bursts.count - 1].append(word) } else { bursts.append([word]) }
        }
        return bursts.filter { looksEnglish($0, korean: korean) }.flatMap { $0 }.map { word in
            var word = word
            word.confidence = 1
            return word
        }
    }

    /// Provisional words carry no confidence, so judge the English ones by how they read
    /// and by how much more there is of them than of the Korean ones heard meanwhile.
    public static func looksEnglish(_ english: [SpokenWord], korean: [SpokenWord]) -> Bool {
        guard english.count >= minimumWords, let first = english.first, let last = english.last else { return false }
        let letters = english.reduce(0) { $0 + $1.text.filter(\.isLetter).count }
        // The Korean recogniser writes some English words itself; only Hangul speaks against English.
        let other = korean.filter { $0.end >= first.end - 0.3 && $0.end <= last.end + 0.15 }
            .reduce(0) { $0 + $1.text.filter { ("가"..."힣").contains($0) }.count }
        guard letters >= other * 2 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(english.map(\.text).joined())
        return recognizer.languageHypotheses(withMaximum: 1)[.english] ?? 0 >= 0.8
    }
}

/// Collects one recogniser's results: final words, and provisional words timed by when they first appeared.
struct WordTrack {
    /// Roughly how long after being spoken a provisional word appears.
    private static let lag = 0.7
    private(set) var final: [SpokenWord] = []
    private var tail: [(range: ClosedRange<Double>, words: [SpokenWord])] = []
    var provisional: [SpokenWord] { tail.flatMap(\.words) }

    mutating func addFinal(_ words: [SpokenWord], through end: Double) {
        final += words
        tail.removeAll { $0.range.lowerBound < end }
    }

    mutating func addProvisional(_ text: String, range: ClosedRange<Double>, now: Double) {
        let old = tail.filter { $0.range.lowerBound < range.upperBound && range.lowerBound < $0.range.upperBound }
        let known = old.flatMap(\.words)
        tail.removeAll { segment in old.contains { $0.range == segment.range } }
        var words: [SpokenWord] = []
        for part in Self.split(text) {
            let time = words.count < known.count ? known[words.count].end : max(0, now - Self.lag)
            var word = SpokenWord(part, time, time, 0)
            word.isFinal = false
            words.append(word)
        }
        let index = tail.firstIndex { $0.range.lowerBound > range.lowerBound } ?? tail.endIndex
        tail.insert((range, words), at: index)
    }

    /// Splits before each space, so that joining the parts gives the text back.
    static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var previousIsSpace = true
        for character in text {
            if parts.isEmpty || character.isWhitespace && !previousIsSpace { parts.append("") }
            parts[parts.count - 1].append(character)
            previousIsSpace = character.isWhitespace
        }
        return parts
    }
}
