import AppKit
import Carbon
import VoiceCore

/// Everything `PasteInserter` touches outside itself. Replaceable only by the checks.
@_spi(Checks) public struct InsertEnvironment {
    public var pasteboard: NSPasteboard = .general
    public var limits = SnapshotLimits()
    /// Long enough for slow Electron apps to read the pasteboard after Cmd+V.
    public var restoreDelay: Duration = .milliseconds(500)
    public var isTrusted: () -> Bool = { AXIsProcessTrusted() }
    public var frontmost: () -> InsertTarget? = {
        NSWorkspace.shared.frontmostApplication.map {
            InsertTarget(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, appName: $0.localizedName ?? "")
        }
    }
    public var isSecureInput: () -> Bool = { IsSecureEventInputEnabled() }
    public var isSecureField: (pid_t) -> Bool = { focusedElementIsSecure(pid: $0) }
    public var modifiersHeld: () -> Bool = {
        !CGEventSource.flagsState(.combinedSessionState)
            .isDisjoint(with: [.maskControl, .maskAlternate, .maskShift, .maskCommand])
    }
    public var pasteKeyCode: () -> CGKeyCode = { KeyLayout.currentPasteKeyCode() }
    public var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    public init() {}
}

private func focusedElementIsSecure(pid: pid_t) -> Bool {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
          let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
    let element = focused as! AXUIElement
    AXUIElementSetMessagingTimeout(element, 0.25)
    var subrole: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
    return subrole as? String == kAXSecureTextFieldSubrole
}
