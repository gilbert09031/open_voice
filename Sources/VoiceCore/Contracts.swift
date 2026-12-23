import Foundation

// Module boundaries.

// MARK: Speech

public struct TranscriptUpdate: Sendable, Equatable {
    /// Text the recognizer will not change any more.
    public var finalized: String
    /// Text that may still be replaced. Always the complete current tail, not a delta.
    public var volatile: String
    public init(finalized: String = "", volatile: String = "") {
        self.finalized = finalized
        self.volatile = volatile
    }
    public var text: String { finalized + volatile }
}

public enum AudioInput: Sendable {
    case microphone
    /// For checks and benchmarks. `realtime` paces the file at playback speed.
    case file(URL, realtime: Bool)
}

public enum SpeechError: Error, Sendable, Equatable {
    case microphoneDenied
    case localeUnsupported
    case modelUnavailable(String)
    case audioFailed(String)
}

public protocol SpeechService: Sendable {
    /// Returns once audio is being captured. Audio spoken while the recognizer is still starting must not be lost.
    /// `onUpdate` may be called on any thread.
    func start(_ input: AudioInput, onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) async throws -> any SpeechSession
}

public protocol SpeechSession: Sendable {
    /// Stops capture, flushes the recognizer and returns the whole finalized text.
    func finish() async throws -> String
    /// Stops capture at once and discards everything. Safe to call more than once and after `finish`.
    func cancel() async
}

// MARK: Polishing

public enum PolishEngine: String, Codable, Sendable, CaseIterable { case claude, codex, raw }

public struct PolishOptions: Sendable, Equatable {
    public var engine: PolishEngine
    /// Try Codex when Claude fails quickly (not logged in, limit reached). Never after a timeout.
    public var codexFallback: Bool
    public var glossary: [GlossaryTerm]
    public var commands: [SpokenCommand]
    public var symbols: [SpokenSymbol]
    /// Seconds to wait for Claude; nil waits until it answers or the user cancels.
    public var timeout: TimeInterval?
    public init(engine: PolishEngine = .claude, codexFallback: Bool = false, glossary: [GlossaryTerm] = [],
                commands: [SpokenCommand] = [], symbols: [SpokenSymbol] = [], timeout: TimeInterval? = nil) {
        self.engine = engine
        self.codexFallback = codexFallback
        self.glossary = glossary
        self.commands = commands
        self.symbols = symbols
        self.timeout = timeout
    }
}

public struct PolishResult: Sendable, Equatable {
    public var text: String
    /// The engine that produced `text`; `.raw` means no model was used: the transcript, with spoken commands applied.
    public var engine: PolishEngine
    /// Why the raw text was used, or nil. User-facing Korean, short.
    public var note: String?
    public var elapsed: TimeInterval
    public init(text: String, engine: PolishEngine, note: String? = nil, elapsed: TimeInterval = 0) {
        self.text = text
        self.engine = engine
        self.note = note
        self.elapsed = elapsed
    }
}

public protocol PolishService: Sendable {
    /// Cheap and non-blocking. Must not start a process.
    func makeSession(_ options: PolishOptions) -> any PolishSession
}

/// One session per utterance.
public protocol PolishSession: Sendable {
    /// Start the CLI in the background so it is ready when speech ends. Idempotent.
    func warmUp()
    /// Never throws: any failure yields the raw text. The CLI process is gone when this returns.
    func polish(_ raw: String) async -> PolishResult
    /// Kill the process. Safe to call more than once and at any time.
    func cancel()
}

// MARK: Insertion

public struct InsertTarget: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var appName: String
    public init(pid: Int32, bundleID: String?, appName: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
    }
}

public enum InsertOutcome: Sendable, Equatable {
    case inserted
    /// Not pasted; the text was left on the clipboard. The reason is user-facing Korean.
    case copiedOnly(reason: String)
}

