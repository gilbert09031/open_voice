import Carbon
import CoreGraphics

/// Finds the key that types "v" for shortcuts, whatever input source is active.
@_spi(Checks) public enum KeyLayout {
    public static let fallback = CGKeyCode(kVK_ANSI_V)

    /// Main thread only (Text Input Source Services).
    public static func currentPasteKeyCode() -> CGKeyCode {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return fallback }
        return pasteKeyCode(of: source)
    }

    public static func pasteKeyCode(of source: TISInputSource) -> CGKeyCode {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
        let layout = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        // With Command first: layouts such as "Dvorak - QWERTY ⌘" remap only shortcuts.
        return keyCode(for: "v", in: layout, modifiers: UInt32(cmdKey >> 8))
            ?? keyCode(for: "v", in: layout, modifiers: 0)
            ?? fallback
    }

    private static func keyCode(for character: Character, in layout: Data, modifiers: UInt32) -> CGKeyCode? {
        layout.withUnsafeBytes { raw -> CGKeyCode? in
            guard let header = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for code in 0..<UInt16(128) {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(header, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, chars.count, &length, &chars)
                if status == noErr, length == 1, String(utf16CodeUnits: chars, count: 1) == String(character) {
                    return CGKeyCode(code)
                }
            }
            return nil
        }
    }
}
