import AppKit
import Observation
import ServiceManagement
import UniformTypeIdentifiers
import VoiceCore

@_spi(Checks) public enum SettingsSection: String, CaseIterable, Identifiable {
    case general, polish, glossary, commands, agent, history
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "일반"
        case .polish: "다듬기"
        case .glossary: "용어"
        case .commands: "명령어"
        case .agent: "컴퓨터 유즈"
        case .history: "기록"
        }
    }
}

enum HotkeySlot { case dictation, agent }

/// Lives only while the window is open.
@MainActor @Observable
final class SettingsModel {
    @ObservationIgnored let store: any SettingsStoring
    @ObservationIgnored private let historyStore: any HistoryStoring
    @ObservationIgnored let termReader: (any TermReading)?
    @ObservationIgnored private let runStore: (any AgentRunStoring)?
    @ObservationIgnored private let applyHotkey: (Hotkey) -> String?
    @ObservationIgnored private let applyAgentHotkey: (Hotkey) -> String?
    @ObservationIgnored private let formatHotkey: (Hotkey) -> String
    @ObservationIgnored private let isTrusted: () -> Bool
    @ObservationIgnored let requestTrust: () -> Void
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    var section = SettingsSection.general { didSet { stopRecording(); refresh() } }
    private(set) var settings: AppSettings
    private(set) var history: [HistoryEntry] = []
    private(set) var runs: [AgentRun] = []
    private(set) var trusted = false
    private(set) var loginStatus = SMAppService.Status.notRegistered
    private(set) var loginError: String?
    private(set) var recording: HotkeySlot?
    var isRecording: Bool { recording != nil }
    private(set) var hotkeyError: String?
    var askToDeleteHistory = false

    init(store: any SettingsStoring, history: any HistoryStoring, runs: (any AgentRunStoring)?, termReader: (any TermReading)?,
         applyHotkey: @escaping (Hotkey) -> String?, applyAgentHotkey: @escaping (Hotkey) -> String?, formatHotkey: @escaping (Hotkey) -> String,
         isTrusted: @escaping () -> Bool, requestTrust: @escaping () -> Void) {
        self.store = store
        self.historyStore = history
        self.runStore = runs
        self.termReader = termReader
        self.applyHotkey = applyHotkey
        self.applyAgentHotkey = applyAgentHotkey
        self.formatHotkey = formatHotkey
        self.isTrusted = isTrusted
        self.requestTrust = requestTrust
        settings = store.settings
        var sources: [(Notification.Name, AnyObject)] = [(Notification.Name.voiceSettingsChanged, store as AnyObject),
                                                         (.voiceHistoryChanged, history as AnyObject)]
        if let runs { sources.append((.voiceAgentRunsChanged, runs as AnyObject)) }
        for (name, object) in sources {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                // Both stores are main-actor isolated, so they post on the main thread.
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    func invalidate() {
        stopRecording()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    func refresh() {
        settings = store.settings
        trusted = isTrusted()
        if section == .general { loginStatus = SMAppService.mainApp.status }
        history = section == .history ? historyStore.entries : []
        runs = section == .agent ? runStore?.runs ?? [] : []
    }

    func change(_ body: (inout AppSettings) -> Void) {
        var value = store.settings
        body(&value)
        store.settings = value
        settings = store.settings
    }

    // MARK: General

    var hotkeyText: String { formatHotkey(settings.hotkey) }
    var agentHotkeyText: String { formatHotkey(settings.agentHotkey) }

    var launchesAtLogin: Bool { loginStatus == .enabled || loginStatus == .requiresApproval }

    func setLaunchAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "로그인 항목을 바꾸지 못했습니다. \(error.localizedDescription)"
        }
        loginStatus = SMAppService.mainApp.status
    }

    func startRecording(_ slot: HotkeySlot = .dictation) {
        guard monitor == nil else { return }
        hotkeyError = nil
        recording = slot
        var tap = ModifierTap()
        var keyPresses: UInt32 = 0
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                if let hotkey = tap.flagsChanged(flags: event.modifierFlags.rawValue,
                                              time: event.timestamp, inputs: keyPresses) {
                    MainActor.assumeIsolated { self.accept(hotkey) }
                }
                return event
            }
            keyPresses += 1
            MainActor.assumeIsolated { self.record(keyCode: event.keyCode, flags: event.modifierFlags) }
            return nil
        }
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if isRecording { recording = nil }
    }

    func record(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        if keyCode == 53, flags.intersection([.command, .control, .option, .shift]).isEmpty {
            hotkeyError = nil
            stopRecording()
            return
        }
        guard let hotkey = HotkeyInput.hotkey(keyCode: keyCode, flags: flags) else {
            hotkeyError = "⌘, ⌃, ⌥ 중 하나를 함께 눌러 주세요."
            return
        }
        accept(hotkey)
    }

    private func accept(_ hotkey: Hotkey) {
        let isAgent = recording == .agent
        stopRecording()
        hotkeyError = nil
        guard hotkey != (isAgent ? store.settings.agentHotkey : store.settings.hotkey) else { return }
        if hotkey == (isAgent ? store.settings.hotkey : store.settings.agentHotkey) {
            hotkeyError = isAgent ? "받아쓰기에 쓰고 있는 단축키입니다." : "컴퓨터 유즈에 쓰고 있는 단축키입니다."
        } else if let message = isAgent ? applyAgentHotkey(hotkey) : applyHotkey(hotkey) {
            hotkeyError = message
        } else {
            change { if isAgent { $0.agentHotkey = hotkey } else { $0.hotkey = hotkey } }
        }
    }

    func setPauseMedia(_ on: Bool) { change { $0.pauseMedia = on } }

    // MARK: Polishing

    func setEngine(_ engine: PolishEngine) { change { $0.engine = engine } }
    func setCodexFallback(_ on: Bool) { change { $0.codexFallback = on } }

    // MARK: Computer use

    func setAgentModel(_ model: AgentModel) { change { $0.agentModel = model } }

    func block(_ bundleID: String) {
        guard !store.settings.agentBlockedApps.contains(bundleID) else { return }
        change { $0.agentBlockedApps.append(bundleID) }
    }

    func unblock(_ bundleID: String) {
        change { $0.agentBlockedApps.removeAll { $0 == bundleID } }
    }

    func chooseAppToBlock() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "제외"
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        block(id)
    }

    func appName(_ bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
            FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")
        }
    }

    func clearRuns() {
        runStore?.clear()
        refresh()
    }

    struct ModelRecord: Identifiable {
        var id: AgentModel
        var done: Int
        var count: Int
        /// Median of the runs that were completed.
        var seconds: TimeInterval?
    }

    /// Runs the user stopped say nothing about the model.
    var modelRecords: [ModelRecord] {
        AgentModel.allCases.compactMap { model in
            let mine = runs.filter { $0.model == model && $0.outcome != .stopped }
            guard !mine.isEmpty else { return nil }
            let times = mine.filter { $0.outcome == .done }.map(\.seconds).sorted()
            return ModelRecord(id: model, done: times.count, count: mine.count, seconds: times.isEmpty ? nil : times[times.count / 2])
        }
    }

    // MARK: History

    func setKeepHistory(_ on: Bool) {
        change { $0.keepHistory = on }
        if !on, !historyStore.entries.isEmpty || runStore?.runs.isEmpty == false { askToDeleteHistory = true }
    }

    func clearHistory() {
        historyStore.clear()
        runStore?.clear()
        refresh()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
