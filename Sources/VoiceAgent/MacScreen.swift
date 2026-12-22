import AppKit
import ApplicationServices
import Carbon.HIToolbox
import VoiceCore

/// What the controller needs from the Mac. Replaced by a fake in the checks.
@MainActor
public protocol ScreenControlling: AnyObject {
    func frontmost() -> InsertTarget?
    func read(_ app: InsertTarget) async throws -> Screen
    /// Performs an action chosen on the last screen read. `insist` is set when the same click had no effect before.
    /// Throws `AgentError` with a message for the model.
    func perform(_ action: AgentAction, on screen: Screen, insist: Bool) async throws
    /// The bundle identifier the name would open, so that blocked apps can be refused first.
    func locate(app name: String) throws -> (bundleID: String?, url: URL)
    func open(_ url: URL) async throws
    /// Forgets the elements and undoes what was switched on in the apps.
    func finish()
}

/// Reads and operates apps through Accessibility. Nothing runs between calls.
@MainActor
public final class MacScreen: ScreenControlling {
    private let reader = AXReader()
    private let paste: @MainActor (String, InsertTarget) async -> InsertOutcome
    private let front: @MainActor () -> InsertTarget?

    /// - Parameter paste: pastes at the cursor of the target app; used where a field cannot be set directly.
    public init(frontmost: @escaping @MainActor () -> InsertTarget?,
                paste: @escaping @MainActor (String, InsertTarget) async -> InsertOutcome) {
        front = frontmost
        self.paste = paste
    }

    public func frontmost() -> InsertTarget? { front() }

    public func read(_ app: InsertTarget) async throws -> Screen {
        try await reader.run { try $0.read(app) }
    }

    public func finish() {
        Task { [reader] in try? await reader.run { $0.finish() } }
    }

    public func perform(_ action: AgentAction, on screen: Screen, insist: Bool) async throws {
        let app = screen.app
        switch action {
        case .click(let id):
            try await reader.run { try $0.click(id, app.pid, mouse: insist) }
        case .type(let id, let text, let append):
            guard let element = screen.elements[id], element.isText else { throw AgentError("element \(id) is not a text field") }
            if element.isSecure { throw AgentError("password fields are not allowed") }
            if try await reader.run({ try $0.setText(id, text, append: append) }) { return }
            // Web pages and Electron ignore values set from outside, so type the way a person would.
            try await reader.run { try $0.focus(id, app.pid) }
            try await Task.sleep(for: .milliseconds(80))
            try await reader.run { try $0.requireFocus(id, app.pid) }
            if append {
                Keys.press(element.isMultiline ? "cmd+down" : "cmd+right", pid: app.pid)
            } else if !element.value.isEmpty {
                Keys.press("cmd+a", pid: app.pid)
                if text.isEmpty { Keys.press("delete", pid: app.pid) }
            }
            guard !text.isEmpty else { return }
            try await Task.sleep(for: .milliseconds(60))
            if case .copiedOnly(let reason) = await paste(text, app) { throw AgentError("could not type: \(reason)") }
        case .key(let key):
            guard Keys.press(key, pid: app.pid) else { throw AgentError("unknown key \(key)") }
        case .scroll(let id, let direction):
            try await reader.run { try $0.scroll(id, app.pid, direction) }
        case .openApp, .wait, .done, .fail:
            break
        }
    }

    // MARK: Apps

    public func locate(app name: String) throws -> (bundleID: String?, url: URL) {
        let wanted = Self.normalized(name)
        var found: [(name: String, url: URL)] = NSWorkspace.shared.runningApplications.compactMap {
            guard $0.activationPolicy == .regular, let url = $0.bundleURL else { return nil }
            return ($0.localizedName ?? "", url)
        }
        found += Self.installed()
        func match(_ test: (String) -> Bool) -> URL? {
            found.first { test(Self.normalized($0.name)) || test(Self.normalized($0.url.deletingPathExtension().lastPathComponent)) }?.url
        }
        guard !wanted.isEmpty, let url = match({ $0 == wanted }) ?? match({ $0.hasPrefix(wanted) }) else {
            let names = Set(found.map(\.name)).sorted().prefix(120).joined(separator: ", ")
            throw AgentError("no app named \(name). Installed: \(names)")
        }
        return (Bundle(url: url)?.bundleIdentifier, url)
    }

