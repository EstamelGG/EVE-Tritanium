import CryptoKit
import Foundation

enum DocumentFormatError: Error {
    case newerVersion
}

struct DocumentSchema: Decodable {
    static let current = 1
    let version: Int

    private enum CodingKeys: CodingKey {
        case schemaVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = container.contains(.schemaVersion) ? try container.decode(Int.self, forKey: .schemaVersion) : 0
        guard version >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        guard version <= Self.current else { throw DocumentFormatError.newerVersion }
    }

    static func check(_ decoder: Decoder) throws {
        _ = try Self(from: decoder)
    }
}

enum DocumentMigration {
    static func run(root: URL = .documentsDirectory, defaults: UserDefaults = .standard) -> [CloudCollection] {
        var newer = [CloudCollection]()
        for collection in [CloudCollection.plans, .fittings, .market, .attributes] {
            let key = collection.migrationKey
            guard defaults.integer(forKey: key) != DocumentSchema.current else { continue }
            do {
                _ = try collection.readFiles(root: root, defaults: defaults)
                defaults.set(DocumentSchema.current, forKey: key)
            } catch DocumentFormatError.newerVersion {
                newer.append(collection)
            } catch {
                Logger.error("本地配置迁移未完成，启动时重试 \(collection.rawValue): \(error)")
            }
        }
        return newer
    }

    static func replace(_ original: Data, with data: Data, at url: URL, date: Date) throws {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        let backup = directory.appendingPathComponent("MigrationBackups/\(digest)", isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        try manager.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: backup.path) {
            try original.write(to: backup, options: [.atomic, .completeFileProtection])
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: backup.path)
        }
        guard try Data(contentsOf: backup) == original else { throw CocoaError(.fileWriteUnknown) }
        guard data != original else { return }
        let staged = directory.appendingPathComponent(".migration-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staged) }
        try data.write(to: staged, options: .withoutOverwriting)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: staged.path)
        guard try Data(contentsOf: staged) == data, try Data(contentsOf: url) == original else {
            throw CocoaError(.fileWriteFileExists)
        }
        _ = try manager.replaceItemAt(url, withItemAt: staged, options: .usingNewMetadataOnly)
    }
}

extension CloudCollection {
    var migrationKey: String {
        "DocumentMigration.\(rawValue)"
    }

    func migrateDocument(_ original: Data, at url: URL, rename: Bool = true) throws -> (key: String, data: Data, url: URL) {
        let prefix = fileLayout.prefix
        let stem = String(url.deletingPathExtension().lastPathComponent.dropFirst(prefix.count))
        let data = try normalizedDocument(original, stem: stem)
        let key = try identifier(for: data)
        let name = "\(prefix)\(key).json"
        let moves = rename && url.lastPathComponent.caseInsensitiveCompare(name) != .orderedSame
        guard moves || original != data else { return (key, data, url) }
        let target = moves ? url.deletingLastPathComponent().appendingPathComponent(name) : url
        let manager = FileManager.default
        guard !moves || !manager.fileExists(atPath: target.path) else { throw CocoaError(.fileWriteFileExists) }
        guard let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            throw CocoaError(.fileReadUnknown)
        }
        try DocumentMigration.replace(original, with: data, at: url, date: date)
        guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
        if moves {
            try manager.moveItem(at: url, to: target)
        }
        return (key, data, target)
    }

    func normalizedDocument(_ original: Data, stem: String) throws -> Data {
        let version = try JSONDecoder().decode(DocumentSchema.self, from: original).version
        var data = original
        for step in version ..< DocumentSchema.current {
            switch step {
            case 0: data = try upgradeToVersionOne(data, stem: stem)
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        return data
    }

    private func upgradeToVersionOne(_ original: Data, stem: String) throws -> Data {
        guard var json = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let field = self == .fittings ? "fitting_id" : "id"
        if self == .fittings, json[field] is NSNumber, let id = UUID(uuidString: stem) {
            json[field] = id.uuidString
        } else if json[field] == nil || json[field] is NSNull {
            let parts = stem.split(separator: "_", maxSplits: 1)
            let prefixed = self == .plans && parts.count == 2 && (parts[0] == "public" || Int64(parts[0]) != nil)
            let candidate = prefixed ? String(parts[1]) : stem
            let fallback = self == .fittings && Int64(stem) != nil
                ? "fitting:\(stem)" : "\(rawValue):\(stem):\(Data(SHA256.hash(data: original)).base64EncodedString())"
            json[field] = (UUID(uuidString: candidate) ?? .legacyDocumentID(fallback)).uuidString
        }
        let source = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        json[field] = try identifier(for: source)
        switch self {
        case .market:
            let list = try MarketQuickbar.decodeList(source)
            json["marketLocation"] = list.locationID
            json["regionID"] = nil
            json["revisions"] = try list.history.jsonObject()
        case .attributes:
            json["revisions"] = try AttributeCompare.decodeList(source).history.jsonObject()
        case .plans, .fittings:
            break
        case .marketStructures, .killmails, .homeFeatures:
            throw CocoaError(.fileReadCorruptFile)
        }
        json["schemaVersion"] = 1
        return try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
    }
}

private extension WatchlistRevisions {
    func jsonObject() throws -> Any {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        return try JSONSerialization.jsonObject(with: encoder.encode(self))
    }
}
