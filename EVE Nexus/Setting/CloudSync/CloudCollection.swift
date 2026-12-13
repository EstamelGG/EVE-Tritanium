import CryptoKit
import Foundation

extension UUID {
    static func legacyDocumentID(_ identity: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(identity.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

enum CloudCollection: String, CaseIterable, Identifiable {
    case plans, fittings, marketStructures, market, attributes, killmails, homeFeatures

    var id: String {
        rawValue
    }

    var didChange: Notification.Name {
        Notification.Name(self == .fittings ? "RefreshLocalFittings" : "CloudSync.updated.\(rawValue)")
    }

    func localDataChanged() {
        Task { @MainActor in
            CloudSyncController.shared.localDataChanged(self)
        }
    }

    private static let locks = Dictionary(uniqueKeysWithValues: allCases.map { ($0, NSRecursiveLock()) })

    var fileLock: NSRecursiveLock {
        Self.locks[self]!
    }

    var fileLayout: (directory: String, prefix: String, order: String?) {
        switch self {
        case .plans: ("SkillPlans", "", nil)
        case .fittings: ("Fitting", "local_fitting_", nil)
        case .market: ("MarketQuickbars", "market_quickbar_", "MarketQuickbarManualOrder")
        case .attributes: ("AttributeCompares", "attribute_compare_", "AttributeCompareManualOrder")
        case .marketStructures, .killmails, .homeFeatures: preconditionFailure()
        }
    }

    typealias Entries = [String: Data]

    static func fingerprints(_ entries: Entries) -> Entries {
        entries.mapValues { Data(SHA256.hash(data: $0)) }
    }

    func merge(
        local: Entries, remote: Entries, baseline: Entries,
        localDates: [String: Date] = [:], remoteDates: [String: Date] = [:],
        backup: (Data, Bool) throws -> Void = { _, _ in }
    ) throws -> Entries {
        var result = remote
        let localHashes = Self.fingerprints(local)
        let remoteHashes = Self.fingerprints(remote)
        for key in Set(local.keys).union(remote.keys) where local[key] != remote[key] {
            if localHashes[key] == baseline[key] {
                continue
            }
            if remoteHashes[key] == baseline[key] {
                result[key] = local[key]
            } else if let value = local[key] {
                guard let other = remote[key], self != .killmails else {
                    result[key] = value
                    continue
                }
                let localDate = try localDates[key] ?? savedDate(value, key: key)
                let remoteDate = try remoteDates[key] ?? savedDate(other, key: key)
                let localWins = localDate == remoteDate ? other.lexicographicallyPrecedes(value) : localDate > remoteDate
                let (newer, older) = localWins ? (value, other) : (other, value)
                if key == "order" {
                    result[key] = newer
                    continue
                }
                let merged: Data
                switch self {
                case .market:
                    merged = try MarketQuickbar.mergeLists(newer: newer, older: older)
                case .attributes:
                    merged = try AttributeCompare.mergeLists(newer: newer, older: older)
                default:
                    merged = newer
                }
                if merged != value {
                    try backup(value, false)
                }
                if merged != other {
                    try backup(other, true)
                }
                result[key] = merged
            }
        }
        return result
    }

    func savedDate(_ data: Data, key: String) throws -> Date {
        if key == "order" || self == .fittings {
            return .distantPast
        }
        if self == .marketStructures {
            let structure = try JSONDecoder().decode(MarketStructure.self, from: data)
            return structure.modifiedAt ?? structure.addedDate
        }
        struct Stamp: Decodable {
            let lastUpdated: Date
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(DateFormatter.iso8601Full)
        return try decoder.decode(Stamp.self, from: data).lastUpdated
    }

    func saveOrder(_ ids: [String]?, defaults: UserDefaults = .standard, date: Date = Date()) {
        guard let order = fileLayout.order else { return }
        fileLock.lock()
        defer { fileLock.unlock() }
        defaults.set(ids, forKey: order)
        defaults.set(ids == nil ? nil : date, forKey: order + ".modified")
    }

    func identifier(for data: Data) throws -> String {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(DateFormatter.iso8601Full)
        switch self {
        case .plans:
            guard let id = try decoder.decode(SkillPlanData.self, from: data).id else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return id.uuidString
        case .fittings:
            return try JSONDecoder().decode(LocalFitting.self, from: data).fitting_id.uuidString
        case .market:
            return try decoder.decode(MarketQuickbar.self, from: data).id.uuidString
        case .marketStructures:
            let structure = try JSONDecoder().decode(MarketStructure.self, from: data)
            guard structure.structureId > 0, structure.characterId > 0, structure.id == structure.cloudID else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return structure.cloudID.uuidString
        case .attributes:
            return try decoder.decode(AttributeCompare.self, from: data).id.uuidString
        case .killmails:
            let record = try decoder.decode(FavoriteKillMailRecord.self, from: data)
            guard record.killmailId > 0, !record.hash.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            return String(record.killmailId)
        case .homeFeatures:
            guard let id = String(data: data, encoding: .utf8),
                  id == HomeFeaturePreferences.corporationKey || HomeFeaturePreferences.canHide(id)
                  || Self.pinnedID(for: id) != nil
            else { throw CocoaError(.fileReadCorruptFile) }
            return id
        }
    }

    func validate(_ entries: Entries) throws {
        for (key, data) in entries {
            if key == "order", self == .market || self == .attributes || self == .marketStructures {
                let ids = try JSONDecoder().decode([UUID].self, from: data)
                guard Set(ids).count == ids.count else { throw CocoaError(.fileReadCorruptFile) }
            } else if try identifier(for: data) != key {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    struct Snapshot {
        var entries = Entries()
        var paths = [String: URL]()
        var dates = [String: Date]()
    }

    func readFiles(root: URL, defaults: UserDefaults) throws -> Snapshot {
        fileLock.lock()
        defer { fileLock.unlock() }
        if self == .marketStructures {
            return try MarketStructureStore.snapshot(root: root, defaults: defaults)
        }
        guard defaults.integer(forKey: migrationKey) <= DocumentSchema.current else {
            throw DocumentFormatError.newerVersion
        }
        let layout = fileLayout
        let directory = root.appendingPathComponent(layout.directory, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var snapshot = Snapshot()
        let properties: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(properties))
        var failure: Error?
        for url in files where url.pathExtension == "json" && url.lastPathComponent.hasPrefix(layout.prefix) {
            do {
                let info = try url.resourceValues(forKeys: properties)
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let document = try migrateDocument(Data(contentsOf: url), at: url)
                guard snapshot.paths[document.key] == nil else { throw CocoaError(.fileReadCorruptFile) }
                snapshot.entries[document.key] = document.data
                snapshot.paths[document.key] = document.url
                if self == .plans || self == .fittings {
                    snapshot.dates[document.key] = try info.contentModificationDate ?? savedDate(document.data, key: document.key)
                }
            } catch DocumentFormatError.newerVersion {
                failure = DocumentFormatError.newerVersion
            } catch {
                let stem = url.deletingPathExtension().lastPathComponent.dropFirst(layout.prefix.count)
                let code = CloudSyncLog.fileCode(String(stem)) ?? "未知"
                Logger.error("[CloudSync][\(rawValue)] 读取本机文件失败，编号 \(code)，\(CloudSyncLog.failure(error))")
                if failure == nil {
                    failure = error
                }
            }
        }
        if let failure {
            throw failure
        }
        if let order = layout.order, let ids = defaults.stringArray(forKey: order) {
            snapshot.entries["order"] = try JSONEncoder().encode(ids)
            snapshot.dates["order"] = defaults.object(forKey: order + ".modified") as? Date ?? .distantPast
        }
        return snapshot
    }

    func applyFiles(
        _ entries: Entries, expected: Entries, root: URL, defaults: UserDefaults, dates: [String: Date] = [:]
    ) throws {
        try validate(entries)
        fileLock.lock()
        defer { fileLock.unlock() }
        let current = try readFiles(root: root, defaults: defaults)
        guard current.entries == expected else { throw CocoaError(.fileWriteFileExists) }
        if self == .marketStructures {
            try MarketStructureStore.apply(entries, root: root, defaults: defaults, orderDate: dates["order"])
            return
        }
        let layout = fileLayout
        let directory = root.appendingPathComponent(layout.directory, isDirectory: true)
        for (key, value) in entries where key != "order" && current.entries[key] != value {
            let target = current.paths[key] ?? directory.appendingPathComponent("\(layout.prefix)\(key).json")
            if current.paths[key] == nil {
                try value.write(to: target, options: .withoutOverwriting)
            } else {
                try value.write(to: target, options: .atomic)
            }
            if let date = dates[key] {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
            }
        }
        for (key, url) in current.paths where entries[key] == nil {
            try FileManager.default.removeItem(at: url)
        }
        if layout.order != nil, current.entries["order"] != entries["order"] {
            let ids = try entries["order"].map { try JSONDecoder().decode([String].self, from: $0) }
            saveOrder(ids, defaults: defaults, date: dates["order"] ?? .distantPast)
        }
    }

    @MainActor
    private func favorites() throws -> Entries {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var entries = Entries()
        for record in KillMailFavoritesStore.shared.records {
            let item = FavoriteKillMailRecord(
                killmailId: record.killmailId, hash: record.hash, value: nil, droppedValue: nil, destroyedValue: nil
            )
            entries[String(item.killmailId)] = try encoder.encode(item)
        }
        return entries
    }

    private static let pinPrefix = "pin."

    private static func pinnedID(for key: String) -> String? {
        guard key.hasPrefix(pinPrefix) else { return nil }
        let id = String(key.dropFirst(pinPrefix.count))
        return HomeFeaturePreferences.canPin(id) ? id : nil
    }

    static func homeEntries(defaults: UserDefaults) throws -> Entries {
        let data = defaults.data(forKey: HomeFeaturePreferences.hiddenKey) ?? Data()
        var ids = try HomeFeaturePreferences.hiddenIDs(from: data).filter(HomeFeaturePreferences.canHide)
        let pinnedData = defaults.data(forKey: HomeFeaturePreferences.pinnedKey) ?? Data()
        for id in try HomeFeaturePreferences.pinnedIDs(from: pinnedData) where HomeFeaturePreferences.canPin(id) {
            ids.insert(pinPrefix + id)
        }
        if defaults.bool(forKey: HomeFeaturePreferences.corporationKey) {
            ids.insert(HomeFeaturePreferences.corporationKey)
        }
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, Data($0.utf8)) })
    }

    @MainActor
    static func applyHomeEntries(_ entries: Entries, expected: Entries, defaults: UserDefaults) throws {
        try CloudCollection.homeFeatures.validate(entries)
        guard try homeEntries(defaults: defaults) == expected else { throw CocoaError(.fileWriteFileExists) }
        let data = defaults.data(forKey: HomeFeaturePreferences.hiddenKey) ?? Data()
        let preserved = try HomeFeaturePreferences.hiddenIDs(from: data).filter { !HomeFeaturePreferences.canHide($0) }
        let hidden = preserved.union(entries.keys.filter(HomeFeaturePreferences.canHide))
        let pinnedData = defaults.data(forKey: HomeFeaturePreferences.pinnedKey) ?? Data()
        let localPins = try HomeFeaturePreferences.pinnedIDs(from: pinnedData)
        let syncedPins = Set(entries.keys.compactMap(Self.pinnedID(for:)))
        let pins = localPins.filter { !HomeFeaturePreferences.canPin($0) || syncedPins.contains($0) }
            + syncedPins.subtracting(localPins).sorted()
        if pins != localPins {
            try defaults.set(JSONEncoder().encode(pins), forKey: HomeFeaturePreferences.pinnedKey)
        }
        try defaults.set(JSONEncoder().encode(hidden.sorted()), forKey: HomeFeaturePreferences.hiddenKey)
        defaults.set(entries[HomeFeaturePreferences.corporationKey] != nil, forKey: HomeFeaturePreferences.corporationKey)
    }

    func read(root: URL = .documentsDirectory, defaults: UserDefaults = .standard) async throws -> Snapshot {
        if self == .homeFeatures {
            return try Snapshot(entries: Self.homeEntries(defaults: defaults))
        }
        if self == .killmails {
            return try await Snapshot(entries: favorites())
        }
        return try readFiles(root: root, defaults: defaults)
    }

    @MainActor
    private func applyStructures(
        _ entries: Entries, expected: Entries, dates: [String: Date], root: URL, defaults: UserDefaults
    ) throws {
        try applyFiles(entries, expected: expected, root: root, defaults: defaults, dates: dates)
        if root == .documentsDirectory {
            MarketStructureManager.shared.loadStructures()
        }
    }

    func apply(
        _ entries: Entries, expected: Entries, dates: [String: Date] = [:],
        root: URL = .documentsDirectory, defaults: UserDefaults = .standard
    ) async throws {
        try Task.checkCancellation()
        if self == .homeFeatures {
            try await Self.applyHomeEntries(entries, expected: expected, defaults: defaults)
        } else if self == .killmails {
            try await MainActor.run {
                guard try favorites() == expected else { throw CocoaError(.fileWriteFileExists) }
                let records = try entries.values.map { try JSONDecoder().decode(FavoriteKillMailRecord.self, from: $0) }
                KillMailFavoritesStore.shared.applySyncedFavorites(records)
            }
        } else if self == .marketStructures {
            try await applyStructures(entries, expected: expected, dates: dates, root: root, defaults: defaults)
        } else {
            try applyFiles(entries, expected: expected, root: root, defaults: defaults, dates: dates)
            await MainActor.run { NotificationCenter.default.post(name: didChange, object: nil) }
        }
    }
}
