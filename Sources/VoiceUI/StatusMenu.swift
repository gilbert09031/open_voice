import AppKit
import VoiceCore

@MainActor
public final class StatusMenu: NSObject, NSMenuDelegate {
    public enum State: Sendable { case idle, listening, polishing, commanding, working }

    public var state: State = .idle { didSet { refresh() } }
    public var hotkey: Hotkey { didSet { refresh() } }

    /// Nil hides the computer use item.
    public var agentHotkey: Hotkey? { didSet { refresh() } }

    private let isTrusted: () -> Bool
    private let hasRecentResult: () -> Bool
    private let onToggle: () -> Void
    private let onAgent: () -> Void
    private let onCopyRecent: () -> Void
    private let onSettings: () -> Void
    private let onRequestTrust: () -> Void
    private let onQuit: () -> Void

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let toggleItem = NSMenuItem()
    private let agentItem = NSMenuItem()
    private let copyItem = NSMenuItem()
    private let trustItem = NSMenuItem()

    @_spi(Checks) public var menu: NSMenu { item.menu! }
    @_spi(Checks) public var button: NSStatusBarButton? { item.button }

    public init(
        hotkey: Hotkey,
        agentHotkey: Hotkey? = nil,
        isTrusted: @escaping () -> Bool,
        hasRecentResult: @escaping () -> Bool,
        onToggle: @escaping () -> Void,
        onAgent: @escaping () -> Void = {},
        onCopyRecent: @escaping () -> Void,
        onSettings: @escaping () -> Void,
        onRequestTrust: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.hotkey = hotkey
        self.agentHotkey = agentHotkey
        self.onAgent = onAgent
        self.isTrusted = isTrusted
        self.hasRecentResult = hasRecentResult
        self.onToggle = onToggle
        self.onCopyRecent = onCopyRecent
        self.onSettings = onSettings
        self.onRequestTrust = onRequestTrust
        self.onQuit = onQuit
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        configure(toggleItem, "", #selector(toggle))
        configure(agentItem, "컴퓨터 유즈 시작", #selector(startAgent))
        configure(copyItem, "최근 결과 복사", #selector(copyRecent))
        let settings = NSMenuItem()
        configure(settings, "설정…", #selector(openSettings))
        configure(trustItem, "손쉬운 사용 권한 켜기…", #selector(requestTrust))
        let quit = NSMenuItem()
        configure(quit, "종료", #selector(quitApp))
        for entry in [toggleItem, agentItem, copyItem, .separator(), settings, trustItem, .separator(), quit] {
            menu.addItem(entry)
        }
        copyItem.isEnabled = false
        trustItem.isHidden = true
        item.menu = menu
        refresh()
    }

    public func menuWillOpen(_ menu: NSMenu) {
        copyItem.isEnabled = hasRecentResult()
        trustItem.isHidden = isTrusted()
    }

    private func configure(_ entry: NSMenuItem, _ title: String, _ action: Selector) {
        entry.title = title
        entry.target = self
        entry.action = action
    }

    private func refresh() {
        let (symbol, description): (String, String)
        switch state {
        case .idle: (symbol, description) = ("mic", "받아쓰기 대기")
        case .listening: (symbol, description) = ("mic.fill", "받아쓰기 듣는 중")
        case .polishing: (symbol, description) = ("waveform", "받아쓰기 다듬는 중")
        case .commanding: (symbol, description) = ("mic.fill", "컴퓨터 유즈 듣는 중")
        case .working: (symbol, description) = ("cursorarrow.rays", "컴퓨터 유즈 진행 중")
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.setAccessibilityLabel(description)
        toggleItem.title = state == .listening ? "받아쓰기 끝내기" : "받아쓰기 시작"
        toggleItem.isEnabled = state == .idle || state == .listening
        toggleItem.badge = NSMenuItemBadge(string: hotkey.displayString)
        agentItem.isHidden = agentHotkey == nil
        agentItem.title = state == .commanding ? "명령 끝내기" : "컴퓨터 유즈 시작"
        agentItem.isEnabled = state == .idle || state == .commanding
        if let agentHotkey { agentItem.badge = NSMenuItemBadge(string: agentHotkey.displayString) }
    }

    @objc private func toggle() { onToggle() }
    @objc private func startAgent() { onAgent() }
    @objc private func copyRecent() { onCopyRecent() }
    @objc private func openSettings() { onSettings() }
    @objc private func requestTrust() { onRequestTrust() }
    @objc private func quitApp() { onQuit() }
}
