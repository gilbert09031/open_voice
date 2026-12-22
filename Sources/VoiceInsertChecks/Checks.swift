import AppKit
import Carbon
import VoiceCore
@_spi(Checks) import VoiceInsert

@MainActor var failures = 0

@MainActor func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " (\(detail))")")
    if !ok { failures += 1 }
}

/// Stands in for the system: a private pasteboard, and "paste" reads it when V goes down.
@MainActor final class Fake {
    let board = NSPasteboard.withUniqueName()
    let app = InsertTarget(pid: 4242, bundleID: "test.app", appName: "Test")
    var front: InsertTarget?
    var trusted = true
    var secureInput = false
    var secureField = false
    var heldPolls = 0
    var events: [(code: Int64, down: Bool, flags: CGEventFlags)] = []
    var pasted: [String] = []
    var pastedTypes: [NSPasteboard.PasteboardType] = []
    var onPaste: (() -> Void)?
    var limits = SnapshotLimits()

    init() { front = app }

    func inserter() -> PasteInserter {
        var env = InsertEnvironment()
        env.pasteboard = board
        env.limits = limits
        env.restoreDelay = .milliseconds(100)
        env.isTrusted = { self.trusted }
        env.frontmost = { self.front }
        env.isSecureInput = { self.secureInput }
        env.isSecureField = { _ in self.secureField }
        env.modifiersHeld = {
            if self.heldPolls > 0 { self.heldPolls -= 1; return true }
            return false
        }
        env.pasteKeyCode = { 47 }
        env.post = { event in
            MainActor.assumeIsolated {
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                let down = event.type == .keyDown || (code == Int64(kVK_Command) && event.flags.contains(.maskCommand))
                self.events.append((code, down, event.flags))
                if code == 47, event.type == .keyDown {
                    self.pasted.append(self.board.string(forType: .string) ?? "")
                    self.pastedTypes = self.board.types ?? []
                    self.onPaste?()
                }
            }
        }
        return PasteInserter(environment: env)
    }

    func write(_ items: [[(String, Data)]]) {
        board.clearContents()
        board.writeObjects(items.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations { item.setData(data, forType: .init(type)) }
            return item
        })
    }

    /// Item and type order plus bytes, leaving out types the system derives on its own.
    func contents() -> [[String: Data]] {
        (board.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                type.rawValue.contains("utf16-external") ? nil : item.data(forType: type).map { (type.rawValue, $0) }
            })
        }
    }

    deinit { board.releaseGlobally() }
}

final class Provider: NSObject, NSPasteboardItemDataProvider {
    var delay: TimeInterval = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        Thread.sleep(forTimeInterval: delay)
        item.setData(Data("lazy".utf8), forType: type)
    }
}

let sample = "안녕하세요 👋🏽\n둘째 줄 React Query\n"
let original: [[(String, Data)]] = [
    [("public.utf8-plain-text", Data("원래 내용".utf8)), ("public.html", Data("<b>x</b>".utf8)), ("test.custom", Data([0, 1, 2, 255]))],
    [("public.png", Data((0..<5000).map { UInt8($0 % 251) }))],
]