    public func open(_ url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let pid: pid_t
        do {
            pid = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration).processIdentifier
        } catch {
            throw AgentError("the app could not be opened")
        }
        for _ in 0..<50 {
            if front()?.pid == pid { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentError("the app did not come to the front")
    }

    private static func normalized(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: ".app", with: "").filter { !$0.isWhitespace }.precomposedStringWithCanonicalMapping
    }

    private static func installed() -> [(name: String, url: URL)] {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser.path
        let folders = ["/Applications", "/Applications/Utilities", "\(home)/Applications", "/System/Applications",
                       "/System/Applications/Utilities", "/System/Library/CoreServices/Finder.app"]
        return folders.flatMap { path -> [URL] in
            if path.hasSuffix(".app") { return [URL(fileURLWithPath: path)] }
            let urls = (try? files.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil,
                                                       options: .skipsHiddenFiles)) ?? []
            return urls.filter { $0.pathExtension == "app" }
        }.map { (files.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: ""), $0) }
    }
}

// MARK: Keyboard

@_spi(Checks) public enum Keys {
    private static let codes: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "home": kVK_Home, "end": kVK_End,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
        "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "plus": kVK_ANSI_Equal, "minus": kVK_ANSI_Minus,
    ]
    private static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "option": .maskAlternate, "opt": .maskAlternate,
        "alt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl,
    ]

    public static func parse(_ key: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let parts = key.split(separator: "+").map(String.init)
        guard let last = parts.last, let code = codes[last] else { return nil }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            guard let flag = modifiers[part] else { return nil }
            flags.insert(flag)
        }
        return (CGKeyCode(code), flags)
    }

    /// Sent to one process, so the keys cannot land in another app, nor in this app's own Escape hotkey.
    @discardableResult
    static func press(_ key: String, pid: pid_t) -> Bool {
        guard let (code, flags) = parse(key) else { return false }
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return false }
            event.flags = flags
            event.postToPid(pid)
        }
        return true
    }
}

// MARK: Accessibility

/// All calls into other apps happen on one queue; a slow app must not stall the main thread.
private final class AXReader: @unchecked Sendable {
    private struct Handle {
        var element: AXUIElement
        var role: String
        var label: String
        var frame: CGRect
        var clip: CGRect?
        var isWeb: Bool
    }

    private struct Node {
        var role = "", subrole = "", title = "", description = "", help = "", placeholder = ""
        var value: CFTypeRef?
        var frame = CGRect.zero
        var enabled = true, selected = false, focused = false
        var children: [AXUIElement] = []
    }

    private static let timeBudget: TimeInterval = 2.5
    private static let maxVisited = 4000, maxElements = 350, maxText = 14000

