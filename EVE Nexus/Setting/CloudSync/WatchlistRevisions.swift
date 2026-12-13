import Foundation

enum WatchlistMergeError: Error {
    case tooManyItems
}

struct WatchlistRevisions: Codable, Equatable {
    var name: Date
    var location: Date
    var items: [Int: Date] = [:]
}

protocol SyncedWatchlist: Codable {
    associatedtype Item: Equatable
    static var typeID: KeyPath<Item, Int> { get }
    var name: String { get set }
    var items: [Item] { get set }
    var lastUpdated: Date { get set }
    var revisions: WatchlistRevisions? { get set }
    var syncLocation: Int? { get set }
}

extension MarketQuickbar: SyncedWatchlist {
    static var typeID: KeyPath<QuickbarItem, Int> {
        \.typeID
    }

    var syncLocation: Int? {
        get { locationID }
        set {
            if let newValue {
                locationID = newValue
            }
        }
    }
}

extension AttributeCompare: SyncedWatchlist {
    static var typeID: KeyPath<AttributeCompareItem, Int> {
        \.typeID
    }

    var syncLocation: Int? {
        get { nil }
        set {}
    }
}

extension SyncedWatchlist {
    private var indexedItems: [Int: Item] {
        Dictionary(items.map { ($0[keyPath: Self.typeID], $0) }, uniquingKeysWith: { _, last in last })
    }

    var history: WatchlistRevisions {
        revisions ?? WatchlistRevisions(
            name: lastUpdated, location: lastUpdated, items: indexedItems.mapValues { _ in lastUpdated }
        )
    }

    static func decodeList(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(DateFormatter.iso8601Full)
        return try decoder.decode(Self.self, from: data)
    }

    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    func saveWatchlist(to url: URL, now: Date = Date()) throws {
        let data = try FileManager.default.fileExists(atPath: url.path) ? Data(contentsOf: url) : nil
        try revised(from: data, now: now).write(to: url, options: .atomic)
    }

    func revised(from data: Data?, now: Date) throws -> Data {
        let old = try data.map(Self.decodeList)
        let current = indexedItems
        let previous = old?.indexedItems ?? [:]
        var changes = old?.history ?? WatchlistRevisions(name: now, location: now)
        if name != old?.name {
            changes.name = now
        }
        if syncLocation != old?.syncLocation {
            changes.location = now
        }
        for id in Set(previous.keys).union(current.keys) where previous[id] != current[id] {
            changes.items[id] = now
        }
        var updated = self
        updated.revisions = changes
        updated.lastUpdated = now
        return try updated.encoded()
    }

    static func mergeLists(newer: Data, older: Data) throws -> Data {
        var result = try decodeList(newer)
        let other = try decodeList(older)
        var changes = result.history
        let previous = other.history
        let current = result.indexedItems
        let incoming = other.indexedItems
        guard current.count == result.items.count, incoming.count == other.items.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if previous.name > changes.name {
            result.name = other.name
            changes.name = previous.name
        }
        if previous.location > changes.location {
            result.syncLocation = other.syncLocation
            changes.location = previous.location
        }
        var merged = current
        for (id, date) in previous.items where date > (changes.items[id] ?? .distantPast) {
            merged[id] = incoming[id]
            changes.items[id] = date
        }
        let order = result.items.map { $0[keyPath: Self.typeID] }
            + other.items.map { $0[keyPath: Self.typeID] }.filter { current[$0] == nil }
        result.items = order.compactMap { merged[$0] }
        if result.syncLocation != nil, result.items.count > MarketClipboardParser.maxImportDistinctTypeCount {
            throw WatchlistMergeError.tooManyItems
        }
        result.revisions = changes
        return try result.encoded()
    }
}
