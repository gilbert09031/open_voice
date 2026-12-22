import Foundation
import VoiceCore

/// Picks the glossary terms that matter for one transcript. Local and model-free.
@_spi(Checks) public enum Vocabulary {
    public struct Match: Equatable, Sendable {
        /// As written in the transcript; nil when the term has no known reading and is sent just in case.
        public var heard: String?
        public var term: String
        public init(heard: String?, term: String) {
            self.heard = heard
            self.term = term
        }
    }

    /// Exact matches first, then similar ones by score, then terms without any reading; ties by `uses`.
    public static func matches(in text: String, glossary: [GlossaryTerm], limit: Int = 20) -> [Match] {
        guard limit > 0, !glossary.isEmpty else { return [] }
        var exact: [String: [Int]] = [:]
        var sounds: [[Sound]] = Array(repeating: [], count: Phonetics.maxLength + 1)
        var unread: [Int] = []
        var known = Set<String>()
        for (index, term) in glossary.enumerated() {
            let name = term.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty, known.insert(name).inserted else { continue }
            var readings = Set(term.heard.map { key($0[...]) })
            readings.remove("")
            if readings.isEmpty { unread.append(index) }
            if term.text.contains(where: { $0.isASCII && $0.isLetter }) { readings.insert(key(term.text[...])) }
            for reading in readings {
                exact[reading, default: []].append(index)
                let codes = Phonetics.codes(reading)
                guard (Phonetics.minLength...Phonetics.maxLength).contains(codes.count) else { continue }
                sounds[codes.count].append(Sound(term: index, codes: codes, groups: Phonetics.groups(codes)))
            }
        }

        var hits: [Int: Hit] = [:]
        var rest: [Candidate] = []
        /// The recognizer glues the next word on: "타입스크립트에러".
        func addGlued(_ candidate: Candidate) {
            let characters = Array(candidate.key)
            guard characters.count > 2, characters.allSatisfy({ ("가"..."힣").contains($0) }) else { return }
            for length in stride(from: characters.count - 1, through: 2, by: -1) {
                guard let terms = exact[String(characters[..<length])] else { continue }
                var end = candidate.range.lowerBound
                var left = length
                while left > 0 {
                    if text[end].isLetter { left -= 1 }
                    end = text.index(after: end)
                }
                for index in terms where hits[index] == nil {
                    hits[index] = Hit(range: candidate.range.lowerBound..<end, words: candidate.words, score: 1.5)
                }
                return
            }
        }
        for candidate in candidates(in: text) {
            guard let terms = exact[candidate.key] else {
                rest.append(candidate)
                addGlued(candidate)
                continue
            }
            for index in terms {
                // A misheard spelling tells the model more than the right one that is also in the text.
                if let old = hits[index], old.score == 2, text[old.range] != glossary[index].text { continue }
                hits[index] = Hit(range: candidate.range, words: candidate.words, score: 2)
            }
        }
        for candidate in rest {
            let codes = Phonetics.codes(candidate.key)
            guard (Phonetics.minLength...Phonetics.maxLength).contains(codes.count) else { continue }
            let groups = Phonetics.groups(codes)
            for length in Phonetics.minLength...Phonetics.maxLength {
                let longest = max(length, codes.count)
                let allowed = Phonetics.allowedCost(length: longest)
                guard abs(length - codes.count) * Phonetics.cheapestChange <= allowed else { continue }
                for sound in sounds[length] {
                    let onlyHere = (groups & ~sound.groups).nonzeroBitCount, onlyThere = (sound.groups & ~groups).nonzeroBitCount
                    guard max(onlyHere, onlyThere) * Phonetics.cheapestChange <= allowed else { continue }
                    let old = hits[sound.term]
                    if let old, old.score > 1 { continue }
                    guard let cost = Phonetics.cost(codes, sound.codes, limit: allowed) else { continue }
                    let score = 1 - Double(cost) / Double(longest * 4)
                    if let old, (old.score, -old.words) >= (score, -candidate.words) { continue }
                    hits[sound.term] = Hit(range: candidate.range, words: candidate.words, score: score)
                }
            }
        }

        func before(_ a: Int, _ b: Int) -> Bool {
            (glossary[a].uses, -a) > (glossary[b].uses, -b)
        }
        let found = hits.sorted { a, b in
            a.value.score != b.value.score ? a.value.score > b.value.score : before(a.key, b.key)
        }.map { Match(heard: String(text[$0.value.range]), term: glossary[$0.key].text) }
        let others = unread.filter { hits[$0] == nil }.sorted(by: before).map { Match(heard: nil, term: glossary[$0].text) }
        return Array((found + others).prefix(limit))
    }

