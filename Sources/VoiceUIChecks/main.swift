import AppKit
import Carbon.HIToolbox
import Darwin
import VoiceCore
@_spi(Checks) import VoiceUI

setvbuf(stdout, nil, _IOLBF, 0)

// Child mode: another process that owns a hotkey until its stdin closes.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hold" {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(UInt32(kVK_F18), UInt32(cmdKey | controlKey | optionKey | shiftKey),
                                     EventHotKeyID(signature: 1, id: 1), GetApplicationEventTarget(),
                                     OptionBits(UInt32(CommandLine.arguments[2])!), &ref)
    print(status)
    _ = readLine()
    exit(0)
}

@MainActor func runChecks() {
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if !ok { failures += 1 }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()

func pump(_ seconds: TimeInterval) {
    let end = Date(timeIntervalSinceNow: seconds)
    repeat {
        autoreleasepool {
            if let event = app.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
        }
    } while Date() < end
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

func idle(_ label: String) {
    pump(1)
    let before = cpuSeconds()
    pump(5)
    let used = cpuSeconds() - before
    print(String(format: "MEASURE %@: footprint %.1f MB, CPU %.1f ms over 5 s", label, footprintMB(), used * 1000))
    check("idle CPU low (\(label))", used < 0.1)
}

let ownPID = ProcessInfo.processInfo.processIdentifier
var copied: [String] = []
let panel = LivePanel { copied.append($0) }

print(String(format: "MEASURE before first show: footprint %.1f MB", footprintMB()))
check("no window before first show", panel.window == nil)

// Focus
pump(1)
print("INFO own pid \(ownPID), app active before first show: \(app.isActive)")
let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
autoreleasepool {
    panel.show()
    pump(0.5)
    let frontAfter = NSWorkspace.shared.frontmostApplication?.processIdentifier
    check("frontmost app unchanged by show", frontAfter != ownPID && frontAfter == frontBefore,
          "before \(frontBefore ?? -1), after \(frontAfter ?? -1)")
    let window = panel.window!
    check("panel visible, not key, not main", window.isVisible && !window.isKeyWindow && !window.isMainWindow && !app.isActive,
          "visible \(window.isVisible), key \(window.isKeyWindow), main \(window.isMainWindow), app active \(app.isActive)")
    window.makeKey()
    check("panel cannot become key or main", !window.canBecomeKey && !window.canBecomeMain && !window.isKeyWindow)
    check("floats on all Spaces and over full screen",
          window.level == .statusBar && window.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
    let mouse = NSEvent.mouseLocation
    if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
        check("bottom centre of the mouse's screen",
              abs(window.frame.midX - screen.visibleFrame.midX) <= 1 && window.frame.minY - screen.visibleFrame.minY < 120)
    }
}
idle("panel shown")

// Hide, cancel hide, release
panel.hide(after: 0.3)
panel.show()
pump(0.6)
check("show() cancels a pending hide", panel.window?.isVisible == true)
panel.hide(after: 0)

weak var weakWindow: NSWindow?
weak var weakContent: NSView?
autoreleasepool {
    panel.show()
    panel.update(TranscriptUpdate(finalized: "확정 ", volatile: "임시"))
    pump(0.3)
    weakWindow = panel.window
    weakContent = panel.window?.contentView
    panel.hide(after: 0.2)
    check("still visible before the hide delay", panel.window != nil)
}
pump(1)
check("panel and views deallocated after hide", panel.window == nil && weakWindow == nil && weakContent == nil,
      "window \(weakWindow == nil ? "gone" : "alive"), view \(weakContent == nil ? "gone" : "alive")")
panel.update(TranscriptUpdate(finalized: "숨은 뒤"))
panel.setPhase(.polishing)
check("updates after hide create nothing", panel.window == nil)
idle("panel hidden")

// Coalescing
panel.show()
pump(0.2)
var layouts = panel.layoutCount
for i in 1...200 { panel.update(TranscriptUpdate(finalized: "", volatile: "갱신 \(i)")) }
pump(0.3)
check("200 immediate updates are coalesced", panel.layoutCount - layouts <= 2 && panel.shownText == "갱신 200",
      "\(panel.layoutCount - layouts) layouts, shows '\(panel.shownText)'")

layouts = panel.layoutCount
let pacedStart = ProcessInfo.processInfo.systemUptime
for i in 1...200 {
    panel.update(TranscriptUpdate(finalized: "빠른 ", volatile: "갱신 \(i)"))
    pump(0.005)
}
pump(0.3)
let pacedTime = ProcessInfo.processInfo.systemUptime - pacedStart
let pacedLayouts = panel.layoutCount - layouts
check("200 paced updates lay out at most 10 times a second",
      pacedLayouts <= Int(pacedTime * 10) + 2 && panel.shownText == "빠른 갱신 200",
      "\(pacedLayouts) layouts in \(String(format: "%.1f", pacedTime)) s")

layouts = panel.layoutCount
panel.update(TranscriptUpdate(finalized: "빠른 ", volatile: "갱신 200"))
pump(0.2)
check("unchanged text does not lay out", panel.layoutCount == layouts)

// Sizes
func height() -> CGFloat { panel.window!.frame.height }
let bottom = panel.window!.frame.minY
panel.show()
pump(0.15)
let oneLine = height()
panel.update(TranscriptUpdate(finalized: "첫 줄\n둘째 줄\n셋째 줄"))
pump(0.15)
let threeLines = height()
check("grows upward with content", threeLines > oneLine && panel.window!.frame.minY == bottom, "\(oneLine) -> \(threeLines)")
let long = String(repeating: "아주 긴 한국어 문장을 계속해서 받아쓰고 있습니다. ", count: 200) + "마지막 문장"
panel.update(TranscriptUpdate(finalized: long))
pump(0.15)
check("very long text stops at the limit", height() == threeLines && panel.shownText == long, "\(long.count) characters")
panel.update(TranscriptUpdate(finalized: "짧게"))
pump(0.15)
check("does not shrink while listening", height() == threeLines)
panel.update(TranscriptUpdate())
pump(0.15)
check("empty text", panel.shownText.isEmpty && height() == threeLines)

// Copy and late updates
panel.setPhase(.done(text: "최종 결과", note: nil))
panel.update(TranscriptUpdate(finalized: "늦게 도착"))
pump(0.15)
check("late update does not replace the result", panel.shownText == "최종 결과")
panel.clickCopy()
check("copy button calls onCopy", copied == ["최종 결과"])

// Screens
let screens = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("docs/screens")
try? FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
let finalPart = "오늘 오후 회의에서 React Query 캐시 설정을 다시 확인하고, "
let tail = "Pull Request 리뷰는 내일까지 마무리하기로"
let shots: [(String, TranscriptUpdate, PanelPhase)] = [
    ("listening-empty", TranscriptUpdate(), .listening),
    ("listening", TranscriptUpdate(finalized: finalPart, volatile: tail), .listening),
    ("listening-long", TranscriptUpdate(finalized: String(repeating: finalPart, count: 8), volatile: tail), .listening),
    ("polishing", TranscriptUpdate(finalized: finalPart, volatile: tail), .polishing),
    ("done", TranscriptUpdate(), .done(text: finalPart + tail + " 했습니다.", note: nil)),
    ("done-note", TranscriptUpdate(), .done(text: finalPart + tail + " 했습니다.",
                                             note: "Claude 응답이 늦어 원문을 사용했습니다. 붙여넣지 못해 클립보드에 복사했습니다.")),
    ("done-empty", TranscriptUpdate(), .done(text: "", note: nil)),
    ("failed", TranscriptUpdate(), .failed(message: "마이크 권한이 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 마이크에서 허용해 주세요.")),
]
var written = 0
for (name, update, phase) in shots {
    for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        panel.show()
        pump(0.12)
        panel.update(update)
        pump(0.12)
        panel.setPhase(phase)
        if let png = panel.snapshotPNG(appearance: NSAppearance(named: appearance)!),
           (try? png.write(to: screens.appendingPathComponent("\(name)-\(mode).png"))) != nil {
            written += 1
        }
    }
}
check("rendered every phase in light and dark", written == shots.count * 2, "\(written) files in docs/screens")
panel.hide(after: 0)

// Computer use
let agentPanel = LivePanel(isAgent: true) { _ in }
var decisions: [Bool] = []
agentPanel.onDecision = { decisions.append($0) }
let command = TranscriptUpdate(finalized: "메모 앱에서 지난주 장보기 메모만 삭제해 줘")
let agentShots: [(String, TranscriptUpdate, PanelPhase)] = [
    ("agent-listening", TranscriptUpdate(), .listening),
    ("agent-working", command, .working(step: "‘장보기 (지난주)’ 누르는 중")),
    ("agent-confirm", command, .confirm(question: "‘삭제’ 버튼을 누를까요?")),
    ("agent-confirm-long", command, .confirm(question: "Return 키를 누를까요? 내용이 전송될 수 있어요.\n" + String(repeating: "내일 오후 회의는 네 시로 옮겼습니다. ", count: 6))),
]
for (name, update, phase) in agentShots {
    for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        agentPanel.show()
        agentPanel.update(update)
        pump(0.12)
        agentPanel.setPhase(phase)
        try? agentPanel.snapshotPNG(appearance: NSAppearance(named: appearance)!)?
            .write(to: screens.appendingPathComponent("\(name)-\(mode).png"))
    }
}
agentPanel.clickDecision(false)
agentPanel.clickDecision(true)
agentPanel.setPhase(.working(step: "진행"))
agentPanel.clickDecision(true)
check("question buttons answer only while asking", decisions == [false, true], "\(decisions)")
agentPanel.hide(after: 0)

