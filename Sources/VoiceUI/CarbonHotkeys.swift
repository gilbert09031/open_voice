import AppKit
import Carbon.HIToolbox
import VoiceCore

@MainActor
public final class CarbonHotkeys: HotkeyRegistering {
    private struct Registration {
        var id: UInt32
        var hotkey: Hotkey
        var ref: EventHotKeyRef
    }

    private static let signature: OSType = 0x564F_4943  // 'VOIC'
    private static var lastID: UInt32 = 0

    private var eventHandler: EventHandlerRef?
    private var toggle: Registration?
    private var cancel: Registration?
    private var tapMonitor: ModifierTapMonitor?
    private var toggleHandler: (@MainActor () -> Void)?
    private var cancelHandler: (@MainActor () -> Void)?

    public init() {}

    deinit {
        if let toggle { UnregisterEventHotKey(toggle.ref) }
        if let cancel { UnregisterEventHotKey(cancel.ref) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    public func registerToggle(_ hotkey: Hotkey, handler: @escaping @MainActor () -> Void) throws {
        if toggle?.hotkey == hotkey || tapMonitor?.hotkey == hotkey {
            toggleHandler = handler
            return
        }
        if hotkey.isModifierTap {
            tapMonitor = ModifierTapMonitor(hotkey: hotkey) { [weak self] in self?.toggleHandler?() }
            if let old = toggle { UnregisterEventHotKey(old.ref) }
            toggle = nil
            toggleHandler = handler
            return
        }
        guard !Self.isUsedBySystem(hotkey) else { throw HotkeyError.usedBySystem(hotkey.displayString) }
        let new = try register(hotkey)
        if let old = toggle { UnregisterEventHotKey(old.ref) }
        toggle = new
        tapMonitor = nil
        toggleHandler = handler
    }

    public func setCancelHandler(_ handler: (@MainActor () -> Void)?) {
        cancelHandler = handler
        if handler == nil {
            if let cancel { UnregisterEventHotKey(cancel.ref) }
            cancel = nil
        } else if cancel == nil {
            cancel = try? register(Hotkey(keyCode: UInt32(kVK_Escape), modifiers: 0))
        }
    }

    private func register(_ hotkey: Hotkey) throws -> Registration {
        try installEventHandler()
        Self.lastID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            hotkey.keyCode, hotkey.modifiers, EventHotKeyID(signature: Self.signature, id: Self.lastID),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            if status == OSStatus(eventHotKeyExistsErr) { throw HotkeyError.taken(hotkey.displayString) }
            throw HotkeyError.failed(status)
        }
        return Registration(id: Self.lastID, hotkey: hotkey, ref: ref)
    }

    private func installEventHandler() throws {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    Unmanaged<CarbonHotkeys>.fromOpaque(context).takeUnretainedValue().handle(id)
                }
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard status == noErr else { throw HotkeyError.failed(status) }
    }

    private func handle(_ id: EventHotKeyID) -> OSStatus {
        guard id.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
        if id.id == toggle?.id {
            toggleHandler?()
        } else if id.id == cancel?.id {
            cancelHandler?()
        } else {
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    /// Registration succeeds for combinations macOS itself owns, but they never reach the app.
    private static func isUsedBySystem(_ hotkey: Hotkey) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        let mask = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        return entries.contains { entry in
            (entry[kHISymbolicHotKeyEnabled] as? Bool) == true
                && (entry[kHISymbolicHotKeyCode] as? Int) == Int(hotkey.keyCode)
                && (entry[kHISymbolicHotKeyModifiers] as? Int).map { UInt32(truncatingIfNeeded: $0) & mask } == hotkey.modifiers & mask
        }
    }
}

/// Watches modifier keys only; ordinary typing never wakes the app.
@MainActor
private final class ModifierTapMonitor {
    let hotkey: Hotkey
    private let onTap: @MainActor () -> Void
    private var tap = ModifierTap()
    private var monitor: Any?
    private var observer: (any NSObjectProtocol)?

    init(hotkey: Hotkey, onTap: @escaping @MainActor () -> Void) {
        self.hotkey = hotkey
        self.onTap = onTap
        start()
        // A monitor added before Accessibility is granted stays silent, so add it again when that changes.
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.start() }
            }
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    }

    private func start() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        tap = ModifierTap()
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    private func handle(_ event: NSEvent) {
        let inputs = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].reduce(UInt32(0)) {
            $0 &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: $1)
        }
        let tapped = tap.flagsChanged(flags: event.modifierFlags.rawValue, time: event.timestamp, inputs: inputs)
        if tapped == hotkey { onTap() }
    }
}

private enum HotkeyError: LocalizedError {
    case taken(String)
    case usedBySystem(String)
    case failed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .taken(let name): return "\(name) 단축키는 이미 사용 중입니다. 다른 조합을 선택해 주세요."
        case .usedBySystem(let name): return "\(name) 단축키는 macOS가 사용 중입니다. 다른 조합을 선택하거나 시스템 설정 > 키보드 > 키보드 단축키에서 꺼 주세요."
        case .failed(let status): return "단축키를 등록하지 못했습니다. (오류 \(status))"
        }
    }
}
