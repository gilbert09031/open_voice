import AppKit
import AVFoundation
import VoiceCore
import VoiceFlow
import VoiceInsert
import VoiceMedia
import VoicePolish
import VoiceSpeech
import VoiceStorage
import VoiceUI

/// Creates the parts and connects them. All behaviour lives in the modules.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = SettingsStore()
    private let history = HistoryStore()
    private let inserter = TrustPromptingInserter()
    private let hotkeys = CarbonHotkeys()
    private let media = MediaController()
    private let activity = DictationActivity()
    private var controller: DictationController!
    private var menu: StatusMenu!
    private var settingsWindow: SettingsWindowController?
    private var signals: [any DispatchSourceSignal] = []
    private var quitPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let panel = LivePanel { [inserter] in inserter.copy($0) }
        controller = DictationController(speech: AppleSpeechService(), polish: CLIPolishService(), inserter: inserter,
                                         panel: panel, hotkeys: hotkeys, settings: settings, history: history, media: media)
        menu = StatusMenu(
            hotkey: settings.settings.hotkey,
            isTrusted: { [inserter] in inserter.isTrusted },
            hasRecentResult: { [weak self] in self?.controller.lastResult != nil },
            onToggle: { [weak self] in self?.toggle() },
            onCopyRecent: { [weak self] in self?.copyRecent() },
            onSettings: { [weak self] in self?.openSettings() },
            onRequestTrust: { [inserter] in inserter.requestTrust() },
            onQuit: { NSApp.terminate(nil) })
        controller.onStateChange = { [weak self] in self?.stateChanged($0) }
        settings.onChange = { [weak self] in
            self?.menu.hotkey = $0.hotkey
        }

        quitOnSignals()
        returnFocusWhenWindowsClose()
        if let message = register(settings.settings.hotkey) { reportHotkeyFailure(message) }
        requestPermissions()
    }

    /// Asked up front so the first dictation is not interrupted. macOS shows each prompt once.
    private func requestPermissions() {
        inserter.requestTrustOnce()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    /// Also reached by the Quit menu item, signals and logout.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // While pasting, the clipboard holds our text for a moment: let it be restored first.
        if controller.state == .inserting {
            quitPending = true
            return .terminateLater
        }
        // Kills the CLI before returning; the microphone goes with the process.
        controller.cancel()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        media.resumeBeforeQuit()
        history.flush()
    }

    private func toggle() {
        guard !quitPending else { return }
        controller.toggle()
    }

    private func stateChanged(_ state: DictationController.State) {
        switch state {
        case .idle: menu.state = .idle
        case .starting, .listening: menu.state = .listening
        case .finishing, .polishing, .inserting: menu.state = .polishing
        }
        activity.update(isIdle: state == .idle)
        if state == .idle, quitPending {
            // After the controller has finished adding the history entry.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
            }
        }
    }

    private func copyRecent() {
        if let text = controller.lastResult { inserter.copy(text) }
    }

    /// Returns why the hotkey was refused, or nil. The previous one stays registered on failure.
    private func register(_ hotkey: Hotkey) -> String? {
        do {
            try hotkeys.registerToggle(hotkey) { [weak self] in
                guard let self, self.settingsWindow?.isRecordingHotkey != true else { return }
                self.toggle()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                settings: settings, history: history, termReader: CLITermReader(),
                applyHotkey: { [weak self] in self?.register($0) },
                formatHotkey: { $0.displayString },
                isAccessibilityTrusted: { [inserter] in inserter.isTrusted },
                requestAccessibility: { [inserter] in inserter.requestTrust() })
        }
        settingsWindow?.show()
    }

    private func reportHotkeyFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "단축키를 사용할 수 없어요"
        alert.informativeText = "\(message)\n메뉴 막대의 마이크 아이콘으로 받아쓰기를 시작할 수 있고, 설정에서 다른 단축키를 고를 수 있어요."
        NSApp.activate()
        alert.runModal()
        yieldActivation()
    }

    /// An accessory app stays active after its window closes; dictation would then have no target.
    private func returnFocusWhenWindowsClose() {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow, !(window is NSPanel), window.styleMask.contains(.titled) else { return }
                DispatchQueue.main.async { self?.yieldActivation() }
            }
        }
    }

    private func yieldActivation() {
        NSApp.hide(nil)
        NSApp.unhideWithoutActivation()
    }

    private func quitOnSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                // Not from inside this block: a delayed quit would then stall the main queue it waits for.
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated { NSApp.terminate(nil) }
                }
            }
            source.resume()
            signals.append(source)
        }
    }
}
