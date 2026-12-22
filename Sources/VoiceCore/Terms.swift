import Foundation

/// One glossary entry: the right spelling and how the recognizer writes it.
public struct GlossaryTerm: Codable, Sendable, Equatable, ExpressibleByStringLiteral {
    public var text: String
    /// Korean readings and misrecognitions seen before, for example "수파베이스" for "Supabase".
    public var heard: [String]
    /// Finished dictations that contained `text`; breaks ties when many terms match.
    public var uses: Int
    public init(_ text: String, heard: [String] = [], uses: Int = 0) {
        self.text = text
        self.heard = heard
        self.uses = uses
    }
    public init(stringLiteral value: String) { self.init(value) }
}

/// A command said after its symbol's name: "슬래시 사이드" with `spoken` "사이드" becomes "/side".
public struct SpokenCommand: Codable, Sendable, Equatable {
    public var spoken: String
    /// Complete, with its symbol.
    public var written: String
    public init(spoken: String, written: String) {
        self.spoken = spoken
        self.written = written
    }
}

public struct SpokenSymbol: Codable, Sendable, Equatable {
    public var symbol: String
    public var names: [String]
    public init(symbol: String, names: [String]) {
        self.symbol = symbol
        self.names = names
    }
}

public extension AppSettings {
    static let defaultGlossary = [
        GlossaryTerm("React Query", heard: ["리액트 쿼리", "리에트 쿼리"]),
        GlossaryTerm("Pull Request", heard: ["풀 리퀘스트", "쿨 리퀘스트"]),
        GlossaryTerm("TypeScript", heard: ["타입스크립트"]),
        GlossaryTerm("GitHub Actions", heard: ["깃허브 액션", "깃허브 액션스", "기터브 액션"]),
        GlossaryTerm("Docker", heard: ["도커"]),
        GlossaryTerm("useEffect", heard: ["유즈 이펙트"]),
    ]
    static let defaultCommands = [
        SpokenCommand(spoken: "사이드", written: "/side"),
        SpokenCommand(spoken: "사이드 챗", written: "/side"),
        SpokenCommand(spoken: "컴팩트", written: "/compact"),
        SpokenCommand(spoken: "코드 리뷰", written: "/code-review"),
    ]
    static let defaultSymbols = [
        SpokenSymbol(symbol: "/", names: ["슬래시", "슬래쉬", "슬러시"]),
        SpokenSymbol(symbol: "#", names: ["해시태그", "해시", "샵"]),
        SpokenSymbol(symbol: "@", names: ["골뱅이", "앳"]),
    ]

    mutating func countUses(in text: String) {
        for index in glossary.indices where !glossary[index].text.isEmpty && text.contains(glossary[index].text) {
            glossary[index].uses += 1
        }
    }
}

/// Asks a model once how Korean speakers say each term. Missing keys mean it could not tell.
public protocol TermReading: Sendable {
    func readings(for terms: [String]) async -> [String: [String]]
}
