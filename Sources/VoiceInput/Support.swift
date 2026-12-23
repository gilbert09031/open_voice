import AppKit
import VoiceCore
import VoiceFlow
import VoiceInsert

enum SingleInstance {
    /// The lock is held until the process ends, however it ends.
    static func acquire() -> Bool {
        let folder = URL.applicationSupportDirectory.appending(path: "VoiceInput", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let descriptor = open(folder.appending(path: "instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return true }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }
}

/// `PasteInserter`, plus the one unasked request for Accessibility: at first launch, or when first needed.
@MainActor
final class TrustPromptingInserter: TextInserting {
    private static let askedKey = "accessibilityAsked"
    private let base = PasteInserter()

    var isTrusted: Bool { base.isTrusted }
    func requestTrust() { base.requestTrust() }
    func currentTarget() -> InsertTarget? { base.currentTarget() }
    func copy(_ text: String) { base.copy(text) }

    func insert(_ text: String, into target: InsertTarget?) async -> InsertOutcome {
        let outcome = await base.insert(text, into: target)
        if case .copiedOnly = outcome { requestTrustOnce() }
        return outcome
    }

    /// macOS lists the app under Accessibility only after it has asked.
    func requestTrustOnce() {
        guard !base.isTrusted, !UserDefaults.standard.bool(forKey: Self.askedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.askedKey)
        base.requestTrust()
    }
}

/// Keeps App Nap away while an utterance or a command is in progress, and not a moment longer.
@MainActor
final class DictationActivity {
    private var token: (any NSObjectProtocol)?

    func update(isIdle: Bool) {
        if isIdle {
            if let token { ProcessInfo.processInfo.endActivity(token) }
            token = nil
        } else if token == nil {
            token = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "dictation")
        }
    }
}
