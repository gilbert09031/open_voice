import AppKit
import Carbon

@_spi(Checks) public struct SnapshotLimits {
    public var maxBytes = 10_000_000
    /// Total time allowed for reading, which bounds slow lazy providers.
    public var maxSeconds = 0.3
    public init() {}
}

/// An in-memory copy of a pasteboard's items.
///
/// Behaviour for content that is expensive to keep:
/// - Representations the system marks as promised or translated (Carbon flavor flags) are not requested.
///   The other representations are kept.
/// - `NSPasteboardItemDataProvider` promises carry no such flag, so they cannot be told apart and are read
///   like normal data, within the limits.
/// - Past `maxBytes` or `maxSeconds`, or if nothing readable is left, there is no snapshot: the caller leaves
///   its own text on the pasteboard and the old contents are lost. At most one read overshoots the limits.
@_spi(Checks) public struct PasteboardSnapshot {
    public let items: [[(NSPasteboard.PasteboardType, Data)]]

    public init?(_ pasteboard: NSPasteboard, limits: SnapshotLimits = SnapshotLimits()) {
        let source = pasteboard.pasteboardItems ?? []
        let promised = Self.promisedFlavors(pasteboard.name)
        let start = ContinuousClock.now
        var total = 0
        var items: [[(NSPasteboard.PasteboardType, Data)]] = []
        for (index, item) in source.enumerated() {
            var representations: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if index < promised.count, promised[index].contains(type.rawValue) { continue }
                guard let data = item.data(forType: type) else { continue }
                total += data.count
                if total > limits.maxBytes || ContinuousClock.now - start > .seconds(limits.maxSeconds) { return nil }
                representations.append((type, data))
            }
            if !representations.isEmpty { items.append(representations) }
        }
        // Never "restore" an empty pasteboard over content we merely failed to read.
        if items.isEmpty, !(pasteboard.types ?? []).isEmpty { return nil }
        self.items = items
    }

    public func restore(to pasteboard: NSPasteboard) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let restored = items.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }

    private static func promisedFlavors(_ name: NSPasteboard.Name) -> [Set<String>] {
        var created: Pasteboard?
        guard PasteboardCreate(name.rawValue as CFString, &created) == noErr, let board = created else { return [] }
        PasteboardSynchronize(board)
        var count = 0
        guard PasteboardGetItemCount(board, &count) == noErr, count > 0 else { return [] }
        return (1...count).map { index in
            var id: PasteboardItemID?
            var flavors: CFArray?
            guard PasteboardGetItemIdentifier(board, CFIndex(index), &id) == noErr, let id,
                  PasteboardCopyItemFlavors(board, id, &flavors) == noErr,
                  let names = flavors as? [String] else { return [] }
            return Set(names.filter { name in
                var flags = PasteboardFlavorFlags()
                PasteboardGetItemFlavorFlags(board, id, name as CFString, &flags)
                return flags.rawValue & (kPromised | kSystemTranslated) != 0
            })
        }
    }
}

// kPasteboardFlavorSystemTranslated and kPasteboardFlavorPromised.
private let kSystemTranslated: UInt32 = 1 << 8
private let kPromised: UInt32 = 1 << 9
