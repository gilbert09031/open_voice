import AppKit
import Carbon
import VoiceCore

/// Inserts text by putting it on the pasteboard, sending Cmd+V and restoring what was there.
/// Nothing runs between calls.
@MainActor
public final class PasteInserter: TextInserting {
    private let env: InsertEnvironment
    /// Calls run one at a time, so a second insert never overwrites text the first paste has not read yet
    /// and never mistakes our temporary text for the user's clipboard.
    private var tail: Task<InsertOutcome, Never>?

    public convenience init() { self.init(environment: InsertEnvironment()) }

    @_spi(Checks) public init(environment: InsertEnvironment) { env = environment }

    public var isTrusted: Bool { env.isTrusted() }

    public func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    public func currentTarget() -> InsertTarget? {
        guard let app = env.frontmost(), app.pid != getpid() else { return nil }
        return app
    }

    public func copy(_ text: String) {
        env.pasteboard.clearContents()
        env.pasteboard.setString(text, forType: .string)
    }

    public func insert(_ text: String, into target: InsertTarget?) async -> InsertOutcome {
        let previous = tail
        let task = Task { @MainActor in
            _ = await previous?.value
            return await self.paste(text, into: target)
        }
        tail = task
        return await task.value
    }

    private func paste(_ text: String, into target: InsertTarget?) async -> InsertOutcome {
        guard env.isTrusted() else { return fallBack(text, "손쉬운 사용 권한이 없어 복사만 했습니다") }

        // The hotkey's Control/Option may still be down.
        for _ in 0..<20 where env.modifiersHeld() {
            try? await Task.sleep(for: .milliseconds(25))
        }

        let saved = PasteboardSnapshot(env.pasteboard, limits: env.limits)

        // No suspension from here to the key events, so these checks still hold when we paste.
        guard let target, env.frontmost()?.pid == target.pid else {
            return fallBack(text, "입력하던 앱이 바뀌어 복사만 했습니다")
        }
        if env.isSecureInput() { return fallBack(text, "보안 입력 중이라 복사만 했습니다") }
        if env.isSecureField(target.pid) { return fallBack(text, "비밀번호 입력란이라 복사만 했습니다") }
        guard let events = pasteEvents(keyCode: env.pasteKeyCode()) else {
            return fallBack(text, "붙여넣기에 실패해 복사만 했습니다")
        }

        // If the old contents cannot be saved, the text simply stays as an ordinary copy.
        guard let saved else {
            copy(text)
            events.forEach(env.post)
            return .inserted
        }

        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: .transient)
        item.setData(Data(), forType: .concealed)
        env.pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard env.pasteboard.writeObjects([item]) else {
            saved.restore(to: env.pasteboard)
            return fallBack(text, "붙여넣기에 실패해 복사만 했습니다")
        }
        let ours = env.pasteboard.changeCount
        events.forEach(env.post)

        try? await Task.sleep(for: env.restoreDelay)
        if env.pasteboard.changeCount == ours { saved.restore(to: env.pasteboard) }
        return .inserted
    }

    private func fallBack(_ text: String, _ reason: String) -> InsertOutcome {
        copy(text)
        return .copiedOnly(reason: reason)
    }

    /// Cmd down, V down, V up, Cmd up. Flags are set explicitly so physically held keys do not leak in.
    private func pasteEvents(keyCode: CGKeyCode) -> [CGEvent]? {
        let source = CGEventSource(stateID: .privateState)
        let command = CGKeyCode(kVK_Command)
        let strokes: [(CGKeyCode, Bool, CGEventFlags)] = [
            (command, true, .maskCommand),
            (keyCode, true, .maskCommand),
            (keyCode, false, .maskCommand),
            (command, false, []),
        ]
        let events = strokes.compactMap { code, down, flags -> CGEvent? in
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            return event
        }
        return events.count == strokes.count ? events : nil
    }
}

extension NSPasteboard.PasteboardType {
    @_spi(Checks) public static let transient = Self("org.nspasteboard.TransientType")
    @_spi(Checks) public static let concealed = Self("org.nspasteboard.ConcealedType")
}
