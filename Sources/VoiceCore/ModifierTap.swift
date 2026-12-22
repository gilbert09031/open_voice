import Foundation

/// Recognises right-hand modifiers pressed and released on their own, one key or several together,
/// so shortcuts such as Right Control + C are left alone.
public struct ModifierTap: Sendable {
    /// Virtual key code, device-dependent flag (NX_DEVICER…KEYMASK) and Carbon mask (right…Key).
    /// Right Command has no Carbon mask, so it comes last and always is the key code of its combination.
    private static let keys: [(code: UInt32, flag: UInt, carbon: UInt32)] = [
        (62, 0x2000, 0x8000), (61, 0x40, 0x4000), (60, 0x04, 0x2000), (54, 0x10, 0),
    ]
    private static let rightKeys: UInt = 0x2054
    /// Every device-dependent Control, Option, Command and Shift flag, left and right.
    private static let allKeys: UInt = 0x207F
    public static let longest: TimeInterval = 0.8

    private var held: (keys: UInt, time: TimeInterval, inputs: UInt32)?
    private var previous: UInt = 0

    public init() {}

    public static func supports(_ hotkey: Hotkey) -> Bool {
        let flags = keys.reduce(UInt(0)) { $0 | ($1.code == hotkey.keyCode || $1.carbon & hotkey.modifiers != 0 ? $1.flag : 0) }
        return Self.hotkey(flags) == hotkey
    }

    /// The last key in the table is the key code, the others are modifiers.
    private static func hotkey(_ flags: UInt) -> Hotkey? {
        let pressed = keys.filter { flags & $0.flag != 0 }
        guard let last = pressed.last else { return nil }
        return Hotkey(keyCode: last.code, modifiers: pressed.dropLast().reduce(0) { $0 | $1.carbon })
    }

    /// Feed every flags-changed event. `inputs` is a running count of key and mouse presses.
    /// Returns the keys once all of them are released.
    public mutating func flagsChanged(flags: UInt, time: TimeInterval, inputs: UInt32) -> Hotkey? {
        let down = flags & Self.allKeys, before = previous
        previous = down
        if down & ~Self.rightKeys != 0 {
            held = nil
        } else if down & ~before != 0 {
            if before == 0 {
                held = (down, time, inputs)
            } else if let keys = held?.keys, keys == before {
                // Another key joins while the first ones are still down.
                held?.keys = down
            } else {
                held = nil
            }
        } else if down == 0 {
            defer { held = nil }
            guard let held, held.inputs == inputs, time - held.time <= Self.longest else { return nil }
            return Self.hotkey(held.keys)
        }
        return nil
    }
}
