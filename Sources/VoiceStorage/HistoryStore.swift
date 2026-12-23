import AppKit
import VoiceCore

@MainActor
public final class HistoryStore: ListStore<HistoryEntry>, HistoryStoring {
    public init(directory: URL? = nil, limit: Int = 50) {
        super.init(name: "history", changed: .voiceHistoryChanged, directory: directory, limit: limit)
    }
}

@MainActor
public final class AgentRunStore: ListStore<AgentRun>, AgentRunStoring {
    public init(directory: URL? = nil, limit: Int = 50) {
        super.init(name: "agent-runs", changed: .voiceAgentRunsChanged, directory: directory, limit: limit)
    }
    public var runs: [AgentRun] { entries }
}

/// A short list kept in one JSON file.
@MainActor
public class ListStore<Element: Codable & Sendable> {
    private let name: String
    private let changed: Notification.Name
    private let fileURL: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "VoiceInput.history", qos: .utility)
    private var loaded: [Element]?
    private var quitObserver: NSObjectProtocol?

    init(name: String, changed: Notification.Name, directory: URL?, limit: Int) {
        self.name = name
        self.changed = changed
        let folder = directory ?? URL.applicationSupportDirectory.appending(path: "VoiceInput", directoryHint: .isDirectory)
        fileURL = folder.appending(path: "\(name).json")
        self.limit = max(0, limit)
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [queue] _ in queue.sync {} }
    }

    deinit {
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
    }

    /// Newest first.
    public var entries: [Element] {
        if let loaded { return loaded }
        let result = load()
        loaded = result
        return result
    }

    public func add(_ entry: Element) {
        store(Array(([entry] + entries).prefix(limit)))
    }

    public func clear() {
        store([])
    }

    /// Blocks until every pending write is on disk.
    public func flush() {
        queue.sync {}
    }

    private func store(_ entries: [Element]) {
        loaded = entries
        let url = fileURL
        queue.async { Self.write(entries, to: url) }
        NotificationCenter.default.post(name: changed, object: self)
    }

    private func load() -> [Element] {
        // A write may still be queued if this instance cleared before ever reading.
        flush()
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let entries = try JSONDecoder().decode([Element].self, from: Data(contentsOf: fileURL))
            return Array(entries.prefix(limit))
        } catch {
            let aside = fileURL.deletingLastPathComponent()
                .appending(path: "\(name).damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4)).json")
            NSLog("VoiceInput: history file is unreadable, moving it aside: %@", "\(error)")
            try? manager.moveItem(at: fileURL, to: aside)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
            return []
        }
    }

    /// Writes a 0600 temporary file and renames it over the old one, so the file is never
    /// partial and never readable by others.
    private nonisolated static func write(_ entries: [Element], to url: URL) {
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appending(path: ".history-\(UUID().uuidString).tmp")
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(entries)
            guard manager.createFile(atPath: temporary.path, contents: data,
                                     attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: temporary)
            NSLog("VoiceInput: could not save history: %@", "\(error)")
        }
    }
}
