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

/// Asks a model once how Korean speakers say each term. Missing keys mean it could not tell.
public protocol TermReading: Sendable {
    func readings(for terms: [String]) async -> [String: [String]]
}
