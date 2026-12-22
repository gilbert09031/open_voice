import Foundation
import ObjectiveC
import Observation
import VoiceCore

/// Asks for the readings of terms that have none, one request at a time. Lives as long as the settings window;
/// a request still running when the window closes is stored all the same.
@_spi(Checks) @MainActor @Observable public final class TermLookup {
    public private(set) var pending: Set<String> = []
    public private(set) var failed: Set<String> = []
    @ObservationIgnored private var waiting: [String] = []
    @ObservationIgnored private var running = false
    @ObservationIgnored private var opened = false
    @ObservationIgnored private let store: any SettingsStoring
    @ObservationIgnored private let reader: (any TermReading)?

    public init(store: any SettingsStoring, reader: (any TermReading)?) {
        self.store = store
        self.reader = reader
    }

    /// All terms without readings, once; later calls do nothing.
    public func tabOpened() {
        guard !opened else { return }
        opened = true
        ask(unread().sorted { $0.uses > $1.uses }.map(\.text))
    }

    public func retry() {
        ask(unread().map(\.text).filter(failed.contains))
    }

    public func ask(_ terms: [String]) {
        guard let reader else { return }
        let new = terms.filter { !pending.contains($0) }
        guard !new.isEmpty else { return }
        pending.formUnion(new)
        failed.subtract(new)
        waiting += new
        guard !running else { return }
        running = true
        let store = store
        Task { [weak self] in
            while let batch = self?.nextBatch() {
                let found = await reader.readings(for: batch)
                // The settings may have changed while waiting, so only the current ones are extended.
                var settings = store.settings
                settings.glossary = Glossary.merging(found, into: settings.glossary)
                store.settings = settings
                self?.finish(batch)
            }
        }
    }

    private func unread() -> [GlossaryTerm] { store.settings.glossary.filter(\.heard.isEmpty) }

    private func nextBatch() -> [String]? {
        // Some may have been deleted or filled in by hand meanwhile.
        let wanted = Set(unread().map(\.text))
        let batch = waiting.filter(wanted.contains)
        pending = Set(batch)
        waiting = []
        running = !batch.isEmpty
        return batch.isEmpty ? nil : batch
    }

    private func finish(_ batch: [String]) {
        pending.subtract(batch)
        failed.formUnion(Set(batch).intersection(unread().map(\.text)))
    }
}

extension SettingsModel {
    private static var lookupKey: UInt8 = 0

    /// Attached here because an extension cannot add a stored property.
    var lookup: TermLookup {
        if let existing = objc_getAssociatedObject(self, &Self.lookupKey) as? TermLookup { return existing }
        let created = TermLookup(store: store, reader: termReader)
        objc_setAssociatedObject(self, &Self.lookupKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    var failedLookups: Int {
        settings.glossary.count { $0.heard.isEmpty && lookup.failed.contains($0.text) }
    }

    func addTerm(_ term: String, heard: String) -> Bool {
        guard let list = Glossary.adding(term, heard: Glossary.spellings(heard), to: store.settings.glossary) else { return false }
        change { $0.glossary = list }
        askIfUnread(list.last)
        return true
    }

    /// - Parameter shown: `old`'s spellings when editing began.
    func editTerm(_ old: String, to term: String, heard: String, shown: [String]) -> Bool {
        let list = store.settings.glossary
        guard let index = list.firstIndex(where: { $0.text == old }),
              let result = Glossary.replacing(at: index, with: term, heard: Glossary.spellings(heard), shown: shown, in: list)
        else { return false }
        change { $0.glossary = result }
        // Emptied spellings stay empty; only another name is a new question.
        if result[index].text != old { askIfUnread(result[index]) }
        return true
    }

    func removeTerm(_ term: String) {
        change { $0.glossary.removeAll { $0.text == term } }
    }

    func correct(_ wrong: String, to right: String) -> Result<String, Glossary.Refusal> {
        Glossary.correcting(wrong, to: right, in: store.settings.glossary).map { correction in
            change { $0.glossary = correction.list }
            if let index = Glossary.index(of: right, in: correction.list) { askIfUnread(correction.list[index]) }
            return correction.note
        }
    }

    private func askIfUnread(_ term: GlossaryTerm?) {
        if let term, term.heard.isEmpty { lookup.ask([term.text]) }
    }
}