    private struct Sound {
        var term: Int
        var codes: [UInt8]
        var groups: UInt64
    }

    private struct Hit {
        var range: Range<String.Index>
        var words: Int
        /// 2 for an exact match, 1.5 when more follows without a space, otherwise at most 1.
        var score: Double
    }

    // MARK: Transcript

    private struct Candidate {
        var key: String
        var range: Range<String.Index>
        var words: Int
    }

    private static let particles = [
        "으로부터", "에서는", "에서도", "에게서", "으로는", "으로도", "이라고", "이라는", "이에요",
        "까지", "부터", "에서", "에게", "한테", "으로", "처럼", "보다", "마다", "하고", "이랑", "이나", "이야", "예요",
        "라고", "라는", "이란", "에는", "에도", "로는", "로도", "과는", "와는",
        "을", "를", "이", "가", "은", "는", "에", "로", "와", "과", "랑", "도", "의", "만", "야",
    ]
    private static let separators = Set<Character>(",!?;:()[]{}\"“”‘’…·、。，")

    /// Letters and digits only, plus the signs that tell C, C++ and C# apart.
    private static func key(_ text: Substring) -> String {
        String(text).precomposedStringWithCanonicalMapping.lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "#" }
    }

    /// Runs of one to three words, each also without a trailing particle. Repeated ones are listed once.
    private static func candidates(in text: String) -> [Candidate] {
        var words: [(range: Range<String.Index>, key: String)] = []
        for token in text.split(whereSeparator: { $0.isWhitespace || separators.contains($0) }) {
            var word = token
            while let first = word.first, first.isPunctuation { word.removeFirst() }
            while let last = word.last, last.isPunctuation, last != "#" { word.removeLast() }
            let key = key(word)
            if !key.isEmpty { words.append((word.startIndex..<word.endIndex, key)) }
        }
        var seen = Set<String>()
        var result: [Candidate] = []
        for first in words.indices {
            var prefix = ""
            for last in first..<min(first + 3, words.count) {
                let word = words[last]
                // Words on both sides of a comma or full stop are not one term.
                if last > first, !text[words[last - 1].range.upperBound..<word.range.lowerBound].allSatisfy(\.isWhitespace) { break }
                func add(_ key: String, until end: String.Index) {
                    guard seen.insert(key).inserted else { return }
                    result.append(Candidate(key: key, range: words[first].range.lowerBound..<end, words: last - first + 1))
                }
                add(prefix + word.key, until: word.range.upperBound)
                for particle in particles where word.key.count > particle.count && word.key.hasSuffix(particle) {
                    add(prefix + word.key.dropLast(particle.count),
                        until: text.index(word.range.upperBound, offsetBy: -particle.count))
                }
                prefix += word.key
            }
        }
        return result
    }
}

/// Edit distance over decomposed Hangul (and plain Latin letters). Costs are in quarters of one full change.
private enum Phonetics {
    static let minLength = 4
    static let maxLength = 64
    /// Any change between different `groups` costs at least this much.
    static let cheapestChange = 2

    /// Short words only forgive ㅐ/ㅔ-like slips; one changed letter there is usually another ordinary word.
    static func allowedCost(length: Int) -> Int {
        length <= 6 ? 1 : length <= 8 ? 3 : length * 17 / 25
    }

    // Codes: 0-18 leading consonants, 19-39 vowels, 40-58 final consonants (40 + the same leading one),
    // 59-84 Latin letters, 85-94 digits, 95-126 anything else.
    private static let silent = 11
    private static let finalNg = 51

    private static let finals: [[UInt8]] = [
        [], [0], [1], [0, 9], [2], [2, 12], [2, 18], [3], [5], [5, 0], [5, 6], [5, 7], [5, 9], [5, 16], [5, 17], [5, 18],
        [6], [7], [7, 9], [9], [10], [11], [12], [14], [15], [16], [17], [18],
    ]