@MainActor
public protocol TextInserting: AnyObject {
    var isTrusted: Bool { get }
    /// Shows the system prompt for Accessibility. Call only from a user action.
    func requestTrust()
    func currentTarget() -> InsertTarget?
    func insert(_ text: String, into target: InsertTarget?) async -> InsertOutcome
    func copy(_ text: String)
}

// MARK: Media

/// Pauses whatever is playing while the microphone is open.
@MainActor
public protocol MediaPausing: AnyObject {
    /// Returns at once. Does nothing when nothing is playing.
    func pause()
    /// Returns at once. Resumes only what the last `pause()` stopped; safe to call at any time, any number of times.
    func resume()
    /// Like `resume()`, but returns only once it is done or a short limit has passed. For quitting.
    func resumeBeforeQuit()
}

// MARK: UI

public enum PanelPhase: Sendable, Equatable {
    case listening
    case polishing
    /// Final state. `note` is set when something fell back (raw text used, only copied).
    case done(text: String, note: String?)
    case failed(message: String)
    /// Computer use: what is being done right now.
    case working(step: String)
    /// Computer use: waits for the user to allow or refuse one action.
    case confirm(question: String)
}

@MainActor
public protocol LivePanelPresenting: AnyObject {
    /// Must never take focus from the app the user is typing in.
    func show()
    func update(_ update: TranscriptUpdate)
    func setPhase(_ phase: PanelPhase)
    func hide(after delay: TimeInterval)
}

@MainActor
public protocol HotkeyRegistering: AnyObject {
    /// Replaces the previous toggle hotkey.
    func registerToggle(_ hotkey: Hotkey, handler: @escaping @MainActor () -> Void) throws
    /// Escape is captured system-wide only while this is set. Pass nil to release it.
    func setCancelHandler(_ handler: (@MainActor () -> Void)?)
}

// MARK: Storage

/// Carbon virtual key code and Carbon modifier mask (cmdKey, optionKey, controlKey, shiftKey).
public struct Hotkey: Codable, Sendable, Equatable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
    /// Right Control, tapped on its own.
    public static let standard = Hotkey(keyCode: 62, modifiers: 0)
    /// Right Control and Right Shift, tapped together.
    public static let agentStandard = Hotkey(keyCode: 60, modifiers: 0x8000)
    /// Right-hand modifier keys without any other key; needs Accessibility, unlike ordinary combinations.
    public var isModifierTap: Bool { ModifierTap.supports(self) }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var hotkey: Hotkey = .standard
    public var engine: PolishEngine = .claude
    public var codexFallback = false
    public var glossary = AppSettings.defaultGlossary
    public var commands = AppSettings.defaultCommands
    public var symbols = AppSettings.defaultSymbols
    /// Pause music and video while dictating.
    public var pauseMedia = true
    public var keepHistory = true
    public var agentHotkey: Hotkey = .agentStandard
    public var agentModel: AgentModel = .claude
    /// Bundle identifiers computer use neither reads nor controls, on top of `AgentPolicy.alwaysBlocked`.
    public var agentBlockedApps: [String] = AppSettings.defaultBlockedApps
    public init() {}
    public var polishOptions: PolishOptions {
        PolishOptions(engine: engine, codexFallback: codexFallback, glossary: glossary,
                      commands: commands, symbols: symbols)
    }
}

public struct HistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var date: Date
    public var raw: String
    public var result: String
    public var engine: PolishEngine
    public init(id: UUID = UUID(), date: Date = Date(), raw: String, result: String, engine: PolishEngine) {
        self.id = id
        self.date = date
        self.raw = raw
        self.result = result
        self.engine = engine
    }
}

@MainActor
public protocol SettingsStoring: AnyObject {
    var settings: AppSettings { get set }
    /// Called on the main actor after `settings` changes.
    var onChange: ((AppSettings) -> Void)? { get set }
}

@MainActor
public protocol HistoryStoring: AnyObject {
    var entries: [HistoryEntry] { get }
    func add(_ entry: HistoryEntry)
    func clear()
}
