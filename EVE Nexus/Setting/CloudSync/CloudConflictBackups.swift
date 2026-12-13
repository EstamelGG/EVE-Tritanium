import CryptoKit
import Foundation

struct CloudConflictBackups {
    struct Backup: Identifiable {
        let id: URL
        let collection: CloudCollection
        let fromCloud: Bool
        let name: String
        let date: Date
    }

    private let directory: URL
    private static let retention: TimeInterval = 7 * 24 * 3600

    init(account: String, root: URL = .applicationSupportDirectory) {
        let accountID = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = root.appendingPathComponent("CloudConflicts/\(accountID)", isDirectory: true)
    }

    static func pruneExpired(root: URL = .applicationSupportDirectory, now: Date = Date()) {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("CloudConflicts", isDirectory: true)
        guard let files = manager.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let url as URL in files where url.pathExtension == "json" {
            if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(date) >= retention
            {
                try? manager.removeItem(at: url)
            }
        }
    }

    func save(_ data: Data, collection: CloudCollection, fromCloud: Bool = false) throws {
        guard collection.tracksDeletions else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let source = fromCloud ? "cloud" : "local"
        let file = folder.appendingPathComponent("\(collection.rawValue)-\(source)-\(digest).json")
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func list(now: Date = Date()) throws -> [Backup] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let urls = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        var backups = [Backup]()
        for url in urls where url.pathExtension == "json" {
            guard let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if now.timeIntervalSince(date) >= Self.retention {
                try manager.removeItem(at: url)
                continue
            }
            guard let kind = url.lastPathComponent.split(separator: "-").first,
                  let collection = CloudCollection(rawValue: String(kind)),
                  let json = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
                  let name = json[collection == .marketStructures ? "structureName" : "name"] as? String else { continue }
            backups.append(Backup(
                id: url, collection: collection, fromCloud: url.lastPathComponent.contains("-cloud-"), name: name, date: date
            ))
        }
        return backups.sorted { $0.date > $1.date }
    }

    func restore(_ backup: Backup, root: URL = .documentsDirectory, defaults: UserDefaults = .standard) throws {
        guard backup.id.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              Date().timeIntervalSince(backup.date) < Self.retention
        else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let data = try Data(contentsOf: backup.id)
        let collection = backup.collection
        let key = try collection.identifier(for: data)
        let current = try collection.readFiles(root: root, defaults: defaults).entries
        let now = Date()
        var entries = current
        switch collection {
        case .plans:
            guard var plan = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            plan["lastUpdated"] = DateFormatter.iso8601Full.string(from: now)
            entries[key] = try JSONSerialization.data(withJSONObject: plan, options: .sortedKeys)
        case .fittings:
            entries[key] = data
        case .market:
            entries[key] = try MarketQuickbar.decodeList(data).revised(from: current[key], now: now)
        case .marketStructures:
            var structure = try JSONDecoder().decode(MarketStructure.self, from: data)
            structure.modifiedAt = now
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            entries[key] = try encoder.encode(structure)
        case .attributes:
            entries[key] = try AttributeCompare.decodeList(data).revised(from: current[key], now: now)
        default:
            throw CocoaError(.fileReadCorruptFile)
        }
        if let previous = current[key], previous != entries[key] {
            try save(previous, collection: collection)
        }
        try collection.applyFiles(entries, expected: current, root: root, defaults: defaults)
    }
}
