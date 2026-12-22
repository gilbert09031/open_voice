import AppKit
import VoiceCore
@_spi(Checks) import VoiceStorage

/// Answers only when told to, so the settings can change while a request is running.
@MainActor private final class FakeReader: TermReading {
    private(set) var asked: [[String]] = []
    private var waiting: [CheckedContinuation<[String: [String]], Never>] = []

    nonisolated func readings(for terms: [String]) async -> [String: [String]] { await wait(terms) }

    private func wait(_ terms: [String]) async -> [String: [String]] {
        asked.append(terms)
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answer(_ readings: [String: [String]]) {
        guard !waiting.isEmpty else { return check("a request is waiting", false) }
        waiting.removeFirst().resume(returning: readings)
        spin(0.1)
    }
}

@MainActor func vocabularyChecks() {
    ruleChecks()
    correctionChecks()
    lookupChecks()
}

@MainActor private func ruleChecks() {
    check("spellings are split at commas", Glossary.spellings(" 도커, 도 커 ,,\n닥커 ") == ["도커", "도 커", "닥커"])
    check("new term keeps distinct spellings", Glossary.adding("Docker", heard: ["도커", "도 커", "docker", " "], to: [])
          == [GlossaryTerm("Docker", heard: ["도커"])])

    let list = [GlossaryTerm("Docker", heard: ["도커", "닥커"], uses: 7), GlossaryTerm("Go", heard: ["고"])]
    let edited = Glossary.replacing(at: 0, with: "Docker", heard: ["도커", "토커"], shown: ["도커"], in: list)
    check("edit keeps uses and spellings that arrived meanwhile", edited?[0] == GlossaryTerm("Docker", heard: ["도커", "토커", "닥커"], uses: 7), "\(edited ?? [])")
    check("edit removes what the user deleted", Glossary.replacing(at: 0, with: "Docker", heard: [], shown: ["도커", "닥커"], in: list)?[0].heard == [])

    let merged = Glossary.merging(["Docker": ["닥 커", "토커", "고", "GO"], "Gone": ["곤"]], into: list)
    check("merge adds only new, unclaimed spellings", merged == [GlossaryTerm("Docker", heard: ["도커", "닥커", "토커"], uses: 7), list[1]], "\(merged)")
}

@MainActor private func correctionChecks() {
    let list = [GlossaryTerm("React Query", heard: ["리액트 쿼리"], uses: 3), GlossaryTerm("Redux", heard: ["리덕스"])]
    func corrected(_ wrong: String, _ right: String) -> [GlossaryTerm]? {
        try? Glossary.correcting(wrong, to: right, in: list).get().list
    }
    check("correction joins the existing term, ignoring case", corrected(" 리에트 쿼리 ", "react query")
          == [GlossaryTerm("React Query", heard: ["리액트 쿼리", "리에트 쿼리"], uses: 3), list[1]])
    check("correction creates a term", corrected("수파베이스", " Supabase ") == list + [GlossaryTerm("Supabase", heard: ["수파베이스"])])
    check("a spelling moves from the other term", corrected("리액트쿼리", "Redux")
          == [GlossaryTerm("React Query", uses: 3), GlossaryTerm("Redux", heard: ["리덕스", "리액트쿼리"])])
    check("only the case differs", corrected("redux", "REDUX") == [list[0], GlossaryTerm("REDUX", heard: ["리덕스"])])
    check("another term is not a mistake", corrected("redux", "React Query") == nil)
    check("correction refuses empty, equal and known", corrected(" ", "A") == nil && corrected("가", " ") == nil
          && corrected("가", "가") == nil && corrected("리 덕스", "Redux") == nil)
}

@MainActor private func lookupChecks() {
    let suite = "VoiceStorageChecks.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    func term(_ name: String) -> GlossaryTerm? { store.settings.glossary.first { $0.text == name } }

    store.settings.glossary = [GlossaryTerm("Docker", heard: ["도커"]), "Supabase", "Vercel", "Gone", GlossaryTerm("Popular", uses: 5)]
    var reader = FakeReader()
    var lookup = TermLookup(store: store, reader: reader)
    lookup.tabOpened()
    lookup.tabOpened()
    spin(0.1)
    check("opening the tab asks once, for unread terms", reader.asked == [["Popular", "Supabase", "Vercel", "Gone"]], "\(reader.asked)")
    check("asked terms are pending", lookup.pending == ["Popular", "Supabase", "Vercel", "Gone"] && lookup.failed.isEmpty)

    // Meanwhile the user types, deletes, adds and changes something else.
    store.settings.glossary[1].heard = ["내가 적은 것"]
    store.settings.glossary.removeAll { $0.text == "Gone" }
    store.settings.glossary.append("Added")
    store.settings.keepHistory = false
    lookup.ask(["Added", "Vercel"])
    spin(0.1)
    check("one request at a time", reader.asked.count == 1 && lookup.pending.contains("Added"))
    reader.answer(["Supabase": ["수파베이스"], "Popular": ["파퓰러", "도커"], "Gone": ["곤"]])
    check("answer is merged into the current settings", term("Supabase")?.heard == ["내가 적은 것", "수파베이스"]
          && term("Popular") == GlossaryTerm("Popular", heard: ["파퓰러"], uses: 5) && term("Gone") == nil && !store.settings.keepHistory)
    check("missing answer is a failure", lookup.failed == ["Vercel"], "\(lookup.failed)")
    check("the added term is asked next", reader.asked.last == ["Added"] && lookup.pending == ["Added"], "\(reader.asked)")
    reader.answer([:])
    check("no answer changes nothing", term("Added")?.heard == [] && lookup.failed == ["Vercel", "Added"] && lookup.pending.isEmpty)
    lookup.retry()
    spin(0.1)
    check("retry asks for the failed ones", reader.asked.last == ["Vercel", "Added"] && lookup.failed.isEmpty)
    reader.answer(["Vercel": ["버셀"], "Added": ["애디드"]])
    check("retry stores the answer", term("Vercel")?.heard == ["버셀"] && lookup.failed.isEmpty && reader.asked.count == 3)
    lookup.retry()
    spin(0.1)
    check("nothing failed, nothing asked", reader.asked.count == 3)

    // Closing the window drops the lookup while its request is running.
    store.settings.glossary.append("Late")
    weak var dropped: TermLookup?
    autoreleasepool {
        reader = FakeReader()
        lookup = TermLookup(store: store, reader: reader)
        lookup.tabOpened()
        spin(0.1)
        dropped = lookup
        lookup = TermLookup(store: store, reader: nil)
    }
    check("a running request does not keep the lookup alive", dropped == nil)
    reader.answer(["Late": ["레이트"]])
    check("its answer is still stored", term("Late")?.heard == ["레이트"])
    lookup.tabOpened()
    lookup.ask(["Late"])
    check("without a reader nothing is pending", lookup.pending.isEmpty)

    // Through the real window.
    store.settings.glossary = ["Window"]
    reader = FakeReader()
    let folder = FileManager.default.temporaryDirectory.appending(path: "voice-storage-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = SettingsWindowController(settings: store, history: HistoryStore(directory: folder), termReader: reader,
                                              applyHotkey: { _ in nil }, formatHotkey: { _ in "" },
                                              isAccessibilityTrusted: { true }, requestAccessibility: {})
    controller.openOffscreen()
    spin(0.3)
    check("other tabs ask nothing", reader.asked.isEmpty)
    for section in [SettingsSection.glossary, .general, .glossary] {
        controller.select(section)
        spin(0.3)
    }
    check("the glossary tab asks once per window", reader.asked == [["Window"]], "\(reader.asked)")
    controller.close()
    reader.answer(["Window": ["윈도우"]])
    check("answer after closing is stored", term("Window")?.heard == ["윈도우"])
}
