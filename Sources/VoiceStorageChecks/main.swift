import AppKit
import Darwin
import VoiceCore
@_spi(Checks) import VoiceStorage

var failures = 0
@MainActor func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " (\(detail))")")
    if !ok { failures += 1 }
}

func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

@MainActor func spin(_ seconds: Double) {
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end {
        autoreleasepool {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }
}

@MainActor func run() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let manager = FileManager.default
    let temp = manager.temporaryDirectory.appending(path: "voice-storage-\(UUID().uuidString)", directoryHint: .isDirectory)
    let suite = "VoiceStorageChecks.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? manager.removeItem(at: temp)
    }

    // Settings
    let store = SettingsStore(defaults: defaults)
    check("settings default when empty", store.settings == AppSettings())
    var changes: [AppSettings] = []
    store.onChange = { changes.append($0) }
    store.settings = store.settings
    check("onChange silent for same value", changes.isEmpty)
    var custom = AppSettings()
    custom.hotkey = Hotkey(keyCode: 3, modifiers: 0x100)
    custom.engine = .codex
    custom.codexFallback = true
    custom.glossary = ["가나다", "SwiftUI"]
    custom.keepHistory = false
    store.settings = custom
    store.settings = custom
    check("onChange once per real change", changes == [custom])
    check("settings round trip", SettingsStore(defaults: defaults).settings == custom)

    func loaded(_ json: String) -> AppSettings {
        defaults.set(Data(json.utf8), forKey: "settings")
        return SettingsStore(defaults: defaults).settings
    }
    let partial = loaded(#"{"engine":"codex","extra":1}"#)
    var expected = AppSettings()
    expected.engine = .codex
    check("missing and unknown fields tolerated", partial == expected)
    let damaged = loaded(#"{"engine":"gemini","hotkey":{"keyCode":1},"codexFallback":"yes","glossary":["A",5,"B"],"keepHistory":false}"#)
    expected = AppSettings()
    expected.glossary = ["A", "B"]
    expected.keepHistory = false
    check("damaged fields fall back one by one", damaged == expected)
    check("non JSON value falls back", loaded("not json") == AppSettings())

    let agent = loaded(#"{"agentModel":"deepseek","agentHotkey":{"keyCode":54,"modifiers":0},"agentBlockedApps":["a.b",3]}"#)
    check("computer use settings load", agent.agentModel == .deepseek && agent.agentHotkey.keyCode == 54 && agent.agentBlockedApps == ["a.b"])
    check("unknown model falls back", loaded(#"{"agentModel":"ergo"}"#).agentModel == .claude)
    let clash = loaded(#"{"hotkey":{"keyCode":60,"modifiers":32768}}"#)
    check("the two hotkeys never load equal", clash.hotkey.keyCode == 60 && clash.agentHotkey != clash.hotkey)

    // Computer use runs
    let runFolder = temp.appending(path: "runs", directoryHint: .isDirectory)
    let runs = AgentRunStore(directory: runFolder, limit: 2)
    let sample = (1...3).map { AgentRun(model: .codex, command: "\($0)", outcome: .done, message: "", steps: $0, seconds: 1) }
    sample.forEach(runs.add)
    runs.flush()
    check("runs round trip", AgentRunStore(directory: runFolder, limit: 2).runs == [sample[2], sample[1]]
          && (try? manager.contentsOfDirectory(atPath: runFolder.path)) == ["agent-runs.json"])

    // History
    let folder = temp.appending(path: "history", directoryHint: .isDirectory)
    let file = folder.appending(path: "history.json")
    func entry(_ n: Int) -> HistoryEntry { HistoryEntry(raw: "raw \(n)", result: "result \(n)", engine: .claude) }
    let history = HistoryStore(directory: folder, limit: 3)
    check("history lazy: nothing created on init", !manager.fileExists(atPath: folder.path))
    check("history empty without file", history.entries.isEmpty)
    let all = (1...5).map(entry)
    all.forEach(history.add)
    history.flush()
    check("limit and newest first", history.entries == [all[4], all[3], all[2]])
    check("round trip after flush", HistoryStore(directory: folder, limit: 3).entries == history.entries)
    func mode(_ url: URL) -> Int {
        ((try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int) ?? -1
    }
    check("file permission 0600", mode(file) == 0o600, String(mode(file), radix: 8))
    check("no temporary files left", (try? manager.contentsOfDirectory(atPath: folder.path)) == ["history.json"])
    history.clear()
    history.flush()
    check("clear persists", HistoryStore(directory: folder).entries.isEmpty)
    let early = HistoryStore(directory: folder)
    early.add(entry(9))
    early.flush()
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    check("add before first read keeps one entry", HistoryStore(directory: folder).entries.count == 1)

    try? Data("{broken".utf8).write(to: file)
    let broken = HistoryStore(directory: folder)
    check("damaged file gives empty history", broken.entries.isEmpty)
    let aside = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("history.damaged-") }
    check("damaged file set aside intact", aside.count == 1 && (try? String(contentsOf: folder.appending(path: aside[0]), encoding: .utf8)) == "{broken")
    broken.add(entry(1))
    broken.flush()
    check("saving works after damage", HistoryStore(directory: folder).entries.count == 1)

    // Glossary and hotkey rules
    check("glossary trims", Glossary.adding("  Swift \n", to: []) == ["Swift"])
    check("glossary refuses empty", Glossary.adding("   ", to: []) == nil)
    check("glossary refuses duplicate", Glossary.adding(" swift", to: ["Swift"]) == nil)
    func renamed(_ term: String, in list: [GlossaryTerm]) -> [GlossaryTerm]? { Glossary.replacing(at: 0, with: term, heard: [], shown: [], in: list) }
    check("glossary edit may change own case", renamed("SWIFT", in: ["Swift", "Go"]) == ["SWIFT", "Go"])
    check("glossary edit refuses duplicate and empty", renamed("go", in: ["Swift", "Go"]) == nil && renamed(" ", in: ["Swift"]) == nil)
    check("modifier masks", HotkeyInput.carbonModifiers(.command) == 0x100 && HotkeyInput.carbonModifiers(.shift) == 0x200
          && HotkeyInput.carbonModifiers(.option) == 0x800 && HotkeyInput.carbonModifiers(.control) == 0x1000
          && HotkeyInput.carbonModifiers([.command, .shift, .option, .control, .capsLock, .function]) == 0x1B00)
    check("option+shift+space", HotkeyInput.hotkey(keyCode: 49, flags: [.option, .shift]) == Hotkey(keyCode: 49, modifiers: 0xA00))
    check("right control is standard", Hotkey.standard.isModifierTap && Hotkey.standard.keyCode == 62)
    func tapped(_ events: [(UInt32, UInt, TimeInterval, UInt32)]) -> [UInt32] {
        var tap = ModifierTap()
        return events.compactMap { tap.flagsChanged(flags: $0.1, time: $0.2, inputs: $0.3) }.map { $0.modifiers == 0 ? $0.keyCode : $0.keyCode + 1000 }
    }
    check("right control tap", tapped([(62, 0x42100, 0, 5), (62, 0x100, 0.1, 5)]) == [62])
    check("two taps", tapped([(62, 0x2000, 0, 5), (62, 0, 0.1, 5), (62, 0x2000, 0.3, 5), (62, 0, 0.4, 5)]) == [62, 62])
    check("left control ignored", tapped([(59, 0x1, 0, 5), (59, 0, 0.1, 5)]).isEmpty)
    check("used as a combination", tapped([(62, 0x2000, 0, 5), (62, 0, 0.1, 6)]).isEmpty)
    check("held too long", tapped([(62, 0x2000, 0, 5), (62, 0, 1, 5)]).isEmpty)
    check("two right keys are one combination, in any order",
          tapped([(62, 0x2000, 0, 5), (60, 0x2004, 0.1, 5), (60, 0x2000, 0.2, 5), (62, 0, 0.3, 5)]) == [1060]
          && tapped([(60, 0x4, 0, 5), (62, 0x2004, 0.1, 5), (60, 0x2000, 0.2, 5), (62, 0, 0.3, 5)]) == [1060])
    check("combination is the computer use standard", Hotkey.agentStandard.isModifierTap && Hotkey.agentStandard.modifiers == 0x8000
          && !Hotkey(keyCode: 62, modifiers: 0x2000).isModifierTap && !Hotkey(keyCode: 49, modifiers: 0x1000).isModifierTap)
    check("combination used with a key, or pressed again halfway",
          tapped([(62, 0x2000, 0, 5), (60, 0x2004, 0.1, 5), (60, 0x2000, 0.2, 6), (62, 0, 0.3, 6)]).isEmpty
          && tapped([(62, 0x2000, 0, 5), (60, 0x2004, 0.1, 5), (60, 0x2000, 0.2, 5), (60, 0x2004, 0.3, 5), (60, 0, 0.4, 5)]).isEmpty)
    check("with another modifier", tapped([(56, 0x2, 0, 5), (62, 0x2002, 0.1, 5), (62, 0x2, 0.2, 5), (56, 0, 0.3, 5)]).isEmpty)
    check("shift alone or none refused", HotkeyInput.hotkey(keyCode: 0, flags: .shift) == nil && HotkeyInput.hotkey(keyCode: 0, flags: []) == nil)

    // Window
    let ui = SettingsStore(defaults: defaults)
    var initial = AppSettings()
    initial.codexFallback = true
    ui.settings = initial
    let uiHistory = HistoryStore(directory: temp.appending(path: "ui"))
    uiHistory.add(HistoryEntry(date: Date(timeIntervalSince1970: 1_797_900_000), raw: "어 그 리액트 쿼리 캐시가 안 지워지는 것 같은데 확인 좀 해줘", result: "React Query 캐시가 안 지워지는 것 같은데 확인해 줘.", engine: .claude))
    uiHistory.add(HistoryEntry(date: Date(timeIntervalSince1970: 1_797_903_600), raw: "내일 회의 세 시로 옮기자", result: "내일 회의 세 시로 옮기자", engine: .raw))

    var trusted = false
    var refusal: String? = "다른 앱이 이미 사용하는 단축키입니다."
    var applied: [Hotkey] = []
    let controller = SettingsWindowController(
        settings: ui, history: uiHistory,
        applyHotkey: { applied.append($0); return refusal },
        formatHotkey: { $0 == .standard ? "오른쪽 ⌃" : "key \($0.keyCode) mod \($0.modifiers)" },
        isAccessibilityTrusted: { trusted },
        requestAccessibility: {})

    spin(0.3)
    let before = footprint()
    weak var weakWindow: NSWindow?
    weak var weakView: NSView?
    var during = 0.0

    let screens = URL(filePath: manager.currentDirectoryPath).appending(path: "docs/screens", directoryHint: .isDirectory)
    try? manager.createDirectory(at: screens, withIntermediateDirectories: true)

    @MainActor func render(_ name: String) {
        guard let window = controller.openWindow, let view = window.contentView else { return check("render \(name)", false) }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            spin(0.4)
            view.layoutSubtreeIfNeeded()
            var png: Data?
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                // The view itself has no background; paint the window color under it.
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    NSRect(origin: .zero, size: view.bounds.size).fill()
                }
                NSGraphicsContext.restoreGraphicsState()
                view.cacheDisplay(in: view.bounds, to: bitmap)
                png = bitmap.representation(using: .png, properties: [:])
            }
            let url = screens.appending(path: "settings-\(name)-\(suffix).png")
            check("render \(name) \(suffix)", png != nil && (try? png!.write(to: url)) != nil)
        }
    }

    // One plain open and close first, so the numbers are not inflated by the renders.
    autoreleasepool {
        controller.openOffscreen()
        spin(1)
        during = footprint()
        controller.close()
    }
    spin(1)
    let after = footprint()

    autoreleasepool {
        controller.openOffscreen()
        spin(0.5)
        weakWindow = controller.openWindow
        weakView = controller.openWindow?.contentView
        check("window and hosting view exist", weakWindow != nil && weakView != nil)

        for section in SettingsSection.allCases {
            controller.select(section)
            render(section.rawValue)
        }

        controller.select(.agent)
        controller.beginRecordingAgent()
        controller.recordKey(49, [.command, .shift])
        check("computer use hotkey is saved separately", ui.settings.agentHotkey == Hotkey(keyCode: 49, modifiers: 0x300)
              && ui.settings.hotkey == .standard && applied.isEmpty)
        controller.select(.general)
        controller.beginRecording()
        controller.recordKey(49, [.command, .shift])
        check("same hotkey for both is refused", controller.hotkeyError != nil && ui.settings.hotkey == .standard && applied.isEmpty)
        controller.beginRecording()
        check("recording state visible to app", controller.isRecordingHotkey)
        render("general-recording")
        controller.recordKey(0, .shift)
        check("shift only keeps recording with message", controller.isRecordingHotkey && controller.hotkeyError != nil && applied.isEmpty)
        controller.recordKey(0, .command)
        check("refused hotkey keeps the old one", !controller.isRecordingHotkey && controller.hotkeyError == refusal && ui.settings.hotkey == .standard)
        render("general-refused")
        refusal = nil
        trusted = true
        controller.beginRecording()
        controller.recordKey(53, [])
        check("escape cancels recording", !controller.isRecordingHotkey && controller.hotkeyError == nil && applied.count == 1)
        controller.beginRecording()
        controller.recordKey(2, [.command, .option])
        check("accepted hotkey is stored as Carbon mask", ui.settings.hotkey == Hotkey(keyCode: 2, modifiers: 0x900))
        render("general-trusted")

        controller.select(.history)
        controller.setKeepHistory(false)
        check("keep-history off asks about old entries", !ui.settings.keepHistory && controller.isAskingToDeleteHistory && uiHistory.entries.count == 2,
              "keeps \(ui.settings.keepHistory), asks \(controller.isAskingToDeleteHistory), \(uiHistory.entries.count) entries")

        controller.beginRecording()
        controller.close()
    }
    spin(1)
    check("window deallocated after close", weakWindow == nil && controller.openWindow == nil)
    check("hosting view deallocated after close", weakView == nil)
    check("recorder stopped by close", !controller.isRecordingHotkey)

    // Reopen and close once more.
    autoreleasepool {
        controller.openOffscreen()
        spin(0.3)
        weakWindow = controller.openWindow
        weakView = controller.openWindow?.contentView
        controller.openWindow?.performClose(nil)
    }
    spin(1)
    check("reopened window deallocated after user close", weakWindow == nil && weakView == nil)
    uiHistory.flush()

    print(String(format: "footprint MB: before open %.1f, open %.1f, after close %.1f, after all renders %.1f", before, during, after, footprint()))
}

MainActor.assumeIsolated {
    run()
    vocabularyChecks()
    commandChecks()
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