// Hotkeys
func combo(_ key: Int) -> Hotkey { Hotkey(keyCode: UInt32(key), modifiers: UInt32(cmdKey | controlKey | optionKey | shiftKey)) }
let escape = Hotkey(keyCode: UInt32(kVK_Escape), modifiers: 0)

check("display strings", Hotkey.standard.displayString == "오른쪽 ⌃" && combo(kVK_ANSI_K).displayString == "⌃⌥⇧⌘K"
      && combo(kVK_F19).displayString == "⌃⌥⇧⌘F19", "\(Hotkey.standard.displayString) \(combo(kVK_ANSI_K).displayString)")

func attempt(_ hotkeys: CarbonHotkeys, _ hotkey: Hotkey, _ handler: @escaping @MainActor () -> Void = {}) -> String? {
    do { try hotkeys.registerToggle(hotkey, handler: handler); return nil } catch { return error.localizedDescription }
}

let first = CarbonHotkeys()
let second = CarbonHotkeys()
var fired = 0
// Other apps on this Mac may own some combinations, so pick ones that are free right now.
let candidates = [kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F19, kVK_F20, kVK_F9, kVK_F10, kVK_F11].map(combo)
let free = candidates.filter { attempt(CarbonHotkeys(), $0) == nil }
let taken = candidates.filter { !free.contains($0) }.map(\.displayString)
if !taken.isEmpty { print("INFO already owned by another app: \(taken.joined(separator: " "))") }
guard free.count >= 3 else {
    print("FAIL fewer than three free test combinations")
    exit(1)
}
let a = free[0], b = free[1], c = free[2]
let registerError = attempt(first, a) { fired += 1 }
check("register", registerError == nil, registerError ?? "")
let conflict = attempt(second, a)
check("conflict throws a Korean error", conflict?.contains("이미 사용 중") == true, conflict ?? "no error")
check("same combination again replaces the handler", attempt(first, a) { fired += 100 } == nil)
check("second owner takes another", attempt(second, b) == nil)
check("failed change throws", attempt(first, b) != nil)
check("old hotkey kept after a failed change", attempt(second, a) != nil)
check("change to a free combination", attempt(first, c) { fired += 100 } == nil)
check("previous combination released", attempt(second, a) == nil)
check("change to a modifier tap releases the combination", attempt(first, .standard) == nil && attempt(second, c) == nil)
check("and back again", attempt(second, a) == nil && attempt(first, c) { fired += 100 } == nil)