@MainActor func runChecks() async {
    do {
        let f = Fake(); f.write(original)
        let before = f.contents()
        f.heldPolls = 3
        let outcome = await f.inserter().insert(sample, into: f.app)
        check("insert reports inserted", outcome == .inserted)
        check("pasted text is exact", f.pasted == [sample])
        check("temporary text is marked transient and concealed",
              f.pastedTypes.contains(.transient) && f.pastedTypes.contains(.concealed))
        check("multi-item, multi-type clipboard restored", f.contents() == before)
        check("waited for modifiers", f.heldPolls == 0)
        check("events are Cmd down, V down, V up, Cmd up",
              f.events.map(\.code) == [55, 47, 47, 55] && f.events.map(\.down) == [true, true, false, false])
        let others: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
        check("flags are Command only", f.events.dropLast().allSatisfy { $0.flags.contains(.maskCommand) && $0.flags.isDisjoint(with: others) })
        check("no Return sent", !f.events.contains { $0.code == Int64(kVK_Return) || $0.code == Int64(kVK_ANSI_KeypadEnter) })
    }
    do {
        let f = Fake(); f.write(original)
        f.heldPolls = .max
        let start = ContinuousClock.now
        _ = await f.inserter().insert("a", into: f.app)
        let took = ContinuousClock.now - start
        check("modifier wait is bounded", took < .milliseconds(1200) && f.pasted == ["a"], "\(took)")
    }
    do {
        let f = Fake(); f.board.clearContents()
        _ = await f.inserter().insert("a", into: f.app)
        check("empty clipboard stays empty", (f.board.types ?? []).isEmpty)
    }
    do {
        let f = Fake(); f.write(original)
        f.onPaste = { f.board.clearContents(); f.board.setString("someone else", forType: .string) }
        _ = await f.inserter().insert("a", into: f.app)
        check("external change is not overwritten", f.board.string(forType: .string) == "someone else")
    }
    do {
        let f = Fake(); f.write(original)
        let before = f.contents()
        let inserter = f.inserter()
        async let a = inserter.insert("첫째", into: f.app)
        async let b = inserter.insert("둘째", into: f.app)
        let outcomes = await [a, b]
        check("overlapping inserts both paste their own text",
              outcomes == [.inserted, .inserted] && f.pasted.sorted() == ["둘째", "첫째"].sorted(), "\(f.pasted)")
        check("overlapping inserts restore the original", f.contents() == before)
    }
    do {
        let f = Fake(); f.write(original)
        let inserter = f.inserter()
        f.onPaste = { Task { @MainActor in inserter.copy("복사본") } }
        _ = await inserter.insert("a", into: f.app)
        check("copy() during an insert wins", f.board.string(forType: .string) == "복사본")
    }
    do {
        let f = Fake(); f.write(original)
        let before = f.contents()
        let inserter = f.inserter()
        let task = Task { @MainActor in await inserter.insert("a", into: f.app) }
        f.onPaste = { task.cancel() }
        _ = await task.value
        check("cancelling the caller still delays and restores", f.contents() == before)
    }

    // Large and lazy content.
    do {
        let f = Fake()
        f.write([[("public.utf8-plain-text", Data("t".utf8)), ("public.png", Data(count: 11_000_000))]])
        check("over 10 MB is not snapshotted", PasteboardSnapshot(f.board) == nil)
        let outcome = await f.inserter().insert("큰 것", into: f.app)
        check("large clipboard: pasted, text left unmarked, not restored",
              outcome == .inserted && f.pasted == ["큰 것"] && f.board.string(forType: .string) == "큰 것"
                  && !(f.board.types ?? []).contains(.transient))
    }
    do {
        let f = Fake()
        let provider = Provider()
        let item = NSPasteboardItem()
        item.setString("eager", forType: .string)
        item.setDataProvider(provider, forTypes: [.pdf])
        f.board.clearContents(); f.board.writeObjects([item])
        _ = await f.inserter().insert("a", into: f.app)
        check("fast lazy data is materialized and restored",
              f.board.string(forType: .string) == "eager" && f.board.data(forType: .pdf) == Data("lazy".utf8))
        provider.delay = 0.4
        let slow = NSPasteboardItem()
        slow.setDataProvider(provider, forTypes: [.pdf])
        f.board.clearContents(); f.board.writeObjects([slow])
        check("slow lazy data is not kept", PasteboardSnapshot(f.board) == nil)
        withExtendedLifetime(provider) {}
    }

    // copiedOnly reasons.
    let cases: [(String, (Fake) -> InsertTarget?)] = [
        ("not trusted", { $0.trusted = false; return $0.app }),
        ("app changed", { $0.front = InsertTarget(pid: 1, bundleID: nil, appName: "Other"); return $0.app }),
        ("no frontmost app", { $0.front = nil; return $0.app }),
        ("no target", { _ in nil }),
        ("secure input", { $0.secureInput = true; return $0.app }),
        ("secure field", { $0.secureField = true; return $0.app }),
    ]
    for (name, setUp) in cases {
        let f = Fake(); f.write(original)
        let target = setUp(f)
        let outcome = await f.inserter().insert("비밀 \(name)", into: target)
        var reason = ""
        if case .copiedOnly(let r) = outcome { reason = r }
        check("copiedOnly: \(name)",
              !reason.isEmpty && f.events.isEmpty && f.board.string(forType: .string) == "비밀 \(name)"
                  && !(f.board.types ?? []).contains(.transient), reason)
    }
    do {
        let f = Fake()
        let inserter = f.inserter()
        check("currentTarget returns the frontmost app", inserter.currentTarget() == f.app)
        f.front = InsertTarget(pid: getpid(), bundleID: nil, appName: "me")
        check("currentTarget excludes our own process", inserter.currentTarget() == nil)
        inserter.copy("x")
        check("copy() writes plain text without markers",
              f.board.string(forType: .string) == "x" && !(f.board.types ?? []).contains { $0 == .transient || $0 == .concealed })
    }

    // Key resolution against the layouts shipped with macOS.
    for (id, expected) in [("US", 9), ("Dvorak", 47), ("DVORAK-QWERTYCMD", 9), ("French", 9), ("Colemak", 9)] {
        let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(id)"] as CFDictionary
        let source = (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
        let code = source.map { Int(KeyLayout.pasteKeyCode(of: $0)) }
        check("paste key on \(id) is \(expected)", code == expected, "got \(code.map(String.init) ?? "no layout")")
    }
    let current = Int(KeyLayout.currentPasteKeyCode())
    check("current ASCII-capable layout resolves", current < 128, "code \(current)")
}
