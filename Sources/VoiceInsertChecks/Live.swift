import AppKit
import VoiceCore
@_spi(Checks) import VoiceInsert

/// A tiny app with one focused text view. Prints "ready", then on a line from stdin prints the text and quits.
func runHelper() {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        // Cmd+V reaches a text view through the Edit menu's key equivalent.
        let menu = NSMenu()
        let holder = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        holder.submenu = edit
        menu.addItem(holder)
        app.mainMenu = menu

        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "VoiceInsert check"
        let view = NSTextView(frame: window.contentLayoutRect)
        view.isRichText = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        app.activate(ignoringOtherApps: true)

        DispatchQueue.global().async {
            _ = readLine()
            DispatchQueue.main.async {
                print(Data(view.string.utf8).base64EncodedString())
                fflush(stdout)
                exit(0)
            }
        }
        // Never outlive a dead parent.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(1) }
        print("ready")
        fflush(stdout)
        app.run()
    }
}

@MainActor func runLive() async {
    guard AXIsProcessTrusted() else {
        print("SKIP live: this process is not trusted for Accessibility (not prompting)")
        return
    }
    guard let before = PasteboardSnapshot(.general) else {
        print("SKIP live: the current clipboard cannot be saved, so it will not be touched")
        return
    }
    let helper = Process()
    helper.executableURL = Bundle.main.executableURL
    helper.arguments = ["--helper"]
    let input = Pipe(), output = Pipe()
    helper.standardInput = input
    helper.standardOutput = output
    do { try helper.run() } catch { check("live: helper starts", false, "\(error)"); return }
    defer { if helper.isRunning { helper.terminate() } }
    _ = output.fileHandleForReading.availableData

    let inserter = PasteInserter()
    var target: InsertTarget?
    for _ in 0..<60 {
        try? await Task.sleep(for: .milliseconds(50))
        if let front = inserter.currentTarget(), front.pid == helper.processIdentifier { target = front; break }
        NSRunningApplication(processIdentifier: helper.processIdentifier)?.activate()
    }
    guard let target else {
        print("SKIP live: the helper window did not become frontmost; nothing was pasted")
        return
    }
    try? await Task.sleep(for: .milliseconds(200))

    let start = ContinuousClock.now
    let outcome = await inserter.insert(sample, into: target)
    print("live insert took \(ContinuousClock.now - start)")
    check("live: outcome is inserted", outcome == .inserted, "\(outcome)")

    input.fileHandleForWriting.write(Data("done\n".utf8))
    let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    helper.waitUntilExit()
    let got = Data(base64Encoded: reply.trimmingCharacters(in: .whitespacesAndNewlines)).map { String(decoding: $0, as: UTF8.self) }
    check("live: helper received Korean, emoji and newlines exactly", got == sample, got.map { "\($0.utf8.count) bytes" } ?? "no reply")

    let after = PasteboardSnapshot(.general)
    let same = after.map { after in
        after.items.count == before.items.count && zip(after.items, before.items).allSatisfy { a, b in
            Dictionary(uniqueKeysWithValues: a.map { ($0.0.rawValue, $0.1) }) == Dictionary(uniqueKeysWithValues: b.map { ($0.0.rawValue, $0.1) })
        }
    } ?? false
    check("live: original clipboard is back", same, "\(before.items.count) item(s)")
}
