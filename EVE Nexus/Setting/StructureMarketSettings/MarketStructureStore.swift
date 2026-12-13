import Foundation

enum MarketStructureStore {
    private static let orderKey = "MarketStructures.orderModified"

    private static func file(root: URL) -> URL {
        root.appendingPathComponent("Structure_Market", isDirectory: true)
            .appendingPathComponent("selected_structures.json")
    }

    static func load(root: URL) throws -> [MarketStructure] {
        let data: Data
        do {
            data = try Data(contentsOf: file(root: root))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let structures = try JSONDecoder().decode([MarketStructure].self, from: data)
        guard Set(structures.map(\.structureId)).count == structures.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return structures
    }

    static func save(_ structures: [MarketStructure], root: URL, defaults: UserDefaults, orderDate: Date?) throws {
        try CloudCollection.marketStructures.fileLock.withLock {
            let url = file(root: root)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(structures).write(to: url, options: .atomic)
            if structures.isEmpty {
                defaults.removeObject(forKey: orderKey)
            } else if let orderDate {
                defaults.set(orderDate, forKey: orderKey)
            }
        }
    }

    static func snapshot(root: URL, defaults: UserDefaults) throws -> CloudCollection.Snapshot {
        let structures = try load(root: root)
        guard !structures.isEmpty else { return .init() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var snapshot = CloudCollection.Snapshot()
        for var structure in structures {
            structure.id = structure.cloudID
            snapshot.entries[structure.id.uuidString] = try encoder.encode(structure)
        }
        snapshot.entries["order"] = try encoder.encode(structures.map(\.cloudID))
        snapshot.dates["order"] = try defaults.object(forKey: orderKey) as? Date
            ?? file(root: root).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            ?? .distantPast
        return snapshot
    }

    static func apply(
        _ entries: CloudCollection.Entries, root: URL, defaults: UserDefaults, orderDate: Date?
    ) throws {
        let localIDs = try Dictionary(uniqueKeysWithValues: load(root: root).map { ($0.structureId, $0.id) })
        let decoder = JSONDecoder()
        let order = try entries["order"].map { try decoder.decode([UUID].self, from: $0) } ?? []
        let keys = order.map(\.uuidString)
        let remaining = Set(entries.keys).subtracting(keys).subtracting(["order"])
        let structures = try (keys + remaining.sorted()).map { key in
            guard let data = entries[key] else { throw CocoaError(.fileReadCorruptFile) }
            var structure = try decoder.decode(MarketStructure.self, from: data)
            if let id = localIDs[structure.structureId] {
                structure.id = id
            }
            return structure
        }
        try save(structures, root: root, defaults: defaults, orderDate: orderDate)
    }
}
