import AppKit
import SwiftUI
import VoiceCore

@MainActor
public final class SettingsWindowController {
    private let settings: any SettingsStoring
    private let history: any HistoryStoring
    private let runs: (any AgentRunStoring)?
    private let termReader: (any TermReading)?
    private let applyHotkey: (Hotkey) -> String?
    private let applyAgentHotkey: (Hotkey) -> String?
    private let formatHotkey: (Hotkey) -> String
    private let isAccessibilityTrusted: () -> Bool
    private let requestAccessibility: () -> Void

    private var window: NSWindow?
    private var model: SettingsModel?
    private var observers: [NSObjectProtocol] = []

    /// - Parameter applyHotkey: registers the hotkey; returns a user-facing message if refused.
    public init(settings: any SettingsStoring,
                history: any HistoryStoring,
                runs: (any AgentRunStoring)? = nil,
                termReader: (any TermReading)? = nil,
                applyHotkey: @escaping (Hotkey) -> String?,
                applyAgentHotkey: @escaping (Hotkey) -> String? = { _ in nil },
                formatHotkey: @escaping (Hotkey) -> String,
                isAccessibilityTrusted: @escaping () -> Bool,
                requestAccessibility: @escaping () -> Void) {
        self.settings = settings
        self.history = history
        self.runs = runs
        self.termReader = termReader
        self.applyHotkey = applyHotkey
        self.applyAgentHotkey = applyAgentHotkey
        self.formatHotkey = formatHotkey
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.requestAccessibility = requestAccessibility
    }

    /// True while the recorder waits for a key; the toggle hotkey should be ignored then.
    public var isRecordingHotkey: Bool { model?.isRecording ?? false }

    public func show() {
        let window = self.window ?? makeWindow()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        model?.refresh()
    }

    public func close() {
        window?.close()
    }

    private func makeWindow() -> NSWindow {
        let model = SettingsModel(store: settings, history: history, runs: runs, termReader: termReader,
                                  applyHotkey: applyHotkey, applyAgentHotkey: applyAgentHotkey, formatHotkey: formatHotkey,
                                  isTrusted: isAccessibilityTrusted, requestTrust: requestAccessibility)
        let host = NSHostingController(rootView: SettingsView(model: model))
        host.sizingOptions = []
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                    backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = "VoiceInput 설정"
        window.contentViewController = host
        window.setContentSize(NSSize(width: 560, height: 540))
        window.contentMinSize = NSSize(width: 560, height: 480)
        window.center()
        self.window = window
        self.model = model

        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (SettingsWindowController) -> Void) {
            observers.append(center.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { action(self) }
                }
            })
        }
        observe(NSWindow.willCloseNotification) { $0.release() }
        observe(NSWindow.didBecomeKeyNotification) { $0.model?.refresh() }
        observe(NSWindow.didResignKeyNotification) { $0.model?.stopRecording() }
        return window
    }

    private func release() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        model?.invalidate()
        model = nil
        window?.contentViewController = nil
        window?.contentView = nil
        window = nil
    }

    // MARK: Checks

    /// Builds the window off screen without activating the app.
    @_spi(Checks) public func openOffscreen() {
        let window = self.window ?? makeWindow()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderBack(nil)
    }

    @_spi(Checks) public var openWindow: NSWindow? { window }

    @_spi(Checks) public func select(_ section: SettingsSection) { model?.section = section }

    @_spi(Checks) public func beginRecording() { model?.startRecording() }

    @_spi(Checks) public func beginRecordingAgent() { model?.startRecording(.agent) }

    @_spi(Checks) public func recordKey(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) {
        model?.record(keyCode: keyCode, flags: flags)
    }

    @_spi(Checks) public var hotkeyError: String? { model?.hotkeyError }

    @_spi(Checks) public func setKeepHistory(_ on: Bool) { model?.setKeepHistory(on) }

    @_spi(Checks) public var isAskingToDeleteHistory: Bool { model?.askToDeleteHistory ?? false }
}

/// A menu bar app has no Edit menu, so the usual editing shortcuts are handled here.
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command || flags == [.command, .shift] else { return false }
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        let action: Selector
        switch (event.keyCode, flags.contains(.shift)) {
        case (7, false): action = #selector(NSText.cut(_:))
        case (8, false): action = #selector(NSText.copy(_:))
        case (9, false): action = #selector(NSText.paste(_:))
        case (0, false): action = #selector(NSText.selectAll(_:))
        case (6, false): action = Selector(("undo:"))
        case (6, true): action = Selector(("redo:"))
        case (13, false): performClose(nil); return true
        default: return false
        }
        return NSApp.sendAction(action, to: nil, from: self)
    }
}