func escapeIsFree() -> Bool {
    let probe = CarbonHotkeys()
    return attempt(probe, escape) == nil
}
let escapeFreeBefore = escapeIsFree()
var cancelled = 0
first.setCancelHandler { cancelled += 1 }
check("Escape registered while a handler is set", escapeFreeBefore && !escapeIsFree())
first.setCancelHandler { cancelled += 1 }
first.setCancelHandler(nil)
check("Escape released with nil", escapeIsFree())

for option in [0, Int(kEventHotKeyExclusive)] {
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--hold", "\(option)"]
    let input = Pipe(), output = Pipe()
    child.standardInput = input
    child.standardOutput = output
    do {
        try child.run()
        let reply = String(data: output.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        let error = attempt(CarbonHotkeys(), combo(kVK_F18))
        // Only an exclusive owner is guaranteed to be visible to us.
        if option == 0 {
            print("INFO other process (non-exclusive, status \(reply.trimmingCharacters(in: .newlines))): \(error == nil ? "conflict NOT detected" : "conflict detected")")
        } else {
            check("conflict with another process (exclusive owner)", error != nil, error ?? "registered anyway")
        }
        input.fileHandleForWriting.closeFile()
        child.waitUntilExit()
    } catch {
        check("start helper process", false, "\(error)")
    }
}

func post(_ hotkey: Hotkey) {
    let source = CGEventSource(stateID: .hidSystemState)
    var flags: CGEventFlags = []
    if hotkey.modifiers != 0 { flags = [.maskCommand, .maskControl, .maskAlternate, .maskShift] }
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(hotkey.keyCode), keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
    }
    pump(0.3)
}

