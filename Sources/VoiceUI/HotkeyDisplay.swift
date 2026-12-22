import Carbon.HIToolbox
import VoiceCore

public extension Hotkey {
    /// For example "⌃⌥Space".
    var displayString: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        // Right-hand modifiers pressed together, for example "오른쪽 ⌃ + 오른쪽 ⇧".
        if modifiers & UInt32(rightControlKey) != 0 { text += "오른쪽 ⌃ + " }
        if modifiers & UInt32(rightOptionKey) != 0 { text += "오른쪽 ⌥ + " }
        if modifiers & UInt32(rightShiftKey) != 0 { text += "오른쪽 ⇧ + " }
        return text + Self.keyName(Int(keyCode))
    }

    private static let specialKeys: [Int: String] = [
        kVK_RightControl: "오른쪽 ⌃", kVK_RightOption: "오른쪽 ⌥", kVK_RightCommand: "오른쪽 ⌘", kVK_RightShift: "오른쪽 ⇧",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// Uses the ASCII-capable layout, so a Korean input source still shows Latin letters.
    private static func keyName(_ code: Int) -> String {
        if let name = specialKeys[code] { return name }
        let fallback = "Key \(code)"
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(code), UInt16(kUCKeyActionDisplay),
                0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys,
                characters.count, &length, &characters)
        }
        guard status == noErr, length > 0 else { return fallback }
        return String(utf16CodeUnits: characters, count: length).uppercased()
    }
}