    private static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
        kAXPlaceholderValueAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
        kAXSelectedAttribute, kAXFocusedAttribute, kAXChildrenAttribute,
    ]
    private static let leaves: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXCheckBox": "checkbox", "AXRadioButton": "radio",
        "AXDisclosureTriangle": "disclosure", "AXSlider": "slider", "AXIncrementor": "stepper", "AXColorWell": "colorwell",
    ]
    /// These hold an open menu among their children.
    private static let menus: [String: String] = [
        "AXPopUpButton": "popup", "AXMenuButton": "menubutton", "AXMenuBarItem": "menu", "AXMenuItem": "menuitem",
    ]
    private static let fields: [String: String] = [
        "AXTextField": "textfield", "AXTextArea": "textarea", "AXComboBox": "combobox", "AXSearchField": "textfield",
    ]
    private static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium", "ai.perplexity.comet",
        "com.openai.atlas", "com.naver.Whale", "at.studio.asidebrowser",
    ]
    /// These need no waking, but have an address bar too.
    private static let otherBrowsers: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "org.mozilla.firefox"]

    private let queue = DispatchQueue(label: "voiceinput.ax", qos: .userInitiated)
    private var handles: [Int: Handle] = [:]
    private var scrollAreas: [CGRect] = []
    private var webAreas: [CGRect] = []
    private var windowFrame: CGRect?
    /// Apps whose web contents were made readable, with the attribute that did it.
    private var awakened: [pid_t: String?] = [:]

    // One screen being built.
    private var lines: [String] = []
    private var textLength = 0
    /// The fields of a browser outside the page are the address bar and "find in page".
    private var inBrowser = false
    private var visited = 0
    private var deadline = Date.distantPast
    private var elements: [Int: ScreenElement] = [:]
    private var focused: ScreenElement?
    private var truncated = false

    func run<T: Sendable>(_ body: @escaping @Sendable (AXReader) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    func finish() {
        handles = [:]
        for case let (pid, name?) in awakened {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), name as CFString, kCFBooleanFalse)
        }
        awakened = [:]
    }

    // MARK: Reading

    func read(_ target: InsertTarget) throws -> Screen {
        guard AXIsProcessTrusted() else { throw AgentError("손쉬운 사용 권한이 필요해요") }
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        awaken(app, target)

        handles = [:]; elements = [:]; lines = []; scrollAreas = []; webAreas = []; windowFrame = nil
        textLength = 0; visited = 0; focused = nil; truncated = false
        deadline = Date(timeIntervalSinceNow: Self.timeBudget)
        inBrowser = Self.browsers.union(Self.otherBrowsers).contains(target.bundleID ?? "")

        let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
            ?? (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first
        lines.append("App: \(target.appName)")
        if let window {
            let node = describe(window)
            lines.append("Window: \(node.title.clean(120))")
            let clip = node.frame.isEmpty ? nil : node.frame
            windowFrame = clip
            for child in node.children { walk(child, clip: clip, web: false, quiet: false, depth: 0) }
        } else {
            lines.append("(no open window)")
        }
        // The menu bar goes last, so a long window cannot be cut off by it.
        if let bar = element(app, kAXMenuBarAttribute) {
            lines.append("Menu bar:")
            // The first item is the Apple menu: restart, shut down, log out.
            for item in describe(bar).children.dropFirst() { walk(item, clip: nil, web: false, quiet: false, depth: 0) }
        }
        if truncated { lines.append("(more content was left out; scroll or search to see it)") }
        return Screen(app: target, text: lines.joined(separator: "\n"), elements: elements, focused: focused)
    }

    /// Chromium builds its accessibility tree only when asked.
    private func awaken(_ app: AXUIElement, _ target: InsertTarget) {
        guard awakened[target.pid] == nil else { return }
        let names = Self.browsers.contains(target.bundleID ?? "") ? ["AXEnhancedUserInterface"] : ["AXManualAccessibility"]
        let accepted = names.first { AXUIElementSetAttributeValue(app, $0 as CFString, kCFBooleanTrue) == .success }
        awakened[target.pid] = .some(accepted)
        if accepted != nil { Thread.sleep(forTimeInterval: 0.8) }
    }

    /// `quiet` leaves out plain text that already is part of an enclosing row's name.
    private func walk(_ element: AXUIElement, clip: CGRect?, web: Bool, quiet: Bool, depth: Int) {
        guard depth < 80 else { return }
        guard visited < Self.maxVisited, handles.count < Self.maxElements, textLength < Self.maxText, Date() < deadline else {
            truncated = true
            return
        }
        visited += 1
        let node = describe(element)
        var clip = clip
        // A menu opens outside its window.
        if node.role == "AXMenu" { clip = nil }
        if let area = clip, !node.frame.isEmpty, !area.intersects(node.frame) { return }

        if let role = Self.leaves[node.role] {
            add(element, node, role, clip, web)
            return
        }
        if let role = Self.menus[node.role] {
            // Separators have neither a name nor a use.
            if node.role != "AXMenuItem" || !node.title.isEmpty { add(element, node, role, clip, web) }
            // A closed menu still lists its items; only an open one can be used.
            let open = node.children.filter { child in
                let menu = describe(child)
                return menu.role == "AXMenu" && !menu.frame.isEmpty && (node.role != "AXMenuBarItem" || node.selected)
            }
            for menu in open { walk(menu, clip: nil, web: web, quiet: false, depth: depth + 1) }
            return
        }
        if let role = Self.fields[node.role] {
            add(element, node, role, clip, web)
            return
        }

        var quiet = quiet
        var children = node.children
        switch node.role {
        case "AXStaticText":
            let text = ((node.value as? String) ?? "").isEmpty ? node.title + node.description : node.value as! String
            if !quiet, !text.isBlank { append("text \"\(text.clean(400))\"") }
            return
        case "AXHeading":
            let text = node.title.isEmpty ? node.description : node.title
            if !text.isBlank { append("heading \"\(text.clean(200))\""); quiet = true }
        case "AXRow" where !web:
            add(element, node, "row", clip, web)
            quiet = true
        case "AXTable", "AXOutline", "AXList":
            if !web, let rows = copy(element, kAXVisibleRowsAttribute) as? [AXUIElement], !rows.isEmpty { children = rows }
        case "AXScrollArea":
            if !node.frame.isEmpty {
                scrollAreas.append(node.frame)
                clip = clip.map { $0.intersection(node.frame) } ?? node.frame
            }
        case "AXWebArea":
            // The frame may be the whole page; only the part inside the window can be scrolled.
            let visible = clip.map { $0.intersection(node.frame) } ?? node.frame
            if !visible.isNull, !visible.isEmpty { webAreas.append(visible) }
        case "AXScrollBar", "AXSplitter", "AXGrowArea", "AXRuler":
            return
        case "AXGroup", "AXImage", "AXCell":
            // Web pages often use plain boxes as buttons.
            if !(node.title + node.description).isBlank, actions(element).contains(kAXPressAction) {
                add(element, node, "button", clip, web)
                quiet = true
            } else if node.role == "AXImage", !quiet, !(node.title + node.description).isBlank {
                append("image \"\((node.title + node.description).clean(120))\"")
            }
        default:
            break
        }
        let isWeb = web || node.role == "AXWebArea"
        for child in children { walk(child, clip: clip, web: isWeb, quiet: quiet, depth: depth + 1) }
    }

    private func add(_ element: AXUIElement, _ node: Node, _ role: String, _ clip: CGRect?, _ web: Bool) {
        let label = self.label(element, node)
        let isText = Self.fields[node.role] != nil
        let isSecure = node.subrole == kAXSecureTextFieldSubrole
        var value = ""
        if isSecure {
            value = ""
        } else if let text = node.value as? String {
            value = text
        } else if let number = node.value as? NSNumber, ["checkbox", "radio"].contains(role) {
            value = number.intValue == 0 ? "off" : "on"
        } else if let number = node.value as? NSNumber, role == "slider" || role == "stepper" {
            value = number.stringValue
        }

        let id = handles.count + 1
        handles[id] = Handle(element: element, role: node.role, label: label, frame: node.frame, clip: clip, isWeb: web)
        let item = ScreenElement(
            role: role, label: label, value: String(value.prefix(2000)), isText: isText, isMultiline: node.role == "AXTextArea",
            isSecure: isSecure, isSearch: isText && !isSecure && (node.subrole == kAXSearchFieldSubrole || node.role == "AXSearchField"
                || AgentPolicy.isSearch(label: label) || (inBrowser && !web && node.role != "AXTextArea")),
            isWeb: web)
        elements[id] = item
        if isText, node.focused { focused = item }

        var line = "[\(id)] \(role) \"\(label)\""
        if isSecure { line += " (password)" }
        if !value.isEmpty, value != label {
            line += " value=\"\(value.clean(600))\""
            if value.count > 600 { line += " (\(value.count) characters in total)" }
        }
        if !node.enabled { line += " (disabled)" }
        if node.selected { line += " (selected)" }
        if node.focused { line += " (focused)" }
        append(line)
    }

    private func append(_ line: String) {
        lines.append(line)
        textLength += line.count
    }

    private func label(_ element: AXUIElement, _ node: Node) -> String {
        let own = [node.title, node.description].first { !$0.isBlank }
        if let own { return own.clean(160) }
        if node.role == "AXRow" || Self.leaves[node.role] != nil {
            var parts: [String] = []
            collect(element, into: &parts, depth: 0)
            if !parts.isEmpty { return parts.joined(separator: " ").clean(200) }
        }
        if Self.fields[node.role] != nil || Self.menus[node.role] != nil {
            if let title = self.element(element, kAXTitleUIElementAttribute) {
                let text = describe(title)
                let name = (text.value as? String) ?? text.title
                if !name.isBlank { return name.clean(160) }
            }
        }
        return [node.placeholder, node.help].first { !$0.isBlank }?.clean(160) ?? ""
    }

    private func collect(_ element: AXUIElement, into parts: inout [String], depth: Int) {
        guard depth < 6, parts.count < 8, visited < Self.maxVisited else { return }
        for child in describe(element).children.prefix(12) {
            visited += 1
            let node = describe(child)
            let text = [(node.value as? String) ?? "", node.title, node.description].first { !$0.isBlank }
            if let text, ["AXStaticText", "AXImage", "AXTextField", "AXHeading"].contains(node.role) {
                parts.append(text.clean(100))
            } else {
                collect(child, into: &parts, depth: depth + 1)
            }
        }
    }

    // MARK: Acting

    /// The element, if it still is what the model and the user saw.
    private func current(_ id: Int) throws -> (Handle, Node) {
        guard let handle = handles[id] else { throw AgentError("no element \(id) on the newest screen") }
        visited = 0
        let node = describe(handle.element)
        guard node.role == handle.role, label(handle.element, node) == handle.label else {
            throw AgentError("element \(id) has changed; look at the new screen")
        }
        guard node.enabled else { throw AgentError("element \(id) is disabled") }
        return (handle, node)
    }

    func click(_ id: Int, _ pid: pid_t, mouse: Bool) throws {
        let (handle, node) = try current(id)
        if !mouse {
            if actions(handle.element).contains(kAXPressAction) {
                let status = AXUIElementPerformAction(handle.element, kAXPressAction as CFString)
                // Opening a menu or a dialog keeps the app busy past the timeout, which is not a failure.
                if status == .success || status == .cannotComplete { return }
            } else if node.role == "AXRow",
                      AXUIElementSetAttributeValue(handle.element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return
            }
        }
        try press(handle, node, pid)
    }

    /// A real click. The pointer goes back to where the user left it.
    private func press(_ handle: Handle, _ node: Node, _ pid: pid_t) throws {
        let visible = handle.clip.map { $0.intersection(node.frame) } ?? node.frame
        guard !visible.isNull, visible.width > 1, visible.height > 1 else { throw AgentError("the element is not visible; scroll to it") }
        let point = CGPoint(x: visible.midX, y: visible.midY)
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid else {
            throw AgentError("the element is covered by another window")
        }
        let origin = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .privateState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.03)
        }
        if let origin { CGWarpMouseCursorPosition(origin) }
    }

    /// Returns false when the field has to be typed into instead.
    func setText(_ id: Int, _ text: String, append: Bool) throws -> Bool {
        let (handle, node) = try current(id)
        guard !handle.isWeb else { return false }
        let old = node.value as? String ?? ""
        AXUIElementSetAttributeValue(handle.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if append, !old.isEmpty {
            var end = CFRange(location: (old as NSString).length, length: 0)
            guard let range = AXValueCreate(.cfRange, &end),
                  AXUIElementSetAttributeValue(handle.element, kAXSelectedTextRangeAttribute as CFString, range) == .success,
                  AXUIElementSetAttributeValue(handle.element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
            else { return false }
        } else {
            guard AXUIElementSetAttributeValue(handle.element, kAXValueAttribute as CFString, text as CFString) == .success else { return false }
        }
        let new = copy(handle.element, kAXValueAttribute) as? String ?? ""
        if new == (append ? old + text : text) { return true }
        // Something was written, though not exactly this (a formatter, for example): typing again would double it.
        return new != old
    }

    func focus(_ id: Int, _ pid: pid_t) throws {
        let (handle, node) = try current(id)
        AXUIElementSetAttributeValue(handle.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if !isFocused(handle.element, pid) { try press(handle, node, pid) }
    }

    /// Selecting all and pasting would otherwise replace something else.
    func requireFocus(_ id: Int, _ pid: pid_t) throws {
        guard let handle = handles[id], isFocused(handle.element, pid) else { throw AgentError("the field did not take the cursor") }
    }

    private func isFocused(_ element: AXUIElement, _ pid: pid_t) -> Bool {
        self.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute).map { CFEqual($0, element) } ?? false
    }

    func scroll(_ id: Int?, _ pid: pid_t, _ direction: ScrollDirection) throws {
        // Web pages and canvases have no scroll area of their own; the window itself always is a place to scroll.
        var area = (scrollAreas + webAreas).max { $0.width * $0.height < $1.width * $1.height } ?? windowFrame
        if let id, let handle = handles[id] {
            area = handle.clip ?? handle.frame
        }
        if let window = windowFrame { area = area?.intersection(window) }
        guard let area, !area.isNull, area.width > 1, area.height > 1 else { throw AgentError("nothing to scroll") }
        let point = CGPoint(x: area.midX, y: area.midY)
        // The wheel goes to whatever is under the pointer.
        guard Self.windowOwner(at: point) == pid else { throw AgentError("the place to scroll is covered by another window") }

        let origin = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .privateState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.03)
        let vertical = direction == .up || direction == .down
        let total = max(80, (vertical ? area.height : area.width) * 0.8) * (direction == .up || direction == .left ? 1 : -1)
        // In small steps, as from a trackpad: some apps cap or ignore one large jump.
        let steps = 8
        for _ in 0..<steps {
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                wheel1: vertical ? Int32(total) / Int32(steps) : 0, wheel2: vertical ? 0 : Int32(total) / Int32(steps), wheel3: 0)
            event?.location = point
            // Held modifier keys would turn scrolling into zooming.
            event?.flags = []
            event?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.015)
        }
        Thread.sleep(forTimeInterval: 0.05)
        if let origin { CGWarpMouseCursorPosition(origin) }
    }

    /// The app whose ordinary window is on top there. Floating overlays, which often let the pointer through, do not count.
    private static func windowOwner(at point: CGPoint) -> pid_t? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let top = list.first { window in
            guard window[kCGWindowLayer as String] as? Int == 0, (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            return frame.contains(point)
        }
        return (top?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    }

    // MARK: Attributes

    private func describe(_ element: AXUIElement) -> Node {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.names as CFArray, [], &values) == .success,
              let list = values as? [CFTypeRef], list.count == Self.names.count else { return Node() }
        // A missing attribute comes back as an AXValue holding the error.
        func string(_ index: Int) -> String { list[index] as? String ?? "" }
        func flag(_ index: Int) -> Bool? { CFGetTypeID(list[index]) == CFBooleanGetTypeID() ? (list[index] as! CFBoolean) == kCFBooleanTrue : nil }
        func value(_ index: Int, _ type: AXValueType, _ out: UnsafeMutableRawPointer) {
            guard CFGetTypeID(list[index]) == AXValueGetTypeID() else { return }
            let value = list[index] as! AXValue
            if AXValueGetType(value) == type { AXValueGetValue(value, type, out) }
        }
        var node = Node()
        node.role = string(0)
        node.subrole = string(1)
        node.title = string(2)
        node.description = string(3)
        node.help = string(4)
        node.placeholder = string(5)
        node.value = CFGetTypeID(list[6]) == AXValueGetTypeID() ? nil : list[6]
        value(7, .cgPoint, &node.frame.origin)
        value(8, .cgSize, &node.frame.size)
        node.enabled = flag(9) ?? true
        node.selected = flag(10) ?? false
        node.focused = flag(11) ?? false
        node.children = list[12] as? [AXUIElement] ?? []
        return node
    }

    private func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = copy(parent, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
    }
}

private extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
    /// One line without quotes, so an element cannot pose as another.
    func clean(_ limit: Int) -> String {
        let text = prefix(limit + 1).map { $0.isNewline ? " ⏎ " : $0 == "\"" ? "'" : String($0) }.joined()
        return text.trimmingCharacters(in: .whitespaces).shortened(limit)
    }
}
