import Foundation

struct CloudArchive: Codable, Equatable {
    var version = 1
    var entries = CloudCollection.Entries()
    var dates = [String: Date]()
    var deletions = [String: Date]()

    func validate(for collection: CloudCollection) throws {
        guard version <= 1 else { throw DocumentFormatError.newerVersion }
        guard version == 1 else { throw CocoaError(.fileReadUnknown) }
        try collection.validate(entries)
        let datedKeys = entries.keys.filter { collection == .plans || collection == .fittings || $0 == "order" }
        guard Set(dates.keys) == Set(datedKeys),
              dates.values.allSatisfy({ $0.timeIntervalSince1970.isFinite }),
              deletions.allSatisfy({ key, date in
                  collection.tracksDeletions && UUID(uuidString: key)?.uuidString == key
                      && entries[key] == nil && date.timeIntervalSince1970.isFinite
              })
        else { throw CocoaError(.fileReadCorruptFile) }
    }
}

extension CloudArchive {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version <= 1 else { throw DocumentFormatError.newerVersion }
        entries = try container.decode(CloudCollection.Entries.self, forKey: .entries)
        dates = try container.decode([String: Date].self, forKey: .dates)
        deletions = try container.decode([String: Date].self, forKey: .deletions)
    }
}

extension CloudCollection {
    var tracksDeletions: Bool {
        self == .plans || self == .fittings || self == .market || self == .attributes || self == .marketStructures
    }

    func reconcile(
        local: Snapshot, remote: CloudArchive, baseline: Entries, now: Date = Date(),
        backup: (Data, Bool) throws -> Void = { _, _ in }
    ) throws -> CloudArchive {
        var remote = remote
        guard remote.version <= 1 else { throw DocumentFormatError.newerVersion }
        if tracksDeletions, self != .marketStructures {
            for (key, data) in remote.entries where key != "order" {
                remote.entries[key] = try normalizedDocument(data, stem: key)
            }
        }
        try remote.validate(for: self)
        var deletions = remote.deletions.filter { now.timeIntervalSince($0.value) < 90 * 86400 }
        var candidates = local.entries
        for (key, deletedAt) in deletions where baseline[key] == nil {
            guard let data = candidates[key] else { continue }
            let modified = try local.dates[key] ?? savedDate(data, key: key)
            if modified <= deletedAt {
                try backup(data, false)
                candidates[key] = nil
            }
        }
        var entries = try merge(
            local: candidates, remote: remote.entries, baseline: baseline,
            localDates: local.dates, remoteDates: remote.dates, backup: backup
        )
        var dates = [String: Date]()
        for (key, value) in entries {
            dates[key] = value == remote.entries[key] ? remote.dates[key] : local.dates[key]
            deletions[key] = nil
        }
        if tracksDeletions {
            for key in remote.entries.keys where key != "order" && entries[key] == nil {
                deletions[key] = now
            }
        }
        if self == .marketStructures {
            let ids = try entries["order"].map { try JSONDecoder().decode([UUID].self, from: $0) } ?? []
            let ordered = ids.filter { entries[$0.uuidString] != nil }
            let missing = Set(entries.keys.compactMap(UUID.init(uuidString:))).subtracting(ordered)
            let result = ordered + missing.sorted { $0.uuidString < $1.uuidString }
            entries["order"] = result.isEmpty ? nil : try JSONEncoder().encode(result)
            dates["order"] = result.isEmpty ? nil : (dates["order"] ?? .distantPast)
        } else if let order = entries["order"] {
            let ids = try JSONDecoder().decode([UUID].self, from: order)
            entries["order"] = try JSONEncoder().encode(ids.filter { entries[$0.uuidString] != nil })
        }
        let archive = CloudArchive(entries: entries, dates: dates, deletions: deletions)
        try archive.validate(for: self)
        return archive
    }
}
