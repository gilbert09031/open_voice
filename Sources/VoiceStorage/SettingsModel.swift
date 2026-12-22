import AppKit
import Observation
import ServiceManagement
import VoiceCore

@_spi(Checks) public enum SettingsSection: String, CaseIterable, Identifiable {
    case general, polish, glossary, history
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "일반"
        case .polish: "다듬기"
        case .glossary: "용어"
        case .history: "기록"
        }
    }
}

/// Lives only while the window is open.
@MainActor @Observable
final class SettingsModel {
    @ObservationIgnored private let store: any SettingsStoring
    @ObservationIgnored private let historyStore: any HistoryStoring
    @ObservationIgnored private let applyHotkey: (Hotkey) -> String?
    @ObservationIgnored private let formatHotkey: (Hotkey) -> String
    @ObservationIgnored private let isTrusted: () -> Bool
    @ObservationIgnored let requestTrust: () -> Void
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    var section = SettingsSection.general { didSet { stopRecording(); refresh() } }
    private(set) var settings: AppSettings
    private(set) var history: [HistoryEntry] = []
    private(set) var trusted = false
    private(set) var loginStatus = SMAppService.Status.notRegistered
    private(set) var loginError: String?
    private(set) var isRecording = false
    private(set) var hotkeyError: String?
    var askToDeleteHistory = false

    init(store: any SettingsStoring, history: any HistoryStoring,
         applyHotkey: @escaping (Hotkey) -> String?, formatHotkey: @escaping (Hotkey) -> String,
         isTrusted: @escaping () -> Bool, requestTrust: @escaping () -> Void) {
        self.store = store
        self.historyStore = history
        self.applyHotkey = applyHotkey
        self.formatHotkey = formatHotkey
        self.isTrusted = isTrusted
        self.requestTrust = requestTrust
        settings = store.settings
        let sources: [(Notification.Name, AnyObject)] = [(Notification.Name.voiceSettingsChanged, store as AnyObject),
                                                         (.voiceHistoryChanged, history as AnyObject)]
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
    }

    private func change(_ body: (inout AppSettings) -> Void) {
        var value = store.settings
        body(&value)
        store.settings = value
        settings = store.settings
    }

    // MARK: General

    var hotkeyText: String { formatHotkey(settings.hotkey) }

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

    func startRecording() {
        guard monitor == nil else { return }
        hotkeyError = nil
        isRecording = true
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
        if isRecording { isRecording = false }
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
        stopRecording()
        hotkeyError = nil
        guard hotkey != store.settings.hotkey else { return }
        if let message = applyHotkey(hotkey) {
            hotkeyError = message
        } else {
            change { $0.hotkey = hotkey }
        }
    }

    func setPauseMedia(_ on: Bool) { change { $0.pauseMedia = on } }

    // MARK: Polishing

    func setEngine(_ engine: PolishEngine) { change { $0.engine = engine } }
    func setCodexFallback(_ on: Bool) { change { $0.codexFallback = on } }

    // MARK: Glossary

    func addTerm(_ term: String) -> Bool {
        guard let list = Glossary.adding(term, to: store.settings.glossary) else { return false }
        change { $0.glossary = list }
        return true
    }

    func renameTerm(_ old: String, to term: String) -> Bool {
        let list = store.settings.glossary
        guard let index = list.firstIndex(of: old),
              let result = Glossary.replacing(at: index, with: term, in: list) else { return false }
        change { $0.glossary = result }
        return true
    }

    func removeTerm(_ term: String) {
        change { $0.glossary.removeAll { $0 == term } }
    }

    // MARK: History

    func setKeepHistory(_ on: Bool) {
        change { $0.keepHistory = on }
        if !on, !historyStore.entries.isEmpty { askToDeleteHistory = true }
    }

    func clearHistory() {
        historyStore.clear()
        refresh()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