if AXIsProcessTrusted() {
    fired = 0
    post(c)
    check("key press calls the toggle handler", fired == 100, "fired \(fired)")
    first.setCancelHandler { cancelled += 1 }
    post(escape)
    check("Escape calls the cancel handler", cancelled == 1)
    // Escape is not posted while released: it would reach the user's app.
    first.setCancelHandler(nil)
} else {
    print("UNVERIFIED key presses reaching handlers: this process is not trusted for Accessibility")
}

print("INFO default \(Hotkey.standard.displayString) registration: \(attempt(CarbonHotkeys(), .standard) ?? "ok")")

// Status menu
var trusted = false
var recent = false
var actions: [String] = []
let status = StatusMenu(
    hotkey: .standard, isTrusted: { trusted }, hasRecentResult: { recent },
    onToggle: { actions.append("toggle") }, onCopyRecent: { actions.append("copy") },
    onSettings: { actions.append("settings") }, onRequestTrust: { actions.append("trust") },
    onQuit: { actions.append("quit") })
let menu = status.menu
func item(_ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }
status.menuWillOpen(menu)
check("menu when untrusted without history",
      item("최근 결과 복사")?.isEnabled == false && item("손쉬운 사용 권한 켜기…")?.isHidden == false
          && item("받아쓰기 시작")?.badge?.stringValue == "오른쪽 ⌃" && status.button?.image != nil)
trusted = true
recent = true
status.menuWillOpen(menu)
check("menu when trusted with history",
      item("최근 결과 복사")?.isEnabled == true && item("손쉬운 사용 권한 켜기…")?.isHidden == true)
for (index, entry) in menu.items.enumerated() where !entry.isSeparatorItem { menu.performActionForItem(at: index) }
check("menu actions", actions == ["toggle", "copy", "settings", "trust", "quit"], actions.joined(separator: ","))
status.state = .listening
let listening = item("받아쓰기 끝내기") != nil
status.state = .polishing
check("menu follows the state", listening && item("받아쓰기 시작")?.isEnabled == false)

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
}

MainActor.assumeIsolated { runChecks() }