    static func codes(_ key: String) -> [UInt8] {
        var result: [UInt8] = []
        for scalar in key.unicodeScalars {
            let value = Int(scalar.value)
            switch value {
            case 0xAC00...0xD7A3:
                let syllable = value - 0xAC00
                result.append(UInt8(syllable / 588))
                result.append(UInt8(19 + syllable % 588 / 28))
                for final in finals[syllable % 28] { result.append(40 + final) }
            case 97...122: result.append(UInt8(59 + value - 97))
            case 48...57: result.append(UInt8(85 + value - 48))
            default: result.append(UInt8(95 + value % 32))
            }
        }
        return result
    }

    /// One bit per kind of sound, to rule most pairs out without computing a distance.
    static func groups(_ codes: [UInt8]) -> UInt64 {
        codes.reduce(0) { $0 | 1 << UInt64(table.group[Int($1)]) }
    }

    private static let table = Table()

    private struct Table {
        var pair = [UInt8](repeating: 4, count: 128 * 128)
        var gap = [UInt8](repeating: 4, count: 128)
        var group = [UInt8](repeating: 0, count: 128)

        init() {
            func set(_ a: Int, _ b: Int, _ cost: UInt8) {
                pair[a * 128 + b] = cost
                pair[b * 128 + a] = cost
            }
            func each(_ members: [Int], _ cost: UInt8) {
                for a in members { for b in members where a != b { set(a, b, cost) } }
            }
            // Consonants, leading or final: ㄱㄲㅋ, ㄷㄸㅌ, ㅂㅃㅍ, ㅈㅉㅊ, ㅍㅎ, ㅅㅌ, ㅅㅆ.
            for (members, cost) in [([0, 1, 15], 2), ([3, 4, 16], 2), ([7, 8, 17], 2), ([12, 13, 14], 2),
                                    ([17, 18], 2), ([9, 16], 2), ([9, 10], 1)] as [([Int], UInt8)] {
                each(members + members.map { $0 + 40 }, cost)
            }
            for code in 0..<19 where code != silent { set(code, code + 40, 0) }
            each([42, 46, finalNg], 2)
            // Vowels, as 19 + index.
            for (a, b) in [(4, 8), (0, 4), (13, 18), (4, 18), (13, 17), (8, 12), (0, 2), (4, 6), (4, 14), (5, 15), (1, 10), (16, 20), (19, 20), (5, 6)] {
                set(19 + a, 19 + b, 2)
            }
            each([20, 22, 24, 26], 1) // ㅐㅒㅔㅖ
            each([29, 30, 34], 1) // ㅙㅚㅞ
            func letter(_ character: Character) -> Int { 59 + Int(character.asciiValue!) - 97 }
            for members in ["aeiou", "iy", "ckq", "sz", "bv", "fp"] { each(members.map(letter), 2) }
            for code in 0..<128 { pair[code * 128 + code] = 0 }

            gap[silent] = 2
            for code in 40...58 { gap[code] = 2 }

            for code in 0..<128 {
                switch code {
                case finalNg: group[code] = 63
                case 0...18, 40...58:
                    let base = code % 40
                    group[code] = UInt8(base == 10 ? 9 : base)
                case 22, 24, 26: group[code] = 20
                case 30, 34: group[code] = 29
                case 19...39: group[code] = UInt8(code)
                // Letters may share a bit; that only rules out fewer pairs.
                default: group[code] = UInt8(40 + (code - 59) % 23)
                }
            }
        }
    }

    /// Nil when the cost is over `limit`.
    static func cost(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int? {
        let table = table
        return table.pair.withUnsafeBufferPointer { pair in
            withUnsafeTemporaryAllocation(of: Int.self, capacity: b.count + 1) { row -> Int? in
                row.initialize(repeating: 0)
                for j in b.indices { row[j + 1] = row[j] + Int(table.gap[Int(b[j])]) }
                for x in a {
                    let line = Int(x) * 128, drop = Int(table.gap[Int(x)])
                    var diagonal = row[0]
                    row[0] += drop
                    var least = row[0]
                    for j in b.indices {
                        let above = row[j + 1]
                        let value = min(diagonal + Int(pair[line + Int(b[j])]), above + drop, row[j] + Int(table.gap[Int(b[j])]))
                        row[j + 1] = value
                        diagonal = above
                        least = min(least, value)
                    }
                    if least > limit { return nil }
                }
                return row[b.count] <= limit ? row[b.count] : nil
            }
        }
    }
}
